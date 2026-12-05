#!/usr/bin/env node
// Checks that pages fit every screen width: no sideways scroll of the page
// from a phone (320 px) to 4K. Drives a headless Chromium over its DevTools
// protocol; needs Node 22 or later (built-in WebSocket) and no packages.
//
//   node scripts/layout_widths.mjs http://127.0.0.1:3000/ http://127.0.0.1:3000/posts
//
// CHROME names the browser (default: chromium, then google-chrome); SHOTS
// names a folder to save a screenshot of each page at each width. Prints
// the width of <main> at each size and exits with 1 when a page does not
// answer 200, scrolls sideways, or has an element cut off at the right edge
// at any of them.

import { spawn } from "node:child_process";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";

const sizes = [
    [320, 640], [360, 740], [390, 844], [414, 896], // phones
    [1366, 768], [1536, 864], // notebooks
    [1920, 1080], [2560, 1440], [3840, 2160], // Full HD, QHD, 4K
];

const urls = process.argv.slice(2);
if (urls.length === 0) {
    console.error("usage: node scripts/layout_widths.mjs <url>...");
    process.exit(2);
}

const browser = await startBrowser();
let failed = false;
try {
    const page = await openPage(browser.port);
    for (const url of urls) {
        const status = (await fetch(url)).status;
        console.log(`${url} (${status})`);
        if (status !== 200) {
            failed = true;
            continue;
        }
        for (const [width, height] of sizes) {
            const r = await measure(page, url, width, height);
            if (process.env.SHOTS) await screenshot(page, url, width);
            const problem = r.scrollWidth > r.width ? `SCROLLS SIDEWAYS (${r.scrollWidth} > ${r.width})${r.past ? `: ${r.past}` : ""}`
                : r.past ? `CUT OFF: ${r.past} goes past the right edge` : null;
            if (problem) failed = true;
            console.log(`  ${String(width).padStart(4)} x ${String(height).padEnd(4)}  main ${String(r.main).padStart(4)} px  ${problem ?? "ok"}`);
        }
    }
} finally {
    browser.process.kill();
}
process.exit(failed ? 1 : 0);

async function measure(page, url, width, height) {
    await page.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: width < 600 });
    await page.navigate(url);
    const { result } = await page.send("Runtime.evaluate", {
        returnByValue: true,
        expression: `(() => {
            // The width of the screen less the scrollbar. Not innerWidth: on a
            // phone the browser widens the page to fit what is too wide.
            const width = document.documentElement.clientWidth;
            // An element past the right edge, outside a block that scrolls
            // sideways on purpose (a wide table in overflow-x-auto), is cut
            // off even when the page itself does not scroll.
            const scrolls = (el) => /auto|scroll/.test(getComputedStyle(el).overflowX);
            const inScroller = (el) => { for (let p = el.parentElement; p; p = p.parentElement) if (scrolls(p)) return true; return false; };
            const past = [...document.body.querySelectorAll("*")].find((el) => {
                const r = el.getBoundingClientRect();
                return r.width > 0 && r.height > 0 && r.right > width + 1 && getComputedStyle(el).position !== "fixed" && !inScroller(el);
            });
            return {
                scrollWidth: document.documentElement.scrollWidth,
                width,
                main: Math.round(document.querySelector("main")?.getBoundingClientRect().width ?? 0),
                past: past ? past.tagName.toLowerCase() + (past.id ? "#" + past.id : "") + (past.className && typeof past.className === "string" ? "." + past.className.split(" ").filter(Boolean).slice(0, 3).join(".") : "") : null,
            };
        })()`,
    });
    return result.value;
}

// SHOTS=<folder>: a PNG of each page at each width, to look at.
async function screenshot(page, url, width) {
    const { data } = await page.send("Page.captureScreenshot", { format: "png" });
    const name = `${new URL(url).pathname.replace(/\W+/g, "_") || "_"}-${width}.png`;
    await writeFile(join(process.env.SHOTS, name), Buffer.from(data, "base64"));
}

async function startBrowser() {
    const names = process.env.CHROME ? [process.env.CHROME] : ["chromium", "google-chrome"];
    for (const name of names) {
        const child = spawn(name, ["--headless=new", "--no-sandbox", "--remote-debugging-port=0", "--no-first-run", "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
        const port = await new Promise((resolve) => {
            let err = "";
            child.on("error", () => resolve(null));
            child.stderr.on("data", (d) => {
                err += d;
                const m = err.match(/DevTools listening on ws:\/\/[^:]+:(\d+)\//);
                if (m) resolve(Number(m[1]));
            });
            child.on("exit", () => resolve(null));
        });
        if (port) return { process: child, port };
    }
    console.error(`no browser found (tried ${names.join(", ")}; set CHROME)`);
    process.exit(2);
}

async function openPage(port) {
    const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
    const target = targets.find((t) => t.type === "page");
    const ws = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => {
        ws.onopen = resolve;
        ws.onerror = reject;
    });
    let next = 0;
    const pending = new Map();
    const waiting = new Map();
    ws.onmessage = (event) => {
        const msg = JSON.parse(event.data);
        if (msg.id !== undefined) {
            const p = pending.get(msg.id);
            pending.delete(msg.id);
            msg.error ? p.reject(new Error(msg.error.message)) : p.resolve(msg.result);
        } else if (waiting.has(msg.method)) {
            waiting.get(msg.method)();
            waiting.delete(msg.method);
        }
    };
    const send = (method, params = {}) => new Promise((resolve, reject) => {
        const id = ++next;
        pending.set(id, { resolve, reject });
        ws.send(JSON.stringify({ id, method, params }));
    });
    await send("Page.enable");
    return {
        send,
        async navigate(url) {
            const loaded = new Promise((resolve) => waiting.set("Page.loadEventFired", resolve));
            await send("Page.navigate", { url });
            await loaded;
        },
    };
}

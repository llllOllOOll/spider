// <spider-frames src="/camera">: shows the frames of a Spider stream route
// on a canvas, the newest one each time. Served by Spider at
// /_spider/frames.js. The body is the frames one after the other, each led
// by its length as 4 bytes, big-endian; the frames' MIME type is the `type`
// parameter of the Content-Type. When the stream ends or fails, the
// element opens it again after a second, while it is on the page.
class SpiderFrames extends HTMLElement {
  connectedCallback() {
    if (!this.canvas) {
      this.canvas = document.createElement("canvas");
      this.canvas.style.display = "block";
      this.canvas.style.width = "100%";
      this.canvas.style.height = "auto";
      this.appendChild(this.canvas);
    }
    this.controller = new AbortController();
    this.follow(this.controller.signal);
  }

  disconnectedCallback() {
    this.controller.abort();
  }

  async follow(signal) {
    while (!signal.aborted) {
      try {
        await this.read(signal);
      } catch (error) {
        if (signal.aborted) return;
      }
      await new Promise((resume) => setTimeout(resume, 1000));
    }
  }

  async read(signal) {
    const response = await fetch(this.getAttribute("src"), { signal, cache: "no-store" });
    if (!response.ok) throw new Error(`stream answered ${response.status}`);
    const type = /;\s*type=([^;\s]+)/.exec(response.headers.get("Content-Type") || "");
    this.mediaType = type ? type[1] : "application/octet-stream";
    const reader = response.body.getReader();
    const pending = new Bytes();
    for (;;) {
      const { value, done } = await reader.read();
      if (done) return;
      pending.add(value);
      let newest = null;
      for (let frame = pending.takeFrame(); frame; frame = pending.takeFrame()) newest = frame;
      if (newest) this.show(newest);
    }
  }

  // Draws a frame unless one is still being decoded: then this one waits
  // as the next, and a newer one replaces it.
  show(frame) {
    this.next = frame;
    if (this.drawing) return;
    this.drawing = true;
    this.drawNext().finally(() => (this.drawing = false));
  }

  async drawNext() {
    while (this.next) {
      const frame = this.next;
      this.next = null;
      const bitmap = await createImageBitmap(new Blob([frame], { type: this.mediaType }));
      if (this.canvas.width !== bitmap.width) this.canvas.width = bitmap.width;
      if (this.canvas.height !== bitmap.height) this.canvas.height = bitmap.height;
      this.canvas.getContext("2d").drawImage(bitmap, 0, 0);
      bitmap.close();
    }
  }
}

// What has arrived and is not a whole frame yet, in one growing buffer.
class Bytes {
  constructor() {
    this.buffer = new Uint8Array(1 << 16);
    this.start = 0;
    this.end = 0;
  }

  add(chunk) {
    if (this.end + chunk.length > this.buffer.length) this.makeRoom(chunk.length);
    this.buffer.set(chunk, this.end);
    this.end += chunk.length;
  }

  makeRoom(more) {
    const used = this.end - this.start;
    let size = this.buffer.length;
    while (size < used + more) size *= 2;
    if (size === this.buffer.length) {
      this.buffer.copyWithin(0, this.start, this.end);
    } else {
      const buffer = new Uint8Array(size);
      buffer.set(this.buffer.subarray(this.start, this.end), 0);
      this.buffer = buffer;
    }
    this.start = 0;
    this.end = used;
  }

  // The next whole frame (a copy), or null when it has not all arrived.
  takeFrame() {
    if (this.end - this.start < 4) return null;
    const b = this.buffer;
    const s = this.start;
    const length = ((b[s] << 24) | (b[s + 1] << 16) | (b[s + 2] << 8) | b[s + 3]) >>> 0;
    if (this.end - s - 4 < length) return null;
    const frame = b.slice(s + 4, s + 4 + length);
    this.start = s + 4 + length;
    return frame;
  }
}

if (!customElements.get("spider-frames")) customElements.define("spider-frames", SpiderFrames);

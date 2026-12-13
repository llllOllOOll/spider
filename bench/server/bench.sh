#!/usr/bin/env bash
# Runs the server benchmark against one build of bench-server and prints one
# JSON object per scenario. Usage: ./bench.sh out/<variant>/bin/bench-server
#
# The server runs on CPUs 0-5 and the load on CPUs 6-11, so the two do not
# share cores. Needs oha and node on PATH.
set -euo pipefail

binary=$1
port=${BENCH_PORT:-8089}
here=$(dirname "$0")
tmp=$(mktemp -d)

BENCH_PORT=$port taskset -c 0-5 "$binary" >/dev/null 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true; rm -rf "$tmp"' EXIT
sleep 1

rss_kib() { awk '/VmRSS/ {print $2}' "/proc/$server/status"; }
load() { taskset -c 6-11 oha --no-tui --output-format json -z "$2" -c "$1" "http://127.0.0.1:$port$3"; }
summary() { node -e '
  const r = JSON.parse(require("fs").readFileSync(0, "utf8"));
  const s = r.summary, p = r.latencyPercentiles;
  console.log(JSON.stringify({ scenario: process.argv[1], rps: Math.round(s.requestsPerSec),
    p50_ms: +(p.p50 * 1000).toFixed(3), p99_ms: +(p.p99 * 1000).toFixed(3),
    success: s.successRate, errors: r.errorDistribution }));' "$1"; }

echo "{\"scenario\":\"start\",\"rss_kib\":$(rss_kib)}"
load 64 3s /plaintext >/dev/null
load 256 15s /plaintext | summary "short /plaintext c=256"
load 256 15s /json | summary "short /json c=256"
echo "{\"scenario\":\"after short load\",\"rss_kib\":$(rss_kib)}"

before=$(rss_kib)
taskset -c 6-11 node "$here/conns.mjs" idle "$port" 10000 20 >"$tmp/idle" &
holder=$!
sleep 12
held=$(rss_kib)
load 64 5s /plaintext | summary "short /plaintext c=64 with 10000 idle"
wait "$holder"
echo "{\"scenario\":\"10000 idle keep-alive\",\"rss_before_kib\":$before,\"rss_held_kib\":$held,\"per_conn_bytes\":$(( (held - before) * 1024 / 10000 )),\"open\":$(tail -1 "$tmp/idle")}"

taskset -c 6-11 node "$here/conns.mjs" slow-head "$port" 1000 40 >"$tmp/slow" &
holder=$!
sleep 6
load 64 10s /plaintext | summary "short /plaintext c=64 with 1000 slow heads"
wait "$holder"
echo "{\"scenario\":\"1000 slow heads, one byte per second\",\"rss_kib\":$(rss_kib),\"timeline\":[$(paste -sd, "$tmp/slow")]}"

before=$(rss_kib)
taskset -c 6-11 node "$here/conns.mjs" slow-read "$port" 200 20 >"$tmp/read" &
holder=$!
sleep 10
held=$(rss_kib)
wait "$holder"
echo "{\"scenario\":\"200 slow readers of 1 MiB\",\"rss_before_kib\":$before,\"rss_held_kib\":$held,\"timeline\":[$(paste -sd, "$tmp/read")]}"


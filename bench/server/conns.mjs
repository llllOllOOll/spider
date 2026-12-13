// Opens many connections and holds them, to measure what idle and slow
// clients cost the server. Usage:
//   node conns.mjs idle <port> <count> <seconds>       one request each, then idle keep-alive
//   node conns.mjs slow-head <port> <count> <seconds>  a request head sent one byte per second
//   node conns.mjs slow-read <port> <count> <seconds>  GET /big, then never read the answer
// Prints how many connections are still open every 5 seconds, as JSON lines.
import net from "node:net";

const [mode, port, count, seconds] = [process.argv[2], +process.argv[3], +process.argv[4], +process.argv[5]];
const head = "GET /plaintext HTTP/1.1\r\nHost: bench\r\n\r\n";
const sockets = [];
let open = 0;
let failed = 0;

for (let i = 0; i < count; i++) connect();
const started = Date.now();
const report = setInterval(() => {
  const elapsed = Math.round((Date.now() - started) / 1000);
  console.log(JSON.stringify({ mode, elapsed, open, failed }));
  if (elapsed < seconds) return;
  clearInterval(report);
  for (const socket of sockets) closeSocket(socket);
}, 5000);

function connect() {
  const socket = net.connect({ port, host: "127.0.0.1" });
  socket.on("connect", () => {
    open++;
    socket.wasOpen = true;
    start(socket);
  });
  socket.on("error", () => failed++);
  socket.on("close", () => {
    clearInterval(socket.timer);
    if (socket.wasOpen) open--;
  });
  sockets.push(socket);
}

function start(socket) {
  if (mode === "idle") return socket.write(head);
  if (mode === "slow-read") {
    socket.write("GET /big HTTP/1.1\r\nHost: bench\r\n\r\n");
    return socket.pause();
  }
  let sent = 0;
  socket.timer = setInterval(() => socket.write(head[sent++ % head.length]), 1000);
}

function closeSocket(socket) {
  clearInterval(socket.timer);
  socket.destroy();
}

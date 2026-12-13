# Server benchmark

Measures Spider's HTTP server path with an app that has nothing else in it:
short answers, idle keep-alive connections, slow request heads and clients
that read slowly.

```sh
cd bench/server
zig build -Doptimize=ReleaseFast --prefix out/epoll
zig build -Doptimize=ReleaseFast -Dzio_linux_backend=io_uring --prefix out/io_uring
./bench.sh out/epoll/bin/bench-server
```

`bench.sh` prints one JSON line per scenario: requests per second with p50
and p99 for short answers, the server's memory before and while 10,000 idle
connections are open, and how long 1,000 slow request heads and 200 slow
readers stay connected. It runs the server on CPUs 0-5 and the load on CPUs
6-11, and needs `oha` and `node` on `PATH`.

The app also has `/block`, whose handler holds its thread for 50 ms without
telling the runtime (a call that blocks). Load it while measuring
`/plaintext` to see what a blocking handler costs the other requests:
`bench.sh` does not, since the answer depends on how many are in flight.

`-Dzio_linux_backend` picks zio's event loop on Linux: `epoll` (Spider's
default), `io_uring`, or `auto` (io_uring, falling back to epoll when the
kernel refuses it, as under Docker's default seccomp profile).

//! Dragonfly, the HTTP server Spider uses: the API an application or a
//! framework imports. It sees the handler seam and the server, nothing else.

/// The seam with the application: Request, Response, Cancel and ConnInfo.
pub const handler = @import("handler");
/// The server: configuration, start and Shutdown.
pub const server = @import("server");

test {
    _ = handler;
    _ = server;
}

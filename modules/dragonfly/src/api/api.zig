//! Dragonfly, the HTTP server Spider uses: the API an application or a
//! framework imports. It sees the handler seam, the server, its limits and
//! its events, nothing else.

/// The seam with the application: Request, Response, Cancel and ConnInfo.
pub const handler = @import("handler");
/// The server: configuration, start and Shutdown.
pub const server = @import("server");
/// The ceilings and deadlines, and `validate`, which the server's
/// configuration must pass.
pub const limits = @import("limits");
/// The events the server reports, and the sink that receives them.
pub const events = @import("events");

test {
    _ = handler;
    _ = server;
    _ = limits;
    _ = events;
}

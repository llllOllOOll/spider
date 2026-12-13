//! Internal: an exchange that keeps in memory what the server would send,
//! for the stream's tests.
const handler = @import("handler");
const exchange = @import("exchange.zig");

/// The connection's side, in memory: a scripted body, and what was sent.
pub const Fake = struct {
    body: []const u8 = "",
    body_failure: ?exchange.ExchangeError = null,
    write_failure: ?exchange.ExchangeError = null,
    status: ?u16 = null,
    length: ?u64 = null,
    sent: [256]u8 = undefined,
    sent_len: usize = 0,
    finished: bool = false,
    buffered: []const u8 = "",

    pub fn readBody(fake: *Fake, buffer: []u8) exchange.ExchangeError!usize {
        if (fake.body.len == 0) {
            if (fake.body_failure) |failure| return failure;
            return 0;
        }
        const n = @min(buffer.len, fake.body.len);
        @memcpy(buffer[0..n], fake.body[0..n]);
        fake.body = fake.body[n..];
        return n;
    }

    pub fn sendHead(fake: *Fake, status: u16, fields: []const handler.Field, length: ?u64) exchange.ExchangeError!void {
        _ = fields;
        if (fake.write_failure) |failure| return failure;
        fake.status = status;
        fake.length = length;
    }

    pub fn sendBody(fake: *Fake, bytes: []const u8) exchange.ExchangeError!void {
        if (fake.write_failure) |failure| return failure;
        @memcpy(fake.sent[fake.sent_len..][0..bytes.len], bytes);
        fake.sent_len += bytes.len;
    }

    pub fn finish(fake: *Fake) exchange.ExchangeError!void {
        if (fake.write_failure) |failure| return failure;
        fake.finished = true;
    }

    pub fn takeOver(fake: *Fake) exchange.ExchangeError!handler.Taken {
        return .{ .stream = undefined, .buffered = fake.buffered };
    }

    pub fn body_sent(fake: *const Fake) []const u8 {
        return fake.sent[0..fake.sent_len];
    }
};

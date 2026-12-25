const std = @import("std");
const root = @import("../zero.zig");
const utils = root.utils;
const rdz = @This();
const Self = @This();

const rediz = root.rediz;
const SET = rediz.commands.strings.SET;
const OrErr = rediz.types.OrErr;
const Client = rediz.Client;

allocator: std.mem.Allocator,
log: *root.logger = undefined,
metricz: *root.metricz = undefined,
rbuf: [1024]u8 = undefined,
wbuf: [1024]u8 = undefined,
// Live connection. `reader` and `writer` each own a copy of the stream from
// `addr.connect`, so the socket stays open for the app's lifetime and
// `rediz.Client` (which borrows their interfaces) never points at freed
// memory. They must live in this heap struct, not on the stack of
// `wireRedis`: a stack copy is reclaimed before first use, and the client then
// writes through a dangling vtable (general-protection fault). `conn` is kept
// so teardown can close the socket; Reader and Writer expose no `close` of
// their own.
conn: std.Io.net.Stream = undefined,
reader: std.Io.net.Stream.Reader = undefined,
writer: std.Io.net.Stream.Writer = undefined,
// Canonical Redis client. KV, the rate limiter and the health probe all send
// through it and serialize on `mu`, so concurrent RESP frames cannot
// interleave on the one shared socket.
client: rediz.Client = undefined,
mu: std.Io.Mutex = .init,
// Reconnect parameters captured at startup. A dead socket can be rebuilt in
// place because `reader`, `writer` and `client` stay at the same addresses, so
// every consumer heals without re-pointing. `addr` is the resolved endpoint;
// `pass` points at app-lifetime config memory.
addr: std.Io.net.IpAddress = undefined,
pass: []const u8 = "",

pub fn create(allocator: std.mem.Allocator) !*rdz {
    const rz = try allocator.create(rdz);
    errdefer allocator.destroy(rz);
    // `allocator.create` returns uninitialized memory. Assign the whole struct
    // literal so every default applies, notably `mu = .init`. Setting only
    // `client` left the mutex state as garbage and locked forever.
    rz.* = .{ .allocator = allocator };
    return rz;
}

/// Re-establish the shared socket after an outage. Reuse the same heap
/// `reader`, `writer` and `client` slots so `container.redis`, which borrows
/// their `.interface` addresses, heals transparently. On failure, the caller
/// still reports the outage.
pub fn reconnect(self: *Self) !void {
    self.mu.lockUncancelable(utils.io);
    defer self.mu.unlock(utils.io);
    // Best-effort close of the dead socket.
    self.conn.close(utils.io);
    const connection = self.addr.connect(utils.io, .{ .mode = .stream }) catch return error.RedisConnectFailed;
    self.conn = connection;
    self.reader = connection.reader(utils.io, &self.rbuf);
    self.writer = connection.writer(utils.io, &self.wbuf);
    self.client = try Client.init(utils.io, &self.reader.interface, &self.writer.interface, .{ .user = null, .pass = self.pass });
    const pong = self.client.sendAlloc([]u8, self.allocator, .{"ping"}) catch return error.RedisConnectFailed;
    self.allocator.free(pong);
}

pub fn close(self: *Self) void {
    // Close the underlying socket once. The Reader and Writer copies become
    // unused. The caller frees this wrapper.
    self.conn.close(utils.io);
}

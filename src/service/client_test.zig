const std = @import("std");
const root = @import("../zero.zig");
const Client = @import("client.zig");

// Tests for `service/client.zig`, split out so the source file stays free of
// test code. Only tests reachable through `pub` symbols live here. The
// `isConnectionError` test stays in `client.zig` because that helper is
// file-private.

test "client: downstream rate limiter is created from options and trips" {
    // Allocate everything in an arena and free the arena afterwards. A full
    // `zul.Client.deinit()` needs a live Io loop that unit tests do not provide,
    // so skip it and release the arena (no leak, no crash).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var c: root.container = .{ .allocator = alloc };
    const cli = try Client.createWithConfig(
        &c,
        "svc",
        "http://localhost",
        .{ .rateLimiter = .{ .allocator = alloc, .enabled = true, .limit = 1, .window_ms = 60_000 } },
    );

    // The limiter instance comes from ServiceOptions.
    try std.testing.expect(cli.limiter != null);

    // The first call is allowed; the second exceeds the per-service window.
    // This exercises the same gate as `createAndSendRequest` (no network here).
    try cli.limiter.?.before();
    try std.testing.expectError(error.RateLimited, cli.limiter.?.before());
}

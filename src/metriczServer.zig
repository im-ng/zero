const std = @import("std");
const root = @import("zero.zig");
const server = @This();
const Self = @This();
const Thread = std.Thread;
const httpz = root.httpz;
const constants = root.constants;
const utils = root.utils;

// Pointer to the app metric registry, set in `create()`. The standalone metrics
// server has no `Context`, so the `/metrics` handler reaches the registry
// through this single-process global.
var appMetricz: ?*root.metricz = null;

/// Address where the standalone /metrics listener binds. `.all` exposes it on
/// the pod/service IP (the default). `.localhost` keeps it pod-private and
/// needs a same-pod sidecar or port-forward for Prometheus to scrape it.
pub const BindAddress = enum { all, localhost };

port: u16 = 0,
bind: BindAddress = .all,
container: *root.container = undefined,
m: httpz.Server(void) = undefined,

pub fn create(allocator: std.mem.Allocator, container: *root.container) !*server {
    const mzs = try allocator.create(server);
    errdefer allocator.destroy(mzs);

    mzs.* = .{
        .container = container,
    };

    mzs.port = try container.config.getAsInt("METRICS_PORT");
    if (mzs.port == 0) {
        mzs.port = constants.METRICZ_PORT;
    }

    const bind_raw = container.config.get("METRICS_BIND");
    mzs.bind = parseBind(bind_raw) catch {
        const msg = try std.fmt.allocPrint(
            allocator,
            "invalid METRICS_BIND={s}; expected all or localhost",
            .{bind_raw},
        );
        defer allocator.free(msg);
        container.log.err(msg);
        return error.InvalidMetricsBind;
    };

    appMetricz = container.metricz;

    return mzs;
}

fn parseBind(raw: []const u8) !BindAddress {
    if (raw.len == 0 or std.ascii.eqlIgnoreCase(raw, "all")) return .all;
    if (std.ascii.eqlIgnoreCase(raw, "localhost")) return .localhost;
    return error.InvalidMetricsBind;
}

pub fn Run(self: *Self) !Thread {
    self.m = try httpz.Server(void).init(
        self.container.io,
        self.container.allocator,
        .{
            .address = switch (self.bind) {
                // Prometheus scrapes the pod/service IP by default. Use
                // METRICS_BIND=localhost only with a same-pod sidecar.
                .all => httpz.Config.Address.all(self.port),
                .localhost => httpz.Config.Address.localhost(self.port),
            },
        },
        {},
    );

    var router = try self.m.router(.{});
    router.get("/metrics", metrics, .{});

    return try self.m.listenInNewThread();
}

fn metrics(_: *httpz.Request, res: *httpz.Response) !void {
    if (appMetricz) |mz| {
        // Use a scoped arena per scrape instead of the global page_allocator, so
        // the metrics endpoint does not accumulate unbounded kernel pages.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();

        try mz.writeRaw(arena.allocator(), res.writer());
    }
}

/// Close the listener so the metrics thread unblocks and exits. Safe to call
/// from a signal handler (no allocation or teardown). Pair it with `deinit()`
/// after the thread has been joined.
pub fn stop(self: *Self) void {
    self.m.stop();
}

pub fn deinit(self: *Self) void {
    self.m.deinit();
}

test "METRICS_BIND parsing" {
    try std.testing.expectEqual(BindAddress.all, try parseBind(""));
    try std.testing.expectEqual(BindAddress.all, try parseBind("all"));
    try std.testing.expectEqual(BindAddress.all, try parseBind("All"));
    try std.testing.expectEqual(BindAddress.localhost, try parseBind("localhost"));
    try std.testing.expectEqual(BindAddress.localhost, try parseBind("LOCALHOST"));
    try std.testing.expectError(error.InvalidMetricsBind, parseBind("0.0.0.0"));
}

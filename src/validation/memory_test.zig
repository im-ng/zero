const std = @import("std");
const root = @import("zero");

const httpz = root.httpz;
const Context = root.Context;
const utils = root.utils;

/// Byte-counting allocator for the memory-validation harness. The canonical
/// definition is in `src/bench/allocCount.zig`, so the bench alloc-probe and the
/// test suite share one implementation.
pub const CountingAllocator = @import("../bench/allocCount.zig").CountingAllocator;

/// Minimal container with null optional backend fields, so Context.init never
/// dereferences a missing client. The allocator is the counting allocator under
/// test, so leaks from container.allocator are observed. Otherwise the container
/// is inert.
fn mockContainer(allocator: std.mem.Allocator) root.container {
    return root.container{
        .allocator = allocator,
        .appName = undefined,
        .appVersion = undefined,
        .log = undefined,
        .config = undefined,
        .metricz = undefined,
        .authProvider = undefined,
        .redis = null,
        .rdz = null,
        .SQL = null,
        .SQLite = null,
        .datasource = undefined,
        .services = null,
        .mqtt = null,
        .Kafka = null,
        .Nats = null,
        .pubSub = null,
    };
}

// HTTP flow: Context.allocator is set to the per-request req.arena, which httpz
// resets after every request. Allocations made through ctx.allocator during the
// request must therefore return to baseline.
test "http request context reclaims all allocations via req.arena" {
    var da = std.heap.DebugAllocator(.{}){};
    var ca = CountingAllocator.init(da.allocator());
    const alloc = ca.allocator();
    var c = mockContainer(alloc);
    // httpz.testing builds a valid Request/Response pair. An uninitialized
    // `undefined` pair crashed in Context.init when it read req.header().
    const config = httpz.Config{};
    var t = httpz.testing.init(config);
    defer t.deinit();

    const N: usize = 5000;
    var i: usize = 0;
    while (i < N) : (i += 1) {
        var req_arena = std.heap.ArenaAllocator.init(alloc);
        {
            var ctx = try Context.init(req_arena.allocator(), &c, t.req, t.res);
            // Simulate a handler that allocates through the context allocator,
            // including the formatting helper used for log lines.
            const buf = try ctx.allocator.alloc(u8, 100);
            _ = buf;
            const msg = try utils.combine(ctx.allocator, "request {d} handled", .{i});
            _ = msg;
            ctx.cleanup();
        }
        req_arena.deinit();
    }

    try std.testing.expect(ca.outstanding() == 0);
}

// Cron flow: each job execution builds a fresh child ArenaAllocator and destroys
// it after the job returns. Allocations through ctx.allocator must return to
// baseline.
test "cron job context reclaims all allocations via per-job child arena" {
    var da = std.heap.DebugAllocator(.{}){};
    var ca = CountingAllocator.init(da.allocator());
    const alloc = ca.allocator();
    var c = mockContainer(alloc);
    const config = httpz.Config{};
    var t = httpz.testing.init(config);
    defer t.deinit();

    const N: usize = 5000;
    var i: usize = 0;
    while (i < N) : (i += 1) {
        var child = try alloc.create(std.heap.ArenaAllocator);
        child.* = std.heap.ArenaAllocator.init(alloc);
        {
            var ctx = try Context.init(child.allocator(), &c, t.req, t.res);
            const buf = try ctx.allocator.alloc(u8, 64);
            _ = buf;
            const msg = try utils.combine(ctx.allocator, "cron job {d} ran", .{i});
            _ = msg;
            ctx.cleanup();
        }
        child.deinit();
        alloc.destroy(child);
    }

    try std.testing.expect(ca.outstanding() == 0);
}

// Pub/sub message-path regression test. The former per-message leak was the
// logger timestamp: utils.timestampz allocates without freeing, and backends
// logged on the message path with the long-lived container.allocator. The logger
// now frees its timestamp in each uppercase method (Debug/Info/Any/Warn/Err/
// Fatal). This test drives log.Any and asserts no net growth. A DebugAllocator
// backs the counter so the one-time logger struct also frees cleanly.
test "pubsub message path reclaims per-message allocations (no surge)" {
    var da = std.heap.DebugAllocator(.{}){};
    const backing = da.allocator();
    var ca = CountingAllocator.init(backing);
    const alloc = ca.allocator();
    const log = try root.logger.create(alloc);

    const N: usize = 5000;
    var i: usize = 0;
    while (i < N) : (i += 1) {
        // Mirror the per-message path: src/pubsub/* calls
        // log.Any(container.allocator, err), and timestampz is freed via defer.
        log.Any(alloc, error.ValidationFailed);
    }

    // Free the logger before measuring so only unfreed leaked bytes remain.
    log.deinit();

    try std.testing.expect(ca.outstanding() == 0);
}

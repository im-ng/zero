const std = @import("std");
const root = @import("../../zero.zig");

const Interface = root.Datasource;
const Dialect = root.datasourceInterface.Dialect;
const MockBackend = root.datasourceInterface.MockBackend;

// Tests for the type-erased SQL interface, split out of interface.zig (over
// 500 lines) so the source file stays free of test code. The mock backend
// needs no database driver, so these run in the plain unit-test build.

test "interface: an unconfigured handle fails every call with SQLNotConfigured" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ds = Interface.unconfigured();
    var ctx: root.Context = undefined;
    ctx.allocator = arena.allocator();

    const Row = struct { id: i64 };

    try std.testing.expectEqual(Dialect.none, ds.dialect);
    try std.testing.expectError(error.SQLNotConfigured, ds.exec(&ctx, "INSERT INTO t (id) VALUES (?)", .{@as(i64, 1)}));
    try std.testing.expectError(error.SQLNotConfigured, ds.queryRow(&ctx, Row, "SELECT id FROM t WHERE id = ?", .{@as(i64, 1)}));
    try std.testing.expectError(error.SQLNotConfigured, ds.queryRows(&ctx, Row, "SELECT id FROM t", .{}));
    try std.testing.expectError(error.SQLNotConfigured, ds.begin());
    try std.testing.expectError(error.SQLNotConfigured, ds.commit());

    // `rollback` cannot return an error. Nothing was ever begun on this handle,
    // so it has nothing to roll back and must not touch the backend pointer.
    ds.rollback();
}

test "interface: teardown leaves a shared transaction alone unless this handle opened it" {
    // DuckDB and DuckGres keep transaction state on one object that every
    // request shares. `ptr` is left undefined on purpose: the ownership check
    // must return before any backend call, and a dispatch would crash here.
    inline for (.{ Dialect.duckdb, Dialect.duckgres }) |dialect| {
        var stranger = Interface{ .ptr = undefined, .dialect = dialect };
        stranger.rollback();
        try std.testing.expect(stranger.tx_open == false);
    }
}

test "interface: begin marks the handle as the transaction owner" {
    var mock: MockBackend = .{};
    var ds = Interface.init(&mock, .mock, null, null);

    // A per-request session tracks its own transaction, so teardown always
    // reaches the backend. Its rollback is a no-op when no transaction is open.
    ds.rollback();
    try std.testing.expectEqual(@as(u32, 1), mock.rollback_calls);

    try ds.begin();
    try std.testing.expect(ds.tx_open);
    try ds.commit();
    try std.testing.expect(ds.tx_open == false);
    try std.testing.expectEqual(@as(u32, 1), mock.begin_calls);
    try std.testing.expectEqual(@as(u32, 1), mock.commit_calls);

    try ds.begin();
    ds.rollback();
    try std.testing.expect(ds.tx_open == false);
    try std.testing.expectEqual(@as(u32, 2), mock.rollback_calls);
}

const std = @import("std");
const root = @import("../zero.zig");

const Context = root.Context;
const migrate = root.migrate;
const utils = root.utils;

fn activeBackend(ctx: *Context) root.nosqlInterface.Backend {
    return ctx.container.nosql_backend orelse .cassandra;
}

fn couchbaseBucket(ctx: *Context) []const u8 {
    return ctx.container.config.get("COUCHBASE_BUCKET");
}

/// Creates the `zero_migrations` table if absent. Cassandra stores it as a CQL
/// table. Couchbase stores each applied migration in the `zero_migrations`
/// document, so no DDL is needed. Other backends do not use the migration table.
pub fn checkAndCreateMigrationTable(ctx: *Context) !void {
    const n = ctx.NoSQL orelse return;
    switch (activeBackend(ctx)) {
        .cassandra => {
            try n.put(ctx, "CREATE TABLE IF NOT EXISTS zero_migrations (" ++
                "epoch bigint, execution text, start_time text, duration bigint, " ++
                "PRIMARY KEY (epoch))");
            ctx.info("nosql migration table created");
        },
        .couchbase, .arangodb, .mongodb, .mock => {},
    }
}

/// Highest applied `epoch`, or 0 when none exists. Parses the JSON array that
/// the Cassandra and Couchbase clients return. Frees the buffer and parsed tree.
pub fn lastMigration(ctx: *Context) !i64 {
    const n = ctx.NoSQL orelse return 0;
    var owned: ?[]const u8 = null;
    defer if (owned) |stmt| ctx.allocator.free(stmt);

    const raw = switch (activeBackend(ctx)) {
        .cassandra => n.query(ctx, "SELECT epoch, execution, start_time, duration FROM zero_migrations") catch return 0,
        .couchbase => blk: {
            const bucket = couchbaseBucket(ctx);
            if (bucket.len == 0) return 0;
            owned = try std.fmt.allocPrint(
                ctx.allocator,
                "SELECT epoch FROM `{s}` USE KEYS \"zero_migrations\"",
                .{bucket},
            );
            break :blk n.query(ctx, owned.?) catch return 0;
        },
        .arangodb, .mongodb, .mock => return 0,
    };
    defer ctx.allocator.free(raw);

    var parsed = std.json.parseFromSlice(
        std.json.Value,
        ctx.allocator,
        raw,
        .{ .ignore_unknown_fields = true },
    ) catch return 0;
    defer parsed.deinit();

    if (parsed.value != .array) return 0;
    var max_epoch: i64 = 0;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        if (item.object.get("epoch")) |e| {
            if (e == .integer and e.integer > max_epoch) {
                max_epoch = e.integer;
            }
        }
    }
    return max_epoch;
}

/// Records an applied migration. Cassandra uses the CQL table. Couchbase
/// upserts the `zero_migrations` document. Other backends skip the record.
pub fn insertMigration(ctx: *Context, m: *const migrate, duration: u64) !void {
    const n = ctx.NoSQL orelse return;
    const startTime = try utils.sqlTimestampz(ctx.allocator);
    defer ctx.allocator.free(startTime);

    switch (activeBackend(ctx)) {
        .cassandra => {
            const stmt = try std.fmt.allocPrint(
                ctx.allocator,
                "INSERT INTO zero_migrations (epoch, execution, start_time, duration) VALUES ({d}, 'UP', '{s}', {d})",
                .{ m.migrationNumber, startTime, duration },
            );
            defer ctx.allocator.free(stmt);
            try n.put(ctx, stmt);
        },
        .couchbase => {
            const bucket = couchbaseBucket(ctx);
            if (bucket.len == 0) return;
            const quoted_time = try std.json.Stringify.valueAlloc(ctx.allocator, startTime, .{});
            defer ctx.allocator.free(quoted_time);
            const stmt = try std.fmt.allocPrint(
                ctx.allocator,
                "UPSERT INTO `{s}` (KEY, VALUE) VALUES (\"zero_migrations\", {{\"epoch\": {d}, \"execution\": \"UP\", \"start_time\": {s}, \"duration\": {d}}})",
                .{ bucket, m.migrationNumber, quoted_time, duration },
            );
            defer ctx.allocator.free(stmt);
            try n.put(ctx, stmt);
        },
        .arangodb, .mongodb, .mock => {},
    }
}

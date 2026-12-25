const std = @import("std");
const migration = @This();
const Self = @This();
const root = @import("../zero.zig");

const httpz = root.httpz;
const Context = root.Context;
const SQL = root.SQL;
const util = root.utils;
const migrate = root.migrate;
const zdt = root.zdt;
const utils = root.utils;

const sqlMigrator = @import("./SQL.zig");
const nosqlMigrator = @import("./NoSQL.zig");

request: *httpz.Request = undefined,
response: *httpz.Response = undefined,
map: std.StringHashMap(*const migrate) = undefined,
keys: std.array_list.Managed(i64) = undefined,
container: *root.container = undefined,

pub fn create(c: *root.container) !*migration {
    const m = try c.allocator.create(migration);
    errdefer c.allocator.destroy(m);

    m.* = .{
        .container = c,
    };

    m.map = std.StringHashMap(*const migrate).init(m.container.allocator);
    m.keys = std.array_list.Managed(i64).init(m.container.allocator);

    return m;
}

/// Frees the migration registry maps and the `migration` struct.
pub fn deinit(self: *Self) void {
    // `map` keys are duped copies owned by the registry. `map.deinit()` frees
    // the buckets but not the key slices, so free the slices first.
    var it = self.map.iterator();
    while (it.next()) |e| {
        self.container.allocator.free(e.key_ptr.*);
    }
    self.map.deinit();
    self.keys.deinit();
    self.container.allocator.destroy(self);
}

pub fn run(self: *Self) anyerror!void {
    std.mem.sort(i64, self.keys.items, {}, std.sort.asc(i64));

    var context = try Context.init(
        self.container.allocator,
        self.container,
        null,
        self.response,
    );
    const ctx = &context;

    // The migration context is stack-allocated and torn down at the end of this
    // function, so free the heap-allocated Postgres or MySQL session it holds.
    // SQLite, DuckDB and ClickHouse reuse a borrowed connection and need no
    // cleanup. The per-request arena does the same for HTTP traffic by resetting.
    defer {
        // Postgres and MySQL each hand the migration context its own heap
        // session (borrowing the shared pool); free it here. `destroy` must
        // match the concrete session type because it sizes the free from it.
        if (self.container.SQL != null) {
            const session = @as(*root.SQL, @ptrCast(@alignCast(ctx.SQL.ptr)));
            ctx.allocator.destroy(session);
        } else if (self.container.MySQL != null) {
            const session = @as(*root.MySQL, @ptrCast(@alignCast(ctx.SQL.ptr)));
            ctx.allocator.destroy(session);
        }
    }

    const relational_configured = self.container.SQL != null or self.container.MySQL != null or self.container.SQLite != null or self.container.DuckDB != null or self.container.ClickHouse != null or self.container.DuckGres != null;
    const nosql_configured = self.container.NoSQL != null;

    var rel_last: i64 = 0;
    var nosql_last: i64 = 0;

    if (relational_configured) {
        try sqlMigrator.checkAndCreateMigrationTable(ctx);
        rel_last = try sqlMigrator.lastMigration(ctx);

        // Serialize migration runs across replicas with a session-level advisory
        // lock, so two app instances starting at once cannot apply the same
        // migration concurrently. Postgres only: SQLite, DuckDB and ClickHouse
        // have no advisory locks.
        if (self.container.datasource.dialect == .postgres) {
            _ = ctx.SQL.exec(ctx, "SELECT pg_advisory_lock(9112025)", .{}) catch |err| {
                ctx.any(err);
                return error.MigrationLockFailed;
            };

            defer {
                _ = ctx.SQL.exec(ctx, "SELECT pg_advisory_unlock(9112025)", .{}) catch {};
            }
        }
    }

    if (nosql_configured) {
        try nosqlMigrator.checkAndCreateMigrationTable(ctx);
        nosql_last = try nosqlMigrator.lastMigration(ctx);
    }

    for (self.keys.items) |key| {
        const keyAsString = try std.fmt.allocPrint(
            ctx.allocator,
            "{d}",
            .{key},
        );
        defer ctx.allocator.free(keyAsString);

        const value = self.map.get(keyAsString);

        if (value) |m| {
            // Per-dialect scoping: a relational migration tagged with one dialect
            // runs only when that dialect is the active `ctx.SQL`. A pack ships
            // postgres, sqlite, duckdb and clickhouse DDL together; only the
            // live dialect's version is applied. The rest are skipped and stay
            // pending for when that backend is selected.
            if (m.target == .relational and m.dialect != null and
                m.dialect != self.container.datasource.dialect)
            {
                self.migrationSkipped(ctx, m);
                continue;
            }

            // Per-backend scoping: a NoSQL migration tagged with one backend runs
            // only when that backend is the active `ctx.NoSQL`. This keeps CQL and
            // N1QL DDL from cross-applying between Cassandra and Couchbase.
            if (m.target == .nosql and m.backend != null and
                m.backend != self.container.nosql_backend)
            {
                self.migrationSkipped(ctx, m);
                continue;
            }

            const last = if (m.target == .relational) rel_last else nosql_last;
            if (m.migrationNumber <= last) {
                self.migrationSkipped(ctx, m);
                continue;
            }

            const start = utils.nowMonotonic();

            if (m.target == .relational) {
                if (!relational_configured) {
                    ctx.err("relational migration skipped: no relational datasource configured");
                    continue;
                }

                ctx.SQL.begin() catch |err| {
                    ctx.any(err);
                    continue;
                };

                m.run(ctx) catch |err| {
                    self.executionError(ctx, m);
                    ctx.any(err);
                    // Do not record a failed migration as applied. Roll back what
                    // it did so no partial apply remains, and leave it unrecorded
                    // so the next run retries it instead of masking it as UP and
                    // skipping it forever.
                    ctx.SQL.rollback();
                    continue;
                };

                const duration: u64 = @as(u64, @intCast(@divFloor(utils.elapsedNanos(start), 1_000_000)));

                _ = sqlMigrator.insertMigration(ctx, m, duration) catch |err| {
                    ctx.any(err);
                    ctx.SQL.rollback();
                    continue;
                };

                ctx.SQL.commit() catch |err| {
                    ctx.any(err);
                    ctx.SQL.rollback();
                    continue;
                };

                self.migrationCompleted(ctx, m);
            } else {
                if (!nosql_configured) {
                    ctx.err("nosql migration skipped: no NoSQL datasource configured");
                    continue;
                }

                m.run(ctx) catch |err| {
                    self.executionError(ctx, m);
                    ctx.any(err);
                    // NoSQL and CQL have no transactions, so a failed migration
                    // is left unrecorded (retried on the next run) instead of
                    // rolled back.
                    continue;
                };

                const duration: u64 = @as(u64, @intCast(@divFloor(utils.elapsedNanos(start), 1_000_000)));

                nosqlMigrator.insertMigration(ctx, m, duration) catch |err| {
                    ctx.any(err);
                    continue;
                };

                self.migrationCompleted(ctx, m);
            }
        }
    }
}

pub fn migrationKey(_: *Self, ctx: *Context, m: *const migrate) ![]const u8 {
    const msg = try util.toStringFromInt(ctx.allocator, "{d}", m.migrationNumber);
    return msg;
}

pub fn migrationCompleted(self: *Self, ctx: *Context, m: *const migrate) void {
    _ = self;

    const msg = std.fmt.allocPrint(ctx.allocator, "{d}: migration completed  ", .{m.migrationNumber}) catch return;
    ctx.info(msg);
    ctx.allocator.free(msg);
}

pub fn migrationSkipped(self: *Self, ctx: *Context, m: *const migrate) void {
    _ = self;

    const msg = std.fmt.allocPrint(ctx.allocator, "{d}: migration is skipped  ", .{m.migrationNumber}) catch return;
    ctx.debug(msg);
    ctx.allocator.free(msg);
}

pub fn executionError(self: *Self, ctx: *Context, m: *const migrate) void {
    _ = self;

    const msg = std.fmt.allocPrint(ctx.allocator, "{d}: migration has execution error  ", .{m.migrationNumber}) catch return;
    ctx.err(msg);
    ctx.allocator.free(msg);
}

const std = @import("std");
const root = @import("../../zero.zig");
const utils = root.utils;
const constants = root.constants;
const SQL = @This();
const Self = @This();

const pgz = root.pgz;
const Results = root.pgz.Result;
const QueryRow = root.pgz.QueryRow;
const context = root.Context;
const sqlStats = root.metricz.AppSQLStatsLabel;
const Mapper = root.pgz.Mapper;

/// Hard limit on rows one query can materialize in memory. A larger result set
/// indicates a runaway query without a LIMIT. Fail fast instead of growing the
/// allocator without bound.
const max_query_rows: usize = 10_000;

/// Exact translated length. Each `?` (1 byte) becomes `$` plus digits(k).
fn Plen(comptime q: []const u8) usize {
    comptime {
        var qs: usize = 0;
        var hi: usize = 0;
        for (q) |c| {
            if (c == '?') {
                qs += 1;
                if (qs >= 10) {
                    hi += 1;
                }
            }
        }
        return q.len + qs + hi;
    }
}

/// Translate `?` placeholders to Postgres `$1..$n` form at comptime. `pgz`
/// sends the SQL verbatim in the Parse message, where only `$n` is valid and
/// `?` is a syntax error. Queries without `?`, such as `$n` queries and DDL,
/// pass through unchanged. A `?` inside a SQL string literal is also translated,
/// so do not put bare `?` in string literals (the MySQL interpolator has the
/// same rule). This mirrors `std.fmt.comptimePrint`: it is `inline` and returns
/// `*const [N]u8` because a comptime-built slice cannot cross a runtime return.
inline fn Placeholders(comptime q: []const u8) *const [Plen(q)]u8 {
    comptime {
        @setEvalBranchQuota(q.len * 10 + 1000);
        var buf: [Plen(q)]u8 = undefined;
        var o: usize = 0;
        var k: usize = 1;
        for (q) |c| {
            if (c == '?') {
                buf[o] = '$';
                o += 1;
                if (k >= 10) {
                    buf[o] = '0' + @as(u8, @intCast(k / 10));
                    o += 1;
                }
                buf[o] = '0' + @as(u8, @intCast(k % 10));
                o += 1;
                k += 1;
            } else {
                buf[o] = c;
                o += 1;
            }
        }
        const final = buf;
        return &final;
    }
}

sql: *pgz.Pool,
log: *root.logger,
metricz: *root.metricz = undefined,
config: *dbConfig = undefined,
options: *pgz.Pool.Opts = undefined,
allocator: std.mem.Allocator = undefined,
lastId: i64 = 0,
rows: usize = 0,
// When non-null, all statements run on this pinned connection. This lets a
// group of writes run in one transaction (see begin, commit, and rollback).
transaction_conn: ?*pgz.Conn = null,
/// Statement timeout in milliseconds for each query and exec. `null` disables
/// the timeout.
statement_timeout_ms: ?u32 = constants.DEFAULT_STATEMENT_TIMEOUT_MS,

pub const dbConfig = struct {
    databaseName: []const u8 = undefined,
    hostname: []const u8 = undefined,
    username: []const u8 = undefined,
    password: []const u8 = undefined,
    dialect: []const u8 = undefined,
    port: []const u8 = undefined,
    sslMode: []const u8 = undefined,
    charSet: []const u8 = undefined,
};

pub fn create(allocator: std.mem.Allocator, c: *dbConfig, l: *root.logger, m: *root.metricz) !*SQL {
    const source = try allocator.create(SQL);
    errdefer allocator.destroy(source);
    source.config = c;
    source.log = l;
    source.metricz = m;
    source.transaction_conn = null;
    return source;
}

/// Close the underlying connection pool. Request-scoped sessions borrow this
/// pool and are freed through their request arenas.
pub fn deinit(self: *SQL) void {
    self.sql.deinit();
}

/// Build a per-request session that borrows the shared connection `Pool` and
/// keeps its own transaction, last-ID, and row state. `Context.init` gives each
/// HTTP request this session, so concurrent requests never share a transaction
/// connection or overwrite each other's `lastId` and `rows`. The request arena
/// frees the returned pointer when the request ends.
pub fn createSession(allocator: std.mem.Allocator, shared: *SQL) !*SQL {
    const session = try allocator.create(SQL);
    session.* = SQL{
        .sql = shared.sql,
        .log = shared.log,
        .metricz = shared.metricz,
        .config = shared.config,
        .options = shared.options,
        .allocator = shared.allocator,
        .lastId = 0,
        .rows = 0,
        .transaction_conn = null,
        .statement_timeout_ms = shared.statement_timeout_ms,
    };
    return session;
}

pub fn Dialect(self: *Self) []const u8 {
    return self.config.dialect;
}

pub fn recordMetrics(self: *Self, duration: f32, query: []const u8, queryType: []const u8) void {
    // Raw SQL text is unbounded and would create one series per query shape, so
    // it is never a label. The operation is a small fixed set and a useful
    // dimension.
    _ = query;
    self.metricz.sqlResponse(
        .{
            .hostname = "",
            .database = "",
            .query = "",
            .operation = queryType,
        },
        duration,
        // Metrics emission must never fail a request. A dropped sample is acceptable.
    ) catch {};
}

pub fn queryRowContext(self: *Self, ctx: *context, comptime Type: type, comptime query: []const u8, args: anytype) !?Type {
    return self.queryRow(ctx, Type, query, args);
}

pub fn queryRowsContext(self: *Self, ctx: *context, comptime Type: type, comptime query: []const u8, args: anytype) ![]Type {
    return self.queryRows(ctx, Type, query, args);
}

pub fn queryRow(self: *Self, ctx: *context, comptime Type: type, comptime query: []const u8, args: anytype) !?Type {
    const start = utils.nowMonotonic();

    const conn = try self.acquireConn();
    defer self.releaseConn(conn);

    var maybe = conn.rowOpts(
        Placeholders(query),
        args,
        .{ .timeout = self.statement_timeout_ms },
    ) catch |err| {
        if (err == error.PG) {
            if (conn.err) |pge| {
                self.log.err(pge.message);
            }
        }
        return err;
    };

    const duration: f32 = utils.elapsedMs(start);
    self.recordMetrics(duration, query, "select");

    if (maybe) |*row| {
        // Best-effort: a row deinit error after a successful parse is harmless. It
        // must not shadow the decoded value.
        defer row.deinit() catch {};
        return try row.to(Type, .{ .allocator = ctx.allocator });
    }
    return null;
}

pub fn queryRows(self: *Self, ctx: *root.Context, comptime Type: type, comptime query: []const u8, args: anytype) ![]Type {
    const start = utils.nowMonotonic();

    const conn = try self.acquireConn();
    defer self.releaseConn(conn);

    const rows = conn.queryOpts(
        Placeholders(query),
        args,
        .{ .column_names = true, .timeout = self.statement_timeout_ms },
    ) catch |err| {
        if (err == error.PG) {
            if (conn.err) |pge| {
                self.log.err(pge.message);
            }
        }
        return err;
    };
    defer rows.deinit();

    const duration: f32 = utils.elapsedMs(start);
    self.recordMetrics(duration, query, "select");

    var list = std.array_list.Managed(Type).init(ctx.allocator);
    var res = rows.mapper(Type, .{ .allocator = ctx.allocator });
    while (try res.next()) |t| {
        if (list.items.len >= max_query_rows) return error.ResultSetExceedsLimit;
        try list.append(t);
    }
    return try list.toOwnedSlice();
}

pub fn exec(self: *Self, comptime query: []const u8, args: anytype) !i64 {
    const start = utils.nowMonotonic();

    const conn = try self.acquireConn();
    defer self.releaseConn(conn);

    const id = conn.execOpts(
        Placeholders(query),
        args,
        .{ .timeout = self.statement_timeout_ms },
    ) catch |err| {
        if (err == error.PG) {
            if (conn.err) |pge| {
                self.log.err(pge.message);
            }
        }
        return err;
    };

    const duration: f32 = utils.elapsedMs(start);
    self.recordMetrics(duration, query, "insert");

    self.lastId = id orelse 0;
    // `execOpts` returns the server's affected-row count for Postgres. Store it
    // for `rowsAffected`.
    self.rows = @intCast(id orelse 0);
    return self.lastId;
}

pub fn execWithContext(self: *Self, _: *context, comptime query: []const u8, args: anytype) !i64 {
    const start = utils.nowMonotonic();

    const conn = try self.acquireConn();
    defer self.releaseConn(conn);

    const id = conn.execOpts(
        Placeholders(query),
        args,
        .{ .timeout = self.statement_timeout_ms },
    ) catch |err| {
        if (err == error.PG) {
            if (conn.err) |pge| {
                self.log.err(pge.message);
            }
        }
        return err;
    };

    const duration: f32 = utils.elapsedMs(start);
    self.recordMetrics(duration, query, "insert");

    self.lastId = id orelse 0;
    // Affected-row counts are non-negative, so the cast to `usize` is safe.
    self.rows = @intCast(id orelse 0);
    return self.lastId;
}

pub fn lastInsertRowID(self: *Self) i64 {
    return self.lastId;
}

pub fn rowsAffected(self: *Self) usize {
    return self.rows;
}

pub fn select(self: *Self, comptime _type: anytype, comptime query: []const u8, args: anytype) !?_type {
    const start = utils.nowMonotonic();

    const conn = try self.acquireConn();
    defer self.releaseConn(conn);

    const row = try conn.queryOpts(
        Placeholders(query),
        args,
        .{ .column_names = true, .timeout = self.statement_timeout_ms },
    );
    defer row.deinit();

    var result: _type = undefined;
    var found = false;
    while (try row.next()) |_row| {
        result = try _row.to(_type, .{});
        found = true;
    }

    const duration: f32 = utils.elapsedMs(start);
    self.recordMetrics(duration, query, "select");

    // Without a row, the result stays `undefined` in a non-null optional. Return
    // `null` in that case.
    if (!found) return null;
    return result;
}

pub fn selectSlice(
    self: *Self,
    ctx: *root.Context,
    comptime _type: anytype,
    list: *std.array_list.Managed(_type),
    comptime query: []const u8,
    args: anytype,
) !i64 {
    const start = utils.nowMonotonic();

    const conn = try self.acquireConn();
    defer self.releaseConn(conn);

    const rows = try conn.queryOpts(
        Placeholders(query),
        args,
        .{ .column_names = true, .timeout = self.statement_timeout_ms },
    );
    defer rows.deinit();

    var res = rows.mapper(_type, .{ .dupe = true, .allocator = ctx.allocator });
    while (try res.next()) |T| {
        if (list.items.len >= max_query_rows) return error.ResultSetExceedsLimit;
        try list.append(T);
    }

    const duration: f32 = utils.elapsedMs(start);
    self.recordMetrics(duration, query, "select");

    return @intCast(list.items.len);
}

/// Acquire a connection for one statement. Inside a transaction (see `begin`),
/// return the pinned connection so all statements share one transaction.
fn acquireConn(self: *Self) !*pgz.Conn {
    if (self.transaction_conn) |c| return c;
    return try self.sql.acquire();
}

/// Release a connection from `acquireConn`, except the pinned transaction
/// connection, which the active transaction owns.
fn releaseConn(self: *Self, conn: *pgz.Conn) void {
    if (self.transaction_conn != null) return;
    self.sql.release(conn);
}

/// Start a transaction. All later `exec` and `query*` calls run on one pinned
/// connection until `commit` or `rollback`.
pub fn begin(self: *Self) !void {
    if (self.transaction_conn != null) return error.AlreadyInTransaction;
    const conn = try self.sql.acquire();
    _ = conn.exec("BEGIN", .{}) catch |err| {
        self.sql.release(conn);
        return err;
    };
    self.transaction_conn = conn;
}

/// Commit the active transaction, then release the pinned connection.
pub fn commit(self: *Self) !void {
    const conn = self.transaction_conn orelse return error.NotInTransaction;
    _ = conn.exec("COMMIT", .{}) catch |err| {
        self.sql.release(conn);
        self.transaction_conn = null;
        return err;
    };
    self.sql.release(conn);
    self.transaction_conn = null;
}

/// Roll back the active transaction on a best-effort basis and release the
/// connection.
pub fn rollback(self: *Self) void {
    if (self.transaction_conn) |conn| {
        // A failed rollback cannot recover here. Release the connection regardless,
        // so ignore the error.
        _ = conn.exec("ROLLBACK", .{}) catch {};
        self.sql.release(conn);
        self.transaction_conn = null;
    }
}

test "Placeholders translates ? to numbered $n and leaves other SQL untouched" {
    // Pass the translated string as the runtime `sql` parameter of pgz, as the
    // query functions do.
    try std.testing.expectEqual(@as(usize, 4), fakeLen(Placeholders("x=?")));
    try std.testing.expectEqualStrings("$1$2$3", comptime Placeholders("???"));
    try std.testing.expectEqualStrings("BEGIN", comptime Placeholders("BEGIN"));
    // Double-digit numbering: the 10th and 11th placeholders use two digits.
    try std.testing.expectEqualStrings(
        "$1$2$3$4$5$6$7$8$9$10$11",
        comptime Placeholders("???????????"),
    );
    try std.testing.expectEqualStrings("SELECT * FROM t WHERE x = $1", comptime Placeholders("SELECT * FROM t WHERE x = $1"));
    try std.testing.expectEqual(@TypeOf(Placeholders("x=?")), *const [4]u8);
}

/// Stand-in for the runtime `sql` parameter of pgz.
fn fakeLen(sql: []const u8) usize {
    return sql.len;
}

const std = @import("std");
const zero = @import("zero");
const migrations = @import("migrations/all.zig");

const App = zero.App;
const Context = zero.Context;

pub const std_options: std.Options = .{
    .logFn = zero.logger.custom,
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    const allocator = gpa.allocator();

    const app = try App.new(allocator, init.io, init.environ_map);

    // Per-backend schema: only the active backend's migration (Cassandra CQL or
    // Couchbase N1QL) applies. The other migration is scoped out and skipped.
    try migrations.all(app);
    try app.runMigrations();

    try app.get("/", index);
    try app.get("/users", listUsers);
    try app.get("/users/:key", getUser);
    try app.put("/users/:key", putUser);
    try app.post("/users/:key", putUser);
    try app.delete("/users/:key", deleteUser);
    try app.post("/query", runQuery);

    try app.run();

    // Exit on leak detection after load tests.
    if (gpa.detectLeaks() > 0) {
        std.process.exit(1);
    }
}

pub fn index(ctx: *Context) !void {
    ctx.response.setStatus(.ok);
    ctx.response.body =
        \\ NoSQL pack (Cassandra, Couchbase, ArangoDB) CRUD demo.
        \\ One backend binds to ctx.NoSQL, chosen by which config block is set.
        \\ Each Cassandra/Couchbase schema migration ships under src/migrations/.
        \\
        \\ Routes (collection = "users"):
        \\   GET    /users            list users
        \\   GET    /users/:key       get a user by key
        \\   PUT    /users/:key       upsert a user (request body = value)
        \\   POST   /users/:key       upsert a user (request body = value)
        \\   DELETE /users/:key       delete a user by key
        \\   POST   /query            run raw CQL / N1QL / AQL (request body)
        \\
        \\ Set CASSANDRA_*, COUCHBASE_*, or ARANGO_* in configs/.env.
        \\ With no backend set the routes return 501.
        \\
        \\ Queries are built by the handler and passed to ctx.NoSQL verbatim —
        \\ the datasource layer does not construct or hardcode any statement.
    ;
}

/// Escapes a value for a single-quoted CQL string literal by doubling each
/// single quote. That is Cassandra's only string-quoting rule.
fn cqlLiteral(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    for (s) |c| {
        if (c == '\'') {
            try out.append('\'');
        }
        try out.append(c);
    }
    return try out.toOwnedSlice();
}

fn backendIs(ctx: *Context, backend: zero.nosqlInterface.Backend) bool {
    const active = ctx.container.nosql_backend orelse return false;
    return active == backend;
}

/// Returns a double-quoted string literal for N1QL and AQL. The JSON encoder
/// escapes quotes and backslashes so the statement stays syntactically valid.
fn quoted(alloc: std.mem.Allocator, value: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, value, .{});
}

pub fn listUsers(ctx: *Context) !void {
    if (ctx.NoSQL) |n| {
        var owned: ?[]const u8 = null;
        defer if (owned) |stmt| ctx.allocator.free(stmt);

        const stmt: []const u8 = if (backendIs(ctx, .arangodb))
            "FOR u IN users RETURN u"
        else if (backendIs(ctx, .couchbase)) blk: {
            const bucket = ctx.container.config.get("COUCHBASE_BUCKET");
            owned = try std.fmt.allocPrint(ctx.allocator, "SELECT data FROM `{s}` LIMIT 50", .{bucket});
            break :blk owned.?;
        } else "SELECT data FROM users LIMIT 50";

        const raw = n.query(ctx, stmt) catch |e| {
            if (nosqlUpstreamError(ctx, e)) return;
            return e;
        };
        defer ctx.allocator.free(raw);
        ctx.response.content_type = .JSON;
        try ctx.response.writer().writeAll(raw);
    } else {
        notConfigured(ctx);
    }
}

pub fn getUser(ctx: *Context) !void {
    if (ctx.NoSQL) |n| {
        const key = ctx.request.?.params.get("key") orelse {
            badRequest(ctx, "missing :key");
            return;
        };
        var owned: ?[]const u8 = null;
        defer if (owned) |stmt| ctx.allocator.free(stmt);

        const stmt: []const u8 = if (backendIs(ctx, .arangodb)) blk: {
            const key_q = try quoted(ctx.allocator, key);
            defer ctx.allocator.free(key_q);
            owned = try std.fmt.allocPrint(
                ctx.allocator,
                "FOR u IN users FILTER u.id == {s} LIMIT 1 RETURN u",
                .{key_q},
            );
            break :blk owned.?;
        } else if (backendIs(ctx, .couchbase)) blk: {
            const bucket = ctx.container.config.get("COUCHBASE_BUCKET");
            const key_q = try quoted(ctx.allocator, key);
            defer ctx.allocator.free(key_q);
            owned = try std.fmt.allocPrint(
                ctx.allocator,
                "SELECT data FROM `{s}` USE KEYS {s}",
                .{ bucket, key_q },
            );
            break :blk owned.?;
        } else blk: {
            const cql = try std.fmt.allocPrint(ctx.allocator, "SELECT data FROM users WHERE id = '{s}'", .{key});
            owned = cql;
            break :blk cql;
        };

        const doc = n.get(ctx, stmt) catch |e| {
            if (nosqlUpstreamError(ctx, e)) return;
            return e;
        };
        if (doc) |d| {
            defer ctx.allocator.free(d);
            try ctx.response.json(.{ .key = key, .doc = d }, .{});
        } else {
            ctx.response.setStatus(.not_found);
            try ctx.response.json(.{ .message = "not found", .key = key }, .{});
        }
    } else {
        notConfigured(ctx);
    }
}

pub fn putUser(ctx: *Context) !void {
    if (ctx.NoSQL) |n| {
        const key = ctx.request.?.params.get("key") orelse {
            badRequest(ctx, "missing :key");
            return;
        };
        const value = ctx.request.?.body() orelse "";
        var owned: ?[]const u8 = null;
        defer if (owned) |stmt| ctx.allocator.free(stmt);

        const stmt: []const u8 = if (backendIs(ctx, .arangodb)) blk: {
            const key_q = try quoted(ctx.allocator, key);
            defer ctx.allocator.free(key_q);
            const value_q = try quoted(ctx.allocator, value);
            defer ctx.allocator.free(value_q);
            owned = try std.fmt.allocPrint(
                ctx.allocator,
                "UPSERT {{ _key: {s} }} INSERT {{ _key: {s}, id: {s}, data: {s} }} " ++
                    "UPDATE {{ id: {s}, data: {s} }} IN users RETURN NEW",
                .{ key_q, key_q, key_q, value_q, key_q, value_q },
            );
            break :blk owned.?;
        } else if (backendIs(ctx, .couchbase)) blk: {
            const bucket = ctx.container.config.get("COUCHBASE_BUCKET");
            const key_q = try quoted(ctx.allocator, key);
            defer ctx.allocator.free(key_q);
            const value_q = try quoted(ctx.allocator, value);
            defer ctx.allocator.free(value_q);
            owned = try std.fmt.allocPrint(
                ctx.allocator,
                "UPSERT INTO `{s}` (KEY, VALUE) VALUES ({s}, {{\"id\": {s}, \"data\": {s}}})",
                .{ bucket, key_q, key_q, value_q },
            );
            break :blk owned.?;
        } else blk: {
            const esc = try cqlLiteral(ctx.allocator, value);
            defer ctx.allocator.free(esc);
            const cql = try std.fmt.allocPrint(
                ctx.allocator,
                "INSERT INTO users (id, data) VALUES ('{s}', '{s}')",
                .{ key, esc },
            );
            owned = cql;
            break :blk cql;
        };

        n.put(ctx, stmt) catch |e| {
            if (nosqlUpstreamError(ctx, e)) return;
            return e;
        };
        try ctx.response.json(.{ .status = "stored", .key = key }, .{});
    } else {
        notConfigured(ctx);
    }
}

pub fn deleteUser(ctx: *Context) !void {
    if (ctx.NoSQL) |n| {
        const key = ctx.request.?.params.get("key") orelse {
            badRequest(ctx, "missing :key");
            return;
        };
        var owned: ?[]const u8 = null;
        defer if (owned) |stmt| ctx.allocator.free(stmt);

        const stmt: []const u8 = if (backendIs(ctx, .arangodb)) blk: {
            const key_q = try quoted(ctx.allocator, key);
            defer ctx.allocator.free(key_q);
            owned = try std.fmt.allocPrint(
                ctx.allocator,
                "REMOVE {{ _key: {s} }} IN users RETURN OLD",
                .{key_q},
            );
            break :blk owned.?;
        } else if (backendIs(ctx, .couchbase)) blk: {
            const bucket = ctx.container.config.get("COUCHBASE_BUCKET");
            const key_q = try quoted(ctx.allocator, key);
            defer ctx.allocator.free(key_q);
            owned = try std.fmt.allocPrint(
                ctx.allocator,
                "DELETE FROM `{s}` USE KEYS {s}",
                .{ bucket, key_q },
            );
            break :blk owned.?;
        } else blk: {
            const cql = try std.fmt.allocPrint(ctx.allocator, "DELETE FROM users WHERE id = '{s}'", .{key});
            owned = cql;
            break :blk cql;
        };

        n.delete(ctx, stmt) catch |e| {
            if (nosqlUpstreamError(ctx, e)) return;
            return e;
        };
        try ctx.response.json(.{ .status = "deleted", .key = key }, .{});
    } else {
        notConfigured(ctx);
    }
}

pub fn runQuery(ctx: *Context) !void {
    if (ctx.NoSQL) |n| {
        const stmt = ctx.request.?.body() orelse "";
        const raw = n.query(ctx, stmt) catch |e| {
            if (nosqlUpstreamError(ctx, e)) return;
            return e;
        };
        defer ctx.allocator.free(raw);
        ctx.response.content_type = .JSON;
        try ctx.response.writer().writeAll(raw);
    } else {
        notConfigured(ctx);
    }
}

fn badRequest(ctx: *Context, msg: []const u8) void {
    ctx.response.setStatus(.bad_request);
    ctx.response.json(.{ .message = msg }, .{}) catch {};
}

fn notConfigured(ctx: *Context) void {
    ctx.response.setStatus(.not_implemented);
    ctx.response.json(.{ .message = "NoSQL connection is not configured" }, .{}) catch {};
}

/// Maps a Couchbase or ArangoDB upstream failure to an explicit error response.
/// The datasource does not log; status and message live on
/// `ctx.NoSQL.lastError()` and are surfaced here. Return true when handled.
fn nosqlUpstreamError(ctx: *Context, err: anyerror) bool {
    const is_couchbase = err == error.CouchbaseQueryFailed;
    const is_arango = err == error.ArangoDBPutFailed or
        err == error.ArangoDBGetFailed or
        err == error.ArangoDBDeleteFailed or
        err == error.ArangoDBQueryFailed;
    if (!is_couchbase and !is_arango) return false;
    const detail = ctx.NoSQL.?.lastError() orelse return false;
    ctx.response.setStatus(switch (detail.status) {
        401, 403 => .unauthorized,
        404 => .not_found,
        else => .bad_gateway,
    });
    ctx.response.json(.{ .err = "nosql_upstream_failed", .status = detail.status, .message = detail.message }, .{}) catch {};
    return true;
}

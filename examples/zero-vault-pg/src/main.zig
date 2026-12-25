const std = @import("std");
const zero = @import("zero");
const migrations = @import("migrations/all.zig");

const App = zero.App;
const Context = zero.Context;

pub const std_options: std.Options = .{
    .logFn = zero.logger.custom,
};

const User = struct {
    id: i32,
    name: []const u8,
    email: []const u8,
};

const NewUser = struct {
    name: []const u8,
    email: []const u8,
};

const NextId = struct { id: i32 };

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    const allocator = gpa.allocator();

    const app = try App.new(allocator, init.io, init.environ_map);

    // Run the per-dialect migrations. The framework applies only the migration
    // whose `.dialect` matches the active `DB_DIALECT` and skips the rest.
    try migrations.all(app);
    try app.runMigrations();

    try app.get("/", index);
    try app.get("/users", listUsers);
    try app.post("/users", createUser);
    try app.get("/users/:id", getUser);
    try app.put("/users/:id", updateUser);
    try app.delete("/users/:id", deleteUser);

    try app.run();

    if (gpa.detectLeaks() > 0) {
        std.process.exit(1);
    }
}

pub fn index(ctx: *Context) !void {
    ctx.response.setStatus(.ok);
    ctx.response.body =
        \\ zero-vault-pg: Postgres CRUD pack whose connection config is injected
        \\ from HashiCorp Vault at startup (no DB_* keys live in configs/.env).
        \\ zero reads VAULT_ADDR / VAULT_TOKEN (or AppRole) / VAULT_SECRETS_PATH and
        \\ merges the KV secret into config, so ctx.SQL binds Postgres from vault
        \\ secrets. DB_SSL_MODE=disable (the default) gives a plaintext, no-TLS link.
        \\
        \\ Routes (table = "users"):
        \\   GET    /users            list users
        \\   POST   /users            create a user (JSON {name,email})
        \\   GET    /users/:id        get a user by id
        \\   PUT    /users/:id        update a user (JSON {name,email})
        \\   DELETE /users/:id        delete a user by id
        \\
        \\ With no DB_DIALECT set the routes return 501 (not configured).
    ;
}

fn notConfigured(ctx: *Context) void {
    ctx.response.setStatus(.not_implemented);
    ctx.response.json(.{ .message = "no SQL datasource configured (set DB_DIALECT)" }, .{}) catch {};
}

fn parseId(ctx: *Context) ?i32 {
    const raw = ctx.request.?.params.get("id") orelse return null;
    return std.fmt.parseInt(i32, raw, 10) catch null;
}

fn badRequest(ctx: *Context, msg: []const u8) void {
    ctx.response.setStatus(.bad_request);
    ctx.response.json(.{ .message = msg }, .{}) catch {};
}

pub fn listUsers(ctx: *Context) !void {
    // The shared `users` table allows NULL email. `COALESCE` keeps the mapped field
    // non-null without optional-column support in `pg.zig`.
    const users = try ctx.SQL.queryRows(
        ctx,
        User,
        "SELECT id, name, COALESCE(email, '') AS email FROM users ORDER BY id",
        .{},
    );
    defer {
        for (users) |u| {
            ctx.allocator.free(u.name);
            ctx.allocator.free(u.email);
        }
        ctx.allocator.free(users);
    }
    try ctx.response.json(.{ .data = users }, .{});
}

pub fn createUser(ctx: *Context) !void {
    const body = (ctx.bind(NewUser) catch {
        badRequest(ctx, "invalid JSON body; expected {\"name\":...,\"email\":...}");
        return;
    }) orelse {
        badRequest(ctx, "empty request body");
        return;
    };

    // Derive the next ID in the app. This works on SQLite, DuckDB, and Postgres,
    // where SERIAL and AUTOINCREMENT are ignored, and on ClickHouse, which has no
    // AUTO_INCREMENT.
    const next = blk: {
        const row = (try ctx.SQL.queryRow(
            ctx,
            NextId,
            "SELECT COALESCE(MAX(id),0)+1 AS id FROM users",
            .{},
        )) orelse NextId{ .id = 1 };
        break :blk row.id;
    };

    _ = try ctx.SQL.exec(
        ctx,
        "INSERT INTO users (id, name, email) VALUES ($1, $2, $3)",
        .{ next, body.name, body.email },
    );
    try ctx.response.json(.{ .id = next, .status = "created" }, .{});
}

pub fn getUser(ctx: *Context) !void {
    const id = parseId(ctx) orelse {
        badRequest(ctx, "invalid :id");
        return;
    };
    const user = try ctx.SQL.queryRow(
        ctx,
        User,
        "SELECT id, name, COALESCE(email, '') AS email FROM users WHERE id = $1",
        .{id},
    );
    if (user) |u| {
        defer {
            ctx.allocator.free(u.name);
            ctx.allocator.free(u.email);
        }
        try ctx.response.json(u, .{});
    } else {
        ctx.response.setStatus(.not_found);
        try ctx.response.json(.{ .message = "not found", .id = id }, .{});
    }
}

pub fn updateUser(ctx: *Context) !void {
    const id = parseId(ctx) orelse {
        badRequest(ctx, "invalid :id");
        return;
    };
    const body = (ctx.bind(NewUser) catch {
        badRequest(ctx, "invalid JSON body; expected {\"name\":...,\"email\":...}");
        return;
    }) orelse {
        badRequest(ctx, "empty request body");
        return;
    };

    _ = try ctx.SQL.exec(
        ctx,
        "UPDATE users SET name = $1, email = $2 WHERE id = $3",
        .{ body.name, body.email, id },
    );
    try ctx.response.json(.{ .id = id, .status = "updated" }, .{});
}

pub fn deleteUser(ctx: *Context) !void {
    const id = parseId(ctx) orelse {
        badRequest(ctx, "invalid :id");
        return;
    };
    _ = try ctx.SQL.exec(ctx, "DELETE FROM users WHERE id = $1", .{id});
    try ctx.response.json(.{ .id = id, .status = "deleted" }, .{});
}

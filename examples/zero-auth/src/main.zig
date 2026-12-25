const std = @import("std");
const zero = @import("zero");

const App = zero.App;
const Context = zero.Context;
const ClientError = zero.Error.ClientError;
const Client = zero.client;
const jwtClaims = zero.jwtClaims;
const utils = zero.utils;

pub const publicKey = struct {
    kid: []const u8,
    kty: []const u8,
    use: []const u8,
    n: []const u8,
    e: []const u8,
    alg: []const u8,
};

pub const publicKeys = struct {
    keys: []publicKey,
};

pub const std_options: std.Options = .{
    .logFn = zero.logger.custom,
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    const allocator = gpa.allocator();
    _ = gpa.detectLeaks();

    const app: *App = try App.new(allocator, init.io, init.environ_map);

    try app.get("/basic", basicResponse);

    try app.get("/apikey", apiKeyResponse);

    try app.get("/oauth", oauthResponse);

    try app.get("/json", jsonResponse);

    // RBAC-protected endpoints in endpoint-rule format.
    //   GET  /api/resource requires the USER role.
    //   POST /api/resource requires the ADMIN role.
    // Roles come from the `role` claim of an authenticated (OAuth/JWT) request.
    try app.get("/api/resource", getResource);
    try app.post("/api/resource", postResource);

    // Load RBAC rules from the RBAC_CONFIG env var (endpoint-rule JSON only).
    // This is a no-op when RBAC_CONFIG is empty, so the other routes stay public.
    try app.rbacFromEnv();

    try app.run();
}

fn getResource(ctx: *Context) !void {
    try ctx.json(.{ .msg = "resource read (USER)" });
}

fn postResource(ctx: *Context) !void {
    try ctx.json(.{ .msg = "resource written (ADMIN)" });
}

fn jsonResponse(ctx: *Context) !void {
    try ctx.json(.{ .msg = "all good!" });
}

pub fn basicResponse(ctx: *Context) !void {
    const username = (try ctx.getUsername()) orelse "";
    try ctx.json(username);
}

pub fn apiKeyResponse(ctx: *Context) !void {
    const claims = try ctx.getAuthKey();
    try ctx.json(.{ .key = claims, .msg = "all good!" });
}

pub fn oauthResponse(ctx: *Context) !void {
    const claims = try ctx.getAuthClaims();
    try ctx.json(claims);
}

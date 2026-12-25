const std = @import("std");
const root = @import("../zero.zig");

const authz = @This();
const httpz = root.httpz;
const HandlerError = root.httpz.HandlerError;
const zul = root.zul;
const constants = root.constants;
const utils = root.utils;

const AuthError = root.AuthProvider.AuthError;
const AuthMode = root.AuthProvider.AuthMode;
const Context = root.Context;

allocator: std.mem.Allocator,
container: ?*root.container = undefined,
provider: ?*root.AuthProvider = undefined,

pub const Config = struct {
    allocator: std.mem.Allocator,
    container: *root.container,
    provider: ?*root.AuthProvider,
};

pub fn init(c: Config) !authz {
    return .{
        .allocator = c.allocator,
        .container = c.container,
        .provider = c.provider,
    };
}

pub fn execute(self: *const authz, req: *httpz.Request, res: *httpz.Response, executor: anytype) !void {
    if (self.provider == null) {
        return executor.next();
    }

    if (self.isWellKnownPath(req)) {
        return executor.next();
    }

    if (self.provider) |provider| {
        switch (provider.mode) {
            .Basic => {
                const buffer = try utils.combine(req.arena, "auth basic provider called", .{});
                self.container.?.log.Info(req.arena, buffer);

                const header = req.header(constants.AUTH_HEADER);
                if (header == null) {
                    self.deny(res, req.arena, "authorization header is not found.");
                    return;
                }

                // Build a transient Context only when a KV store exists, so
                // Basic credentials can also come from KV (for example Redis)
                // without paying for it when KV auth is unused.
                var kv_ctx: ?Context = if (self.container.?.defaultKV != null)
                    Context.init(req.arena, self.container.?, req, res) catch null
                else
                    null;
                defer if (kv_ctx) |*c| req.arena.destroy(c);
                const kv_ctx_ptr: ?*root.Context = if (kv_ctx) |*c| c else null;

                // Any validation failure is an authentication failure: deny and
                // stop. A missing `InvalidAuthKeyHeader` special case here let
                // other errors (such as `InvalidCredentials` from a bad base64
                // header) reach the next middleware and bypass auth.
                provider.validateBasicAuth(req.arena, header.?, kv_ctx_ptr) catch {
                    self.deny(res, req.arena, "authentication failed");
                    return;
                };
            },
            .APIKey => {
                const buffer = try utils.combine(req.arena, "auth api key called", .{});
                self.container.?.log.info(buffer);

                const header = req.header(constants.APIKEY_HEADER);
                if (header == null) {
                    self.deny(res, req.arena, "api key header is not found.");
                    return;
                }

                // Transient Context for KV-augmented API-key lookups, only when
                // a KV store exists. Mirrors the Basic arm above.
                var kv_ctx: ?Context = if (self.container.?.defaultKV != null)
                    Context.init(req.arena, self.container.?, req, res) catch null
                else
                    null;
                defer if (kv_ctx) |*c| req.arena.destroy(c);
                const kv_ctx_ptr: ?*root.Context = if (kv_ctx) |*c| c else null;

                // As in Basic, any validation error denies. A missing
                // `InvalidAuthAPIHeader` special case let other errors fall
                // through and bypass auth.
                provider.validateAPIKeyAuth(req.arena, header.?, kv_ctx_ptr) catch {
                    self.deny(res, req.arena, "authentication failed");
                    return;
                };
            },
            .OAuth => {
                const buffer = try utils.combine(req.arena, "auth oauth called", .{});
                self.container.?.log.Info(req.arena, buffer);

                const header = req.header(constants.AUTH_HEADER);
                if (header == null) {
                    self.deny(res, req.arena, "authorization header is not found.");
                    return;
                }

                // Any validation failure denies: a bad header, an unverifiable
                // signature, or bad claims. Previously only two specific errors
                // were caught, and all others reached the next middleware.
                provider.validateOAuthToken(req.arena, header.?) catch {
                    self.deny(res, req.arena, "invalid or unverified token");
                    return;
                };
            },
            else => {
                const buffer = try utils.combine(req.arena, "unknown auth provider called", .{});
                self.container.?.log.Info(req.arena, buffer);
            },
        }
    }

    return executor.next();
}

/// Logs a denial and sets 401. This centralizes the repeated invalid-header and
/// invalid-claims branches, so each auth mode stays a thin switch arm.
fn deny(self: *const authz, res: *httpz.Response, arena: std.mem.Allocator, comptime msg: []const u8) void {
    const buffer = utils.combine(arena, msg, .{}) catch "auth denied";
    self.container.?.log.Info(arena, buffer);

    res.setStatus(.unauthorized);
}

fn isWellKnownPath(_: *const authz, req: *httpz.Request) bool {
    if (std.mem.eql(u8, req.url.path, constants.HEALTH_PATH)) {
        return true;
    }

    if (std.mem.eql(u8, req.url.path, constants.LIVE_PATH)) {
        return true;
    }

    if (std.mem.startsWith(u8, req.url.path, constants.WELL_KNOWN)) {
        return true;
    }

    if (std.mem.eql(u8, req.url.path, constants.METRICS_PATH)) {
        return true;
    }

    return false;
}

/// Minimal container with a real logger. The authz middleware's logging paths
/// dereference `self.container.?.log`, so this supports isolated tests.
fn testContainer(allocator: std.mem.Allocator) !root.container {
    const log = try root.logger.create(allocator);
    return root.container{
        .allocator = allocator,
        .log = log,
    };
}

/// Records whether it invoked the next middleware in the chain.
const MockExecutor = struct {
    next_called: *bool,
    pub fn next(self: MockExecutor) !void {
        self.next_called.* = true;
    }
};

test "well-known path constants are correct" {
    try std.testing.expectEqualStrings("/.well-known/health", constants.HEALTH_PATH);
    try std.testing.expectEqualStrings("/.well-known/live", constants.LIVE_PATH);
    try std.testing.expectEqualStrings("/metrics", constants.METRICS_PATH);
    try std.testing.expectEqualStrings("/.well-known/", constants.WELL_KNOWN);
}

test "authz Config struct can be initialized" {
    const allocator = std.testing.allocator;
    const cfg = Config{
        .allocator = allocator,
        .container = undefined,
        .provider = null,
    };
    try std.testing.expect(cfg.provider == null);
}

test "authz blocks request when api key header is missing" {
    const alloc = std.testing.allocator;
    var c = try testContainer(alloc);
    defer c.log.deinit();

    var provider_keys = std.StringHashMap([]const u8).init(alloc);
    defer provider_keys.deinit();
    var provider = root.AuthProvider{ .mode = .APIKey, .container = &c, .keys = provider_keys };

    var az = try authz.init(.{ .allocator = alloc, .container = &c, .provider = &provider });

    var ht = root.httpz.testing.init(root.httpz.Config{});
    defer ht.deinit();
    ht.url("/api/secret");

    var next_called = false;
    try az.execute(ht.req, ht.res, MockExecutor{ .next_called = &next_called });

    try std.testing.expect(next_called == false);
    try std.testing.expect(ht.res.status == @backingInt(std.http.Status.unauthorized));
}

test "authz blocks request when api key is invalid" {
    const alloc = std.testing.allocator;
    var c = try testContainer(alloc);
    defer c.log.deinit();

    var keys = std.StringHashMap([]const u8).init(alloc);
    defer keys.deinit();
    try keys.put("known-key", "valid");

    var provider = root.AuthProvider{ .mode = .APIKey, .container = &c, .keys = keys };
    var az = try authz.init(.{ .allocator = alloc, .container = &c, .provider = &provider });

    var ht = root.httpz.testing.init(root.httpz.Config{});
    defer ht.deinit();
    ht.url("/api/secret");
    ht.header(constants.APIKEY_HEADER, "ApiKey wrong-key");

    var next_called = false;
    try az.execute(ht.req, ht.res, MockExecutor{ .next_called = &next_called });

    try std.testing.expect(next_called == false);
    try std.testing.expect(ht.res.status == @backingInt(std.http.Status.unauthorized));
}

test "authz proceeds to next when api key is valid" {
    const alloc = std.testing.allocator;
    var c = try testContainer(alloc);
    defer c.log.deinit();

    var keys = std.StringHashMap([]const u8).init(alloc);
    defer keys.deinit();
    try keys.put("known-key", "valid");

    var provider = root.AuthProvider{ .mode = .APIKey, .container = &c, .keys = keys };
    var az = try authz.init(.{ .allocator = alloc, .container = &c, .provider = &provider });

    var ht = root.httpz.testing.init(root.httpz.Config{});
    defer ht.deinit();
    ht.url("/api/secret");
    ht.header(constants.APIKEY_HEADER, "ApiKey known-key");

    var next_called = false;
    try az.execute(ht.req, ht.res, MockExecutor{ .next_called = &next_called });

    try std.testing.expect(next_called == true);
    try std.testing.expect(ht.res.status == @backingInt(std.http.Status.ok));
}

test "authz bypasses well-known paths without auth" {
    const alloc = std.testing.allocator;
    var c = try testContainer(alloc);
    defer c.log.deinit();

    var provider_keys = std.StringHashMap([]const u8).init(alloc);
    defer provider_keys.deinit();
    var provider = root.AuthProvider{ .mode = .APIKey, .container = &c, .keys = provider_keys };
    var az = try authz.init(.{ .allocator = alloc, .container = &c, .provider = &provider });

    var ht = root.httpz.testing.init(root.httpz.Config{});
    defer ht.deinit();
    ht.url(constants.HEALTH_PATH);

    var next_called = false;
    try az.execute(ht.req, ht.res, MockExecutor{ .next_called = &next_called });

    try std.testing.expect(next_called == true);
}

test "authz blocks request when basic credentials are wrong" {
    const alloc = std.testing.allocator;
    var c = try testContainer(alloc);
    defer c.log.deinit();

    var keys = std.StringHashMap([]const u8).init(alloc);
    defer keys.deinit();
    try keys.put("user", "right-pass");

    var provider = root.AuthProvider{ .mode = .Basic, .container = &c, .keys = keys };
    var az = try authz.init(.{ .allocator = alloc, .container = &c, .provider = &provider });

    var ht = root.httpz.testing.init(root.httpz.Config{});
    defer ht.deinit();
    ht.url("/api/secret");

    // "user:wrong-pass" base64-encoded.
    var b64_buf: [64]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&b64_buf, "user:wrong-pass");
    const auth_hdr = try std.fmt.allocPrint(alloc, "Basic {s}", .{encoded});
    defer alloc.free(auth_hdr);
    ht.header(constants.AUTH_HEADER, auth_hdr);

    var next_called = false;
    try az.execute(ht.req, ht.res, MockExecutor{ .next_called = &next_called });

    // The wrong password returns `InvalidCredentials`, which must deny. It must
    // not reach the next middleware (the pre-fix auth bypass).
    try std.testing.expect(next_called == false);
    try std.testing.expect(ht.res.status == @backingInt(std.http.Status.unauthorized));
}

test "authz proceeds when no provider is configured" {
    const alloc = std.testing.allocator;
    var c = try testContainer(alloc);
    defer c.log.deinit();

    var az = try authz.init(.{ .allocator = alloc, .container = &c, .provider = null });

    var ht = root.httpz.testing.init(root.httpz.Config{});
    defer ht.deinit();
    ht.url("/api/secret");

    var next_called = false;
    try az.execute(ht.req, ht.res, MockExecutor{ .next_called = &next_called });

    try std.testing.expect(next_called == true);
}

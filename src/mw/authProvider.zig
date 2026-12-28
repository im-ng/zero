const std = @import("std");
const root = @import("../zero.zig");
const request = root.httpz.request;

const AuthProvider = @This();
const Self = @This();
const utils = root.utils;
const Context = root.Context;
const ClientError = root.Error.ClientError;
const jwt = root.jwt;

pub const BasicAuthMode = "Basic";
pub const ApiKeyAuthMode = "ApiKey";
pub const OAuthAuthMode = "OAuth";

/// JWKS refresh limits: base interval between successful refreshes, and the
/// maximum backoff after consecutive failures. These limits prevent a dead IdP
/// from being flooded by the refresh cron or by failed token validations.
const jwks_min_interval_ms: i128 = 30_000;
const jwks_max_backoff_ms: i128 = 300_000;

/// Capped exponential backoff before retrying a failed JWKS fetch.
fn jwksRetryDelayMs(failures: u32) i128 {
    const shift = @min(failures, 5);
    return @min(jwks_max_backoff_ms, jwks_min_interval_ms * (@as(i128, 1) << @intCast(shift)));
}

pub const AuthMode = enum {
    Basic,
    APIKey,
    OAuth,
    None,

    pub fn str(self: AuthMode) [:0]const u8 {
        return switch (self) {
            .Basic => "Basic",
            .APIKey => "APIKey",
            .OAuth => "OAuth",
            .None => "None",
        };
    }
};

pub const publiKey = struct {
    kid: []const u8,
    kty: []const u8,
    use: []const u8,
    n: []const u8,
    e: []const u8,
    alg: []const u8,
};

pub const publicKeys = struct {
    keys: []publiKey,
};

pub const jwtClaims = struct {
    // Claims are optional because IdP tokens (Keycloak, Google, ...) often omit
    // some of them. Keycloak access tokens omit `nbf`, and `jti`/`aud` vary by
    // issuer. `getClaimsT` treats a missing non-optional field as a parse error,
    // which caused `TokenInvalidClaims` for valid tokens. Missing fields default
    // to null; the caller sees only the claims that were present.
    iss: ?[]const u8 = null,
    iat: ?u64 = null,
    exp: ?u64 = null,
    aud: ?[]const u8 = null,
    sub: ?[]const u8 = null,
    jti: ?[]const u8 = null,
    nbf: ?u64 = null,
    /// Optional RBAC role claim. An absent claim leaves this empty.
    role: []const u8 = "",
};

pub const AuthError = error{
    MissingAuthHeader,
    InvalidAuthKeyHeader,
    InvalidAuthAPIHeader,
    InvalidCredentials,
    NoSpaceLeft,
    OutOfMemory,
    InvalidCharacter,
    InvalidPadding,
    InvalidAuthToken,
    TokenInvalidClaims,
};

const codecs = std.base64.standard;
const Decoder = codecs.Decoder;
const ClientResponse = root.zul.http.client;

mode: AuthMode,
container: *root.container,
keys: std.StringHashMap([]const u8) = undefined,
pubKeys: std.StringHashMap(publiKey) = undefined,
refreshThread: std.Thread = undefined,
mutex: std.Io.Mutex = .init,
refreshInterval: i16 = 60, // seconds
pathUrl: []const u8 = undefined,

/// When set, OAuth tokens must carry this `aud` (audience) claim. Optional, so
/// deployments without it are unaffected. Wired from `OAUTH_AUDIENCE`.
expected_audience: ?[]const u8 = null,
/// When set, OAuth tokens must carry this `iss` (issuer) claim. Optional.
/// Wired from `OAUTH_ISSUER`.
expected_issuer: ?[]const u8 = null,

/// JWKS refresh bookkeeping for surge protection. `last_refresh_ms` is the
/// monotonic timestamp in ms of the last attempt. `refresh_failures` counts
/// consecutive failures. `last_refresh_ok` records the last outcome for the
/// health check.
last_refresh_ms: i128 = 0,
refresh_failures: u32 = 0,
last_refresh_ok: std.atomic.Value(bool) = .init(true),

pub fn create(c: *root.container, m: AuthMode) anyerror!*AuthProvider {
    const auth = try c.allocator.create(AuthProvider);
    errdefer c.allocator.destroy(auth);
    auth.* = .{ .container = c, .mode = m };
    return auth;
}

/// Constant-time byte-slice equality. The lengths must match. This avoids
/// leaking the secret through timing side-channels.
fn constTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) {
        return false;
    }

    var diff: u8 = 0;
    for (a, b) |x, y| {
        diff |= x ^ y;
    }

    return diff == 0;
}

/// Extract the credential token from an auth header.
fn authToken(header: []const u8) ?[]const u8 {
    var token: ?[]const u8 = null;
    var parts = std.mem.splitAny(u8, header, " \t");
    while (parts.next()) |value| {
        if (value.len > 0) {
            token = value;
        }
    }
    return token;
}

/// Look up a credential in the configured KV store under `prefix ++ key`.
/// Return an allocator-owned copy of the stored value (the caller must free),
/// or null when no KV store is configured or the lookup fails. This augments
/// the static in-memory `keys` map with credentials in Redis, etcd, etc.
fn kvLookup(self: *Self, ctx: *root.Context, prefix: []const u8, key: []const u8) ?[]const u8 {
    const kv = self.container.defaultKV orelse return null;
    const full = std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ prefix, key }) catch return null;
    defer ctx.allocator.free(full);
    return kv.get(ctx, full) catch null;
}

pub fn validateBasicAuth(self: *Self, allocator: std.mem.Allocator, authHeader: []const u8, ctx: ?*root.Context) AuthError!void {
    const token = authToken(authHeader) orelse return AuthError.InvalidAuthToken;

    const size = try Decoder.calcSizeForSlice(token);

    var decoded: []u8 = undefined;
    decoded = try allocator.alloc(u8, size);
    defer allocator.free(decoded);
    try Decoder.decode(decoded, token);

    // Split on only the first colon. Everything after it is the password, so a
    // password can contain colons. A credential without a colon is malformed;
    // reject it instead of reading undefined data.
    const colon = std.mem.indexOfScalar(u8, decoded, ':') orelse
        return AuthError.InvalidCredentials;
    const headerKey = decoded[0..colon];
    const headerPassword = decoded[colon + 1 ..];

    // The static in-memory keys map is the first authority.
    if (self.keys.contains(headerKey)) {
        if (self.keys.get(headerKey)) |value| {
            // Use constant-time comparison to avoid leaking the password through timing.
            if (constTimeEql(value, headerPassword)) {
                return;
            }
        }
        return AuthError.InvalidCredentials;
    }

    // KV augmentation: a username absent from the static map is valid if it
    // exists in the configured KV store (e.g. Redis) with a matching password.
    // Operators can then rotate credentials without a restart.
    if (ctx) |c| {
        if (self.kvLookup(c, "auth:basic:", headerKey)) |stored| {
            defer allocator.free(stored);
            if (constTimeEql(stored, headerPassword)) {
                return;
            }
            return AuthError.InvalidCredentials;
        }
    }

    return AuthError.InvalidAuthKeyHeader;
}

pub fn validateAPIKeyAuth(self: *Self, allocator: std.mem.Allocator, authHeader: []const u8, ctx: ?*root.Context) AuthError!void {
    const token = authToken(authHeader) orelse return AuthError.InvalidAuthToken;

    // The static in-memory keys map is the first authority.
    if (self.keys.contains(token)) {
        return;
    }

    // KV augmentation: a key absent from the static map is valid only when the
    // stored credential equals the presented token. Compare in constant time,
    // as in the Basic-auth path, so a present but mismatched value cannot
    // authenticate. The credential itself authorizes, not an existence check.
    if (ctx) |c| {
        if (self.kvLookup(c, "auth:apikey:", token)) |stored| {
            defer allocator.free(stored);
            if (constTimeEql(stored, token)) {
                return;
            }
            // A present but mismatched value is an invalid key, same as an
            // unknown one. Do not distinguish them for the caller.
            return AuthError.InvalidAuthAPIHeader;
        }
    }

    return AuthError.InvalidAuthAPIHeader;
}

pub fn validateOAuthToken(self: *Self, allocator: std.mem.Allocator, authHeader: []const u8) AuthError!void {
    const token = authToken(authHeader) orelse return AuthError.InvalidAuthToken;

    var jwtTokenizer = jwt.Token.init(allocator);
    jwtTokenizer.parse(token);
    defer jwtTokenizer.deinit();

    const jwtHeader = jwtTokenizer.getHeaders() catch |err| switch (err) {
        else => {
            return AuthError.InvalidAuthToken;
        },
    };
    defer jwtHeader.deinit();

    // `kid` is optional and absent in many tokens. Keep it optional so we never
    // compare an uninitialized slice against the key set.
    var kid: ?[]const u8 = null;
    if (jwtHeader.value.object.get("kid")) |k| {
        kid = k.string;
    }

    // Copy the verify fields under the refresh mutex. The cron refresher
    // replaces and frees pubKeys while request threads validate tokens, so
    // looking up a pointer into the map and verifying after unlocking would be
    // a use-after-free.
    var key_copy: publiKey = undefined;
    var dug = false;
    {
        self.mutex.lockUncancelable(self.container.io);
        defer self.mutex.unlock(self.container.io);
        if (kid) |k| {
            if (self.pubKeys.get(k)) |pk| {
                key_copy = try dupeVerifyKey(allocator, pk);
                dug = true;
            }
        }
    }

    if (!dug) {
        self.logErr("oauth validate: kid not found in pubKeys");
        return AuthError.TokenInvalidClaims;
    }
    defer freeVerifyKey(allocator, key_copy);

    // Verify the signature against the matched JWKS public key before trusting
    // any claims. Otherwise, a token with forged or no signature is accepted,
    // and anyone can mint a JWT with arbitrary claims.
    if (!self.verifyTokenSignature(allocator, token, &key_copy)) {
        self.logErr("oauth validate: signature verification failed");
        return AuthError.TokenInvalidClaims;
    }

    const claims = jwtTokenizer.getClaims() catch {
        self.logErr("oauth validate: getClaims failed");
        return AuthError.TokenInvalidClaims;
    };
    defer claims.deinit();

    var validator = jwt.Validator.init(allocator, &jwtTokenizer) catch {
        self.logErr("oauth validate: validator init failed");
        return AuthError.TokenInvalidClaims;
    };
    defer validator.deinit();

    const now = @as(i64, @intCast(@divFloor(utils.nowReal().nanoseconds, 1_000_000_000)));
    if (validator.isExpired(now)) {
        return AuthError.TokenInvalidClaims;
    }

    // Enforce not-before (`nbf`) to reject tokens that are not yet valid. The
    // validator treats a missing `nbf` claim as valid.
    if (!validator.isMinimumTimeBefore(now)) {
        return AuthError.TokenInvalidClaims;
    }

    // Enforce audience and issuer only when configured, so existing deployments
    // are unaffected.
    if (self.expected_audience) |aud| {
        if (!validator.isPermittedFor(&[_][]const u8{aud})) {
            return AuthError.TokenInvalidClaims;
        }
    }
    if (self.expected_issuer) |iss| {
        if (!validator.hasBeenIssuedBy(&[_][]const u8{iss})) {
            return AuthError.TokenInvalidClaims;
        }
    }

    return;
}

/// Log an error against the wired container. The container is always present in
/// production and in tests, which pass a stack container.
fn logErr(self: *Self, msg: []const u8) void {
    self.container.log.Err(self.container.allocator, msg);
}

/// Verify a JWT RSA signature against a JWKS `publiKey`. Only the `RS*` family
/// is accepted. Any other algorithm (`none`, `HS`, `EC`) returns false. Returns
/// true only when the signature is valid for `key`.
fn verifyTokenSignature(self: *Self, allocator: std.mem.Allocator, token: []const u8, key: *publiKey) bool {
    _ = self;
    // Check the algorithm explicitly. Refuse any unsupported algorithm to avoid
    // an algorithm-confusion downgrade (`none`, or `HS256` with the public key
    // treated as an HMAC secret).
    if (key.alg.len < 2 or !std.mem.eql(u8, key.alg[0..2], "RS")) {
        return false;
    }

    const n = jwt.utils.base64UrlDecode(allocator, key.n) catch return false;
    defer allocator.free(n);
    const e = jwt.utils.base64UrlDecode(allocator, key.e) catch return false;
    defer allocator.free(e);

    // Reject empty modulus or exponent before calling the crypto layer, which
    // panics on malformed keys.
    if (n.len == 0 or e.len == 0) return false;

    const rsa_pub = jwt.crypto_rsa.PublicKey.fromBytes(n, e) catch return false;
    var method = jwt.SigningMethodRS256.init(allocator);
    // `parse` validates the header (`typ`, `alg`) and the RS256 signature
    // against `rsa_pub`. The returned Token is arena-owned by the request, so it
    // needs no deinit here.
    _ = method.parse(token, rsa_pub) catch return false;
    return true;
}

/// Free the heap copies that `refreshKeys` made for one JWKS key.
fn freePubKey(allocator: std.mem.Allocator, key: publiKey) void {
    allocator.free(key.kid);
    allocator.free(key.kty);
    allocator.free(key.use);
    allocator.free(key.n);
    allocator.free(key.e);
    allocator.free(key.alg);
}

/// Duplicate every owned field of a JWKS key. On partial allocation failure,
/// free the fields already copied so the map refresh does not leak on OOM.
fn dupePubKey(allocator: std.mem.Allocator, key: publiKey) !publiKey {
    const kid = try allocator.dupe(u8, key.kid);
    errdefer allocator.free(kid);
    const kty = try allocator.dupe(u8, key.kty);
    errdefer allocator.free(kty);
    const use_value = try allocator.dupe(u8, key.use);
    errdefer allocator.free(use_value);
    const n = try allocator.dupe(u8, key.n);
    errdefer allocator.free(n);
    const e = try allocator.dupe(u8, key.e);
    errdefer allocator.free(e);
    const alg = try allocator.dupe(u8, key.alg);
    return .{
        .kid = kid,
        .kty = kty,
        .use = use_value,
        .n = n,
        .e = e,
        .alg = alg,
    };
}

/// Copy only the fields signature verification needs. The token validator
/// works on this copy after releasing the refresh mutex.
fn dupeVerifyKey(allocator: std.mem.Allocator, key: publiKey) !publiKey {
    const alg = try allocator.dupe(u8, key.alg);
    errdefer allocator.free(alg);
    const n = try allocator.dupe(u8, key.n);
    errdefer allocator.free(n);
    const e = try allocator.dupe(u8, key.e);
    return .{
        .kid = "",
        .kty = "",
        .use = "",
        .n = n,
        .e = e,
        .alg = alg,
    };
}

fn freeVerifyKey(allocator: std.mem.Allocator, key: publiKey) void {
    allocator.free(key.alg);
    allocator.free(key.n);
    allocator.free(key.e);
}

/// Free a provider and its owned key maps. OAuth key copies live on the heap
/// allocator; Basic and API-key maps live in the bootstrap arena and only need
/// their map deinitialized.
pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    switch (self.mode) {
        .OAuth => {
            var it = self.pubKeys.iterator();
            while (it.next()) |entry| {
                freePubKey(allocator, entry.value_ptr.*);
            }
            self.pubKeys.deinit();
        },
        .Basic, .APIKey => {
            self.keys.deinit();
        },
        .None => {},
    }
    allocator.destroy(self);
}

pub fn retrieveUserName(_: *Self, allocator: std.mem.Allocator, authHeader: []const u8) AuthError!?[]const u8 {
    const token = authToken(authHeader) orelse return AuthError.InvalidAuthToken;

    const size = Decoder.calcSizeForSlice(token) catch return AuthError.InvalidPadding;
    const decoded = try allocator.alloc(u8, size);
    defer allocator.free(decoded);
    Decoder.decode(decoded, token) catch return AuthError.InvalidPadding;

    var values = std.mem.splitAny(u8, decoded, ":");
    var headerKey: []const u8 = undefined;
    while (values.next()) |value| {
        headerKey = value;
        break;
    }

    return try allocator.dupe(u8, headerKey);
}

pub fn retrieveClaims(_: *Self, allocator: std.mem.Allocator, authHeader: []const u8) AuthError!jwtClaims {
    const token = authToken(authHeader) orelse return AuthError.InvalidAuthToken;

    var jwtTokenizer = jwt.Token.init(allocator);
    jwtTokenizer.parse(token);
    defer jwtTokenizer.deinit();

    const claims = jwtTokenizer.getClaimsT(jwtClaims) catch |err| switch (err) {
        else => {
            return AuthError.TokenInvalidClaims;
        },
    };
    defer claims.deinit();

    // The claim strings live in `jwtTokenizer`'s internal arena, which
    // `jwtTokenizer.deinit()` frees. Returning `claims.value` directly would
    // give the caller slices into freed memory. Dup each present string field
    // into `allocator` (the request arena in RBAC/request paths). Callers own
    // the duped slices.
    var result: jwtClaims = .{};
    if (claims.value.iss) |v| {
        result.iss = try allocator.dupe(u8, v);
    }
    if (claims.value.aud) |v| {
        result.aud = try allocator.dupe(u8, v);
    }
    if (claims.value.sub) |v| {
        result.sub = try allocator.dupe(u8, v);
    }
    if (claims.value.jti) |v| {
        result.jti = try allocator.dupe(u8, v);
    }
    if (claims.value.role.len > 0) {
        result.role = try allocator.dupe(u8, claims.value.role);
    }
    return result;
}

pub fn refreshKeys(ctx: *Context) !void {
    const ap = ctx.container.authProvider;
    const now_ms = @divFloor(utils.nowMonotonic().nanoseconds, 1_000_000);

    // Surge protection: refresh no more often than the base interval, and back
    // off exponentially after consecutive failures. Inside the window, keep the
    // last-known-good keys instead of flooding an unresponsive IdP.
    const since_ms = if (ap.last_refresh_ms == 0) std.math.maxInt(i128) else now_ms - ap.last_refresh_ms;
    const min_interval_ms = if (ap.refresh_failures == 0) jwks_min_interval_ms else jwksRetryDelayMs(ap.refresh_failures);
    if (since_ms < min_interval_ms) {
        return;
    }

    // The defer reads `ok` so a successful fetch resets the failure count, while
    // any early return records a failure for the next backoff.
    var ok = false;
    defer {
        ap.last_refresh_ms = now_ms;
        if (ok) {
            ap.refresh_failures = 0;
            ap.last_refresh_ok.store(true, .release);
        } else {
            ap.refresh_failures += 1;
            ap.last_refresh_ok.store(false, .release);
        }
    }

    const http = ctx.getService("zero-jwks-service") orelse {
        ctx.err("zero jwks service is not available");
        return ClientError.ServiceNotReachable;
    };

    // Use a per-refresh arena for the HTTP response parse and request logs.
    // The eager startup refresh runs on a context backed by the long-lived
    // container allocator, so parsing there without a temporary arena would
    // leak the JWKS document.
    var local_arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer local_arena.deinit();
    var call_ctx = ctx.*;
    call_ctx.allocator = local_arena.allocator();
    const parsed = (try http.get(&call_ctx, publicKeys, "", null, null)) orelse {
        return ClientError.ResponseParseFailed;
    };

    // `http.get` returns slices owned by the temporary arena above. Copy every
    // key onto the heap allocator that owns `pubKeys`, and replace entries
    // under the mutex so concurrent token validation never reads freed memory.
    const allocator = ctx.container.allocator;
    for (parsed.keys) |key| {
        const owned = try dupePubKey(allocator, key);
        errdefer freePubKey(allocator, owned);
        ap.mutex.lockUncancelable(ctx.io);
        defer ap.mutex.unlock(ctx.io);
        if (ap.pubKeys.fetchRemove(key.kid)) |old| {
            freePubKey(allocator, old.value);
        }
        try ap.pubKeys.put(owned.kid, owned);
    }

    ok = true;
    ctx.info("oauth keys refreshed");
}

/// Report whether the last JWKS refresh succeeded. Wired as a custom health
/// check so Kubernetes can fail the liveness probe when the IdP stays
/// unreachable. The refresh cron keeps retrying with backoff in the meantime.
pub fn jwksHealthy(self: *Self) bool {
    return self.last_refresh_ok.load(.acquire);
}

test "AuthMode.str returns correct strings" {
    try std.testing.expectEqualStrings("Basic", AuthMode.Basic.str());
    try std.testing.expectEqualStrings("APIKey", AuthMode.APIKey.str());
    try std.testing.expectEqualStrings("OAuth", AuthMode.OAuth.str());
}

test "jwksRetryDelayMs backs off exponentially and caps" {
    try std.testing.expectEqual(jwks_min_interval_ms, jwksRetryDelayMs(0));
    try std.testing.expectEqual(jwks_min_interval_ms * 2, jwksRetryDelayMs(1));
    try std.testing.expectEqual(jwks_min_interval_ms * 8, jwksRetryDelayMs(3));
    try std.testing.expectEqual(jwks_max_backoff_ms, jwksRetryDelayMs(5));
    try std.testing.expectEqual(jwks_max_backoff_ms, jwksRetryDelayMs(10));
}

test "validateAPIKeyAuth rejects unknown API key" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    try keys.put("my-api-key", "valid");

    var auth = AuthProvider{
        .mode = AuthMode.APIKey,
        .container = undefined,
        .keys = keys,
    };

    const result = auth.validateAPIKeyAuth(allocator, "ApiKey wrong-key", null);
    try std.testing.expectError(AuthError.InvalidAuthAPIHeader, result);
}

test "validateAPIKeyAuth accepts known API key" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    try keys.put("my-api-key", "valid");

    var auth = AuthProvider{
        .mode = AuthMode.APIKey,
        .container = undefined,
        .keys = keys,
    };

    _ = try auth.validateAPIKeyAuth(allocator, "ApiKey my-api-key", null);
    try std.testing.expect(1 == 1);
}

test "validateBasicAuth rejects wrong password" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    try keys.put("user", "correct");

    var auth = AuthProvider{
        .mode = AuthMode.Basic,
        .container = undefined,
        .keys = keys,
    };

    var buf: [64]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&buf, "user:wrong");
    const header = try std.fmt.allocPrint(allocator, "Basic {s}", .{enc});
    defer allocator.free(header);

    try std.testing.expectError(
        AuthError.InvalidCredentials,
        auth.validateBasicAuth(allocator, header, null),
    );
}

test "validateBasicAuth accepts correct password" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    try keys.put("user", "correct");

    var auth = AuthProvider{
        .mode = AuthMode.Basic,
        .container = undefined,
        .keys = keys,
    };

    var buf: [64]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&buf, "user:correct");
    const header = try std.fmt.allocPrint(allocator, "Basic {s}", .{enc});
    defer allocator.free(header);

    try auth.validateBasicAuth(allocator, header, null);
}

test "validateBasicAuth accepts password containing colons" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    // The stored password contains colons. Only the first colon in the decoded
    // credential separates the user from the password.
    try keys.put("user", "pass:with:colons");

    var auth = AuthProvider{
        .mode = AuthMode.Basic,
        .container = undefined,
        .keys = keys,
    };

    var buf: [64]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&buf, "user:pass:with:colons");
    const header = try std.fmt.allocPrint(allocator, "Basic {s}", .{enc});
    defer allocator.free(header);

    try auth.validateBasicAuth(allocator, header, null);
}

test "validateBasicAuth rejects credential without colon" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    try keys.put("user", "whatever");

    var auth = AuthProvider{
        .mode = AuthMode.Basic,
        .container = undefined,
        .keys = keys,
    };

    var buf: [64]u8 = undefined;
    // Without a colon there is no password segment. `headerPassword` must not
    // read undefined memory.
    const enc = std.base64.standard.Encoder.encode(&buf, "user");
    const header = try std.fmt.allocPrint(allocator, "Basic {s}", .{enc});
    defer allocator.free(header);

    try std.testing.expectError(
        AuthError.InvalidCredentials,
        auth.validateBasicAuth(allocator, header, null),
    );
}

test "validateBasicAuth accepts empty password" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    // An empty stored password is a valid, if weak, credential. The trailing
    // colon yields an empty password slice.
    try keys.put("user", "");

    var auth = AuthProvider{
        .mode = AuthMode.Basic,
        .container = undefined,
        .keys = keys,
    };

    var buf: [64]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&buf, "user:");
    const header = try std.fmt.allocPrint(allocator, "Basic {s}", .{enc});
    defer allocator.free(header);

    try auth.validateBasicAuth(allocator, header, null);
}

test "validateAPIKeyAuth KV accepts matching stored value" {
    const allocator = std.testing.allocator;
    var c = root.container{ .allocator = allocator };
    const mem = try root.kvstore.memory.KVMemory.create(allocator);
    const kv = try allocator.create(root.KVStore);
    kv.* = root.KVStore.init(mem, .memory, null);
    c.defaultKV = kv;
    defer kv.deinit(allocator); // Frees the memory backend and the wrapper.

    var ctx: root.Context = .{ .allocator = allocator, .container = &c };
    // The KV contract requires the stored credential to equal the presented token.
    try kv.set(&ctx, "auth:apikey:my-token", "my-token");

    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    var auth = AuthProvider{
        .mode = AuthMode.APIKey,
        .container = &c,
        .keys = keys,
    };

    try auth.validateAPIKeyAuth(allocator, "my-token", &ctx);
}

test "validateAPIKeyAuth KV rejects mismatched stored value" {
    const allocator = std.testing.allocator;
    var c = root.container{ .allocator = allocator };
    const mem = try root.kvstore.memory.KVMemory.create(allocator);
    const kv = try allocator.create(root.KVStore);
    kv.* = root.KVStore.init(mem, .memory, null);
    c.defaultKV = kv;
    defer kv.deinit(allocator);

    var ctx: root.Context = .{ .allocator = allocator, .container = &c };
    // A present key with a value that does not match the token must not authenticate.
    try kv.set(&ctx, "auth:apikey:my-token", "some-other-value");

    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    var auth = AuthProvider{
        .mode = AuthMode.APIKey,
        .container = &c,
        .keys = keys,
    };

    try std.testing.expectError(
        AuthError.InvalidAuthAPIHeader,
        auth.validateAPIKeyAuth(allocator, "my-token", &ctx),
    );
}

test "retrieveUserName strips Basic prefix and decodes user" {
    const allocator = std.testing.allocator;

    var auth = AuthProvider{
        .mode = AuthMode.Basic,
        .container = undefined,
        .keys = undefined,
    };

    var buf: [64]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&buf, "alice:secret");
    const header = try std.fmt.allocPrint(allocator, "Basic {s}", .{enc});
    defer allocator.free(header);

    // Decoding the whole "Basic..." header used to fail with InvalidPadding.
    const user = try auth.retrieveUserName(allocator, header);
    defer if (user) |u| allocator.free(u);
    try std.testing.expectEqualStrings("alice", user.?);
}

test "validateAPIKeyAuth accepts bare key without scheme prefix" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    try keys.put("known-key", "valid");

    var auth = AuthProvider{
        .mode = AuthMode.APIKey,
        .container = undefined,
        .keys = keys,
    };

    // A bare key (no "ApiKey " prefix) is the normal client case. The old
    // `index == 1` logic left `token` unassigned and hashed a wild pointer
    // (GPE). It must now match directly.
    try auth.validateAPIKeyAuth(allocator, "known-key", null);
}

test "validateAPIKeyAuth accepts scheme-prefixed key" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    try keys.put("known-key", "valid");

    var auth = AuthProvider{
        .mode = AuthMode.APIKey,
        .container = undefined,
        .keys = keys,
    };

    try auth.validateAPIKeyAuth(allocator, "ApiKey known-key", null);
}

test "validateAPIKeyAuth rejects unknown bare key" {
    const allocator = std.testing.allocator;
    var keys = std.StringHashMap([]const u8).init(allocator);
    defer keys.deinit();
    try keys.put("known-key", "valid");

    var auth = AuthProvider{
        .mode = AuthMode.APIKey,
        .container = undefined,
        .keys = keys,
    };

    try std.testing.expectError(AuthError.InvalidAuthAPIHeader, auth.validateAPIKeyAuth(allocator, "wrong-key", null));
}

// OAuth `aud`, `iss` and expiry enforcement tests. `makeOAuthJwt` builds a
// structurally valid JWT with a dummy signature, so `validateOAuthToken` is
// expected to reject every case with `TokenInvalidClaims`.

fn b64url(alloc: std.mem.Allocator, in: []const u8) ![]u8 {
    const a = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < in.len) : (i += 3) {
        const b0 = in[i];
        const b1 = if (i + 1 < in.len) in[i + 1] else 0;
        const b2 = if (i + 2 < in.len) in[i + 2] else 0;
        const n = @as(u32, b0) << 16 | @as(u32, b1) << 8 | @as(u32, b2);
        try out.append(alloc, a[(n >> 18) & 63]);
        try out.append(alloc, a[(n >> 12) & 63]);
        if (i + 1 < in.len) {
            try out.append(alloc, a[(n >> 6) & 63]);
        }
        if (i + 2 < in.len) {
            try out.append(alloc, a[n & 63]);
        }
    }
    return try out.toOwnedSlice(alloc);
}

fn makeOAuthJwt(
    alloc: std.mem.Allocator,
    aud: []const u8,
    iss: []const u8,
    exp: i64,
    nbf: i64,
) ![]u8 {
    const header = try std.fmt.allocPrint(alloc, "{{\"alg\":\"RS256\",\"typ\":\"JWT\",\"kid\":\"test-kid\"}}", .{});
    defer alloc.free(header);
    const payload = try std.fmt.allocPrint(
        alloc,
        "{{\"aud\":\"{s}\",\"iss\":\"{s}\",\"exp\":{d},\"nbf\":{d}}}",
        .{ aud, iss, exp, nbf },
    );
    defer alloc.free(payload);
    const h = try b64url(alloc, header);
    defer alloc.free(h);
    const p = try b64url(alloc, payload);
    defer alloc.free(p);
    return std.fmt.allocPrint(alloc, "{s}.{s}.deadbeef", .{ h, p });
}

fn makeOAuthProvider(alloc: std.mem.Allocator, container: *root.container, aud: ?[]const u8, iss: ?[]const u8) !AuthProvider {
    // The validator locks the refresh mutex using the container I/O reactor.
    container.io = std.testing.io;
    var pub_keys = std.StringHashMap(publiKey).init(alloc);
    try pub_keys.put("test-kid", publiKey{
        .kid = "test-kid",
        .kty = "RSA",
        .use = "sig",
        .n = "",
        .e = "",
        .alg = "RS256",
    });
    return AuthProvider{
        .mode = AuthMode.OAuth,
        .container = container,
        .pubKeys = pub_keys,
        .expected_audience = aud,
        .expected_issuer = iss,
    };
}

test "dupePubKey / freePubKey replace loop does not leak old keys" {
    const allocator = std.testing.allocator;
    var map = std.StringHashMap(publiKey).init(allocator);
    const source = publiKey{
        .kid = "kid-1",
        .kty = "RSA",
        .use = "sig",
        .n = "modulus",
        .e = "AQAB",
        .alg = "RS256",
    };
    for (0..3) |_| {
        const owned = try dupePubKey(allocator, source);
        errdefer freePubKey(allocator, owned);
        if (map.fetchRemove(owned.kid)) |old| {
            freePubKey(allocator, old.value);
        }
        try map.put(owned.kid, owned);
    }
    var it = map.iterator();
    while (it.next()) |entry| {
        freePubKey(allocator, entry.value_ptr.*);
    }
    map.deinit();
}

// Regression test for the signature-verification gate: a JWT with valid claims
// but an unverifiable RSA signature must be rejected. Otherwise anyone can
// mint a JWT with arbitrary claims.
test "validateOAuthToken rejects token with unverifiable signature" {
    const alloc = std.testing.allocator;
    var c = root.container{ .allocator = alloc, .log = try root.logger.create(alloc) };
    c.log.logLevel = 4;
    defer c.log.deinit();
    var auth = try makeOAuthProvider(alloc, &c, "my-audience", "issuer");
    defer auth.pubKeys.deinit();

    const jwt_str = try makeOAuthJwt(alloc, "my-audience", "issuer", 9999999999, 1);
    defer alloc.free(jwt_str);
    const header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{jwt_str});
    defer alloc.free(header);

    try std.testing.expectError(AuthError.TokenInvalidClaims, auth.validateOAuthToken(alloc, header));
}

test "validateOAuthToken rejects token with wrong audience" {
    const alloc = std.testing.allocator;
    var c = root.container{ .allocator = alloc, .log = try root.logger.create(alloc) };
    c.log.logLevel = 4;
    defer c.log.deinit();
    var auth = try makeOAuthProvider(alloc, &c, "my-audience", "issuer");
    defer auth.pubKeys.deinit();

    const jwt_str = try makeOAuthJwt(alloc, "other-audience", "issuer", 9999999999, 1);
    defer alloc.free(jwt_str);
    const header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{jwt_str});
    defer alloc.free(header);

    try std.testing.expectError(AuthError.TokenInvalidClaims, auth.validateOAuthToken(alloc, header));
}

test "validateOAuthToken rejects token with wrong issuer" {
    const alloc = std.testing.allocator;
    var c = root.container{ .allocator = alloc, .log = try root.logger.create(alloc) };
    c.log.logLevel = 4;
    defer c.log.deinit();
    var auth = try makeOAuthProvider(alloc, &c, "my-audience", "issuer");
    defer auth.pubKeys.deinit();

    const jwt_str = try makeOAuthJwt(alloc, "my-audience", "evil-issuer", 9999999999, 1);
    defer alloc.free(jwt_str);
    const header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{jwt_str});
    defer alloc.free(header);

    try std.testing.expectError(AuthError.TokenInvalidClaims, auth.validateOAuthToken(alloc, header));
}

test "validateOAuthToken rejects expired token" {
    const alloc = std.testing.allocator;
    var c = root.container{ .allocator = alloc, .log = try root.logger.create(alloc) };
    c.log.logLevel = 4;
    defer c.log.deinit();
    var auth = try makeOAuthProvider(alloc, &c, "my-audience", "issuer");
    defer auth.pubKeys.deinit();

    // exp is in the past (1s after epoch); nbf is also in the past so it passes.
    const jwt_str = try makeOAuthJwt(alloc, "my-audience", "issuer", 1, 1);
    defer alloc.free(jwt_str);
    const header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{jwt_str});
    defer alloc.free(header);

    try std.testing.expectError(AuthError.TokenInvalidClaims, auth.validateOAuthToken(alloc, header));
}

// A token whose header omits `kid` must be rejected cleanly. The old code left
// `kid` undefined and compared garbage against the key set.
test "validateOAuthToken rejects token without kid" {
    const alloc = std.testing.allocator;
    var c = root.container{ .allocator = alloc, .log = try root.logger.create(alloc) };
    c.log.logLevel = 4;
    defer c.log.deinit();
    var auth = try makeOAuthProvider(alloc, &c, "my-audience", "issuer");
    defer auth.pubKeys.deinit();

    const header_json = "{\"alg\":\"RS256\",\"typ\":\"JWT\"}";
    const payload_json = "{\"aud\":\"my-audience\",\"issuer\":\"issuer\",\"exp\":9999999999,\"nbf\":1}";
    const h = try b64url(alloc, header_json);
    defer alloc.free(h);
    const p = try b64url(alloc, payload_json);
    defer alloc.free(p);
    const jwt_str = try std.fmt.allocPrint(alloc, "{s}.{s}.deadbeef", .{ h, p });
    defer alloc.free(jwt_str);
    const auth_header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{jwt_str});
    defer alloc.free(auth_header);

    try std.testing.expectError(AuthError.TokenInvalidClaims, auth.validateOAuthToken(alloc, auth_header));
}

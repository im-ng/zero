const std = @import("std");
const httpz = @import("httpz");
const root = @import("../zero.zig");
const Self = @This();
const Client = @This();

const constants = root.constants;
const Context = root.Context;
const conainer = root.container;
const Responder = root.responder;
const utils = root.utils;
const Headers = std.http.Client.Request.Headers;
const ClientError = root.Error.ClientError;
const zul = root.zul;

const CircuitBreaker = @import("circuitBreaker.zig").CircuitBreaker;
const CircuitBreakerConfig = @import("circuitBreaker.zig").CircuitBreakerConfig;
pub const RateLimiter = @import("rateLimiter.zig").RateLimiter;
pub const RateLimiterConfig = @import("rateLimiter.zig").RateLimiterConfig;
const outbound_auth = @import("outboundAuth.zig");
const otel = root.otel;

pub const OutboundAuth = outbound_auth.OutboundAuth;
pub const OutboundAuthMode = outbound_auth.OutboundAuthMode;
pub const BasicConfig = outbound_auth.BasicConfig;
pub const ApiKeyConfig = outbound_auth.ApiKeyConfig;
pub const OAuthConfig = outbound_auth.OAuthConfig;

/// Per-service configuration for `app.addHttpService`. Explicit values override
/// any `SERVICE_<NAME>_*` env defaults that `fromEnv` resolves.
pub const ServiceOptions = struct {
    auth: ?OutboundAuth = null,
    circuitBreaker: ?CircuitBreakerConfig = null,
    rateLimiter: ?RateLimiterConfig = null,
    /// Whole-request deadline (ms) for this downstream: connect, headers, and
    /// body. null (default) means no deadline. Enforced by racing the HTTP call
    /// against an Io timer and cancelling on expiry.
    timeout_ms: ?u64 = null,
    /// Maximum number of additional attempts for transient failures (network
    /// errors and 5xx). 0 (default) means no retry.
    max_retries: ?u32 = null,
    /// Base backoff in ms between retries. The delay is linear:
    /// `retry_base_ms * attempt`. 0 means no backoff.
    retry_base_ms: ?i64 = null,
};

const TokenResponse = struct {
    access_token: []const u8,
    token_type: ?[]const u8 = null,
    expires_in: ?u64 = null,
    refresh_token: ?[]const u8 = null,
    refresh_expires_in: ?u64 = 0,
    not_before_policy: ?u64 = 0,
    scope: ?[]const u8 = null,
};

container: *root.container = undefined,
client: zul.http.Client,
url: ?[]const u8 = undefined,
name: []const u8 = undefined,

/// Outbound auth to attach to every request (null means none).
auth: ?OutboundAuth = null,
/// Circuit breaker for this downstream (null means disabled).
breaker: ?CircuitBreaker = null,
/// Per-service fixed-window rate limiter (null means disabled).
limiter: ?RateLimiter = null,
/// Whole-request deadline (ms) for calls to this service. See `ServiceOptions`.
timeout_ms: ?u64 = null,
/// Maximum additional attempts for transient failures (network errors and 5xx).
max_retries: ?u32 = null,
/// Base backoff (ms) between retries; delay = base * attempt (linear).
retry_base_ms: ?i64 = null,

/// Cached OAuth token (runtime, managed by `ensureOAuthToken`).
oauth_token: ?[]const u8 = null,
oauth_expires_at: i128 = 0,
oauth_mutex: std.Io.Mutex = .init,
oauth_client: ?zul.http.Client = null,
/// Circuit breaker for the OAuth token endpoint. It is separate from the
/// downstream breaker so a flapping IdP cannot pin every outbound call.
oauth_breaker: ?CircuitBreaker = null,

pub fn create(
    ct: *root.container,
    service_name: []const u8,
    _url: []const u8,
) !*Client {
    return createWithConfig(
        ct,
        service_name,
        _url,
        ServiceOptions{},
    );
}

pub fn createWithConfig(
    ct: *root.container,
    service_name: []const u8,
    _url: []const u8,
    opts: ServiceOptions,
) !*Client {
    const c = try ct.allocator.create(Client);

    // `allocator.create` returns uninitialized memory, so assign the full struct
    // literal to apply every default (`oauth_token = null`, `oauth_client = null`,
    // `oauth_mutex = .init`). Otherwise those fields hold garbage and `deinit`
    // frees a dangling token pointer and crashes at shutdown.
    c.* = .{
        .container = ct,
        .client = zul.http.Client.init(ct.io, ct.allocator),
        .name = service_name,
        .url = _url,
        .auth = opts.auth,
        .timeout_ms = opts.timeout_ms,
        .max_retries = opts.max_retries,
        .retry_base_ms = opts.retry_base_ms,
        .breaker = if (opts.circuitBreaker) |cb| CircuitBreaker.init(cb) else null,
        .limiter = if (opts.rateLimiter) |rl| RateLimiter.init(rl) else null,
        .oauth_breaker = CircuitBreaker.init(CircuitBreakerConfig{}),
    };

    return c;
}

pub fn deinit(self: *Self) void {
    if (self.oauth_token) |token| {
        self.container.allocator.free(token);
        self.oauth_token = null;
    }

    if (self.oauth_client) |*c| {
        c.deinit();
    }

    self.client.deinit();
}

/// Resolve per-service auth and circuit-breaker config from `SERVICE_<NAME>_*`
/// env keys. The service name is uppercased, and non-alphanumeric chars become `_`.
pub fn fromEnv(ct: *root.container, name: []const u8) ServiceOptions {
    var opts: ServiceOptions = .{};

    const prefix = serviceEnvPrefix(ct, name) catch return opts;
    defer ct.allocator.free(prefix);

    const mode = cfgGet(ct, prefix, "AUTH_MODE");
    const m = std.meta.stringToEnum(OutboundAuthMode, mode);

    if (m) |selected| {
        switch (selected) {
            .none => {},
            .apiKey => {
                const key = cfgGet(ct, prefix, "API_KEY");

                if (!std.mem.eql(u8, key, "")) {
                    opts.auth = .{
                        .mode = .apiKey,
                        .apiKey = .{ .key = key },
                    };
                }
            },
            .basic => {
                const u = cfgGet(ct, prefix, "BASIC_USER");
                const p = cfgGet(ct, prefix, "BASIC_PASS");

                if (!std.mem.eql(u8, u, "") and !std.mem.eql(u8, p, "")) {
                    opts.auth = .{
                        .mode = .basic,
                        .basic = .{ .username = u, .password = p },
                    };
                }
            },
            .oauth => {
                const tu = cfgGet(ct, prefix, "OAUTH_TOKEN_URL");
                const cid = cfgGet(ct, prefix, "OAUTH_CLIENT_ID");
                const sec = cfgGet(ct, prefix, "OAUTH_CLIENT_SECRET");

                if (!std.mem.eql(u8, tu, "") and
                    !std.mem.eql(u8, cid, "") and
                    !std.mem.eql(u8, sec, ""))
                {
                    opts.auth = .{ .mode = .oauth, .oauth = .{
                        .tokenUrl = tu,
                        .clientId = cid,
                        .clientSecret = sec,
                        .scope = optCfgGet(ct, prefix, "OAUTH_SCOPE"),
                        .audience = optCfgGet(ct, prefix, "OAUTH_AUDIENCE"),
                    } };
                }
            },
        }
    }

    var cb: CircuitBreakerConfig = .{};

    const ft = cfgGet(ct, prefix, "CB_FAILURE_THRESHOLD");
    const cd = cfgGet(ct, prefix, "CB_COOLDOWN_MS");

    if (!std.mem.eql(u8, ft, "")) {
        cb.failure_threshold = std.fmt.parseInt(u32, ft, 10) catch cb.failure_threshold;
    }

    if (!std.mem.eql(u8, cd, "")) {
        cb.cooldown_ms = std.fmt.parseUnsigned(u64, cd, 10) catch cb.cooldown_ms;
    }

    opts.circuitBreaker = cb;

    const to = cfgGet(ct, prefix, "TIMEOUT_MS");
    if (!std.mem.eql(u8, to, "")) {
        opts.timeout_ms = std.fmt.parseUnsigned(u64, to, 10) catch null;
    }

    const mr = cfgGet(ct, prefix, "MAX_RETRIES");
    if (!std.mem.eql(u8, mr, "")) {
        opts.max_retries = std.fmt.parseUnsigned(u32, mr, 10) catch null;
    }

    const rb = cfgGet(ct, prefix, "RETRY_BASE_MS");
    if (!std.mem.eql(u8, rb, "")) {
        opts.retry_base_ms = std.fmt.parseInt(i64, rb, 10) catch null;
    }

    const rl_limit = cfgGet(ct, prefix, "RATE_LIMIT");
    const rl_window = cfgGet(ct, prefix, "RATE_LIMIT_WINDOW_MS");

    if (!std.mem.eql(u8, rl_limit, "")) {
        var rc: RateLimiterConfig = .{ .allocator = ct.allocator, .enabled = true };
        rc.limit = std.fmt.parseUnsigned(u64, rl_limit, 10) catch rc.limit;
        if (!std.mem.eql(u8, rl_window, "")) {
            rc.window_ms = std.fmt.parseInt(i64, rl_window, 10) catch rc.window_ms;
        }
        opts.rateLimiter = rc;
    }

    return opts;
}

fn serviceEnvPrefix(ct: *root.container, name: []const u8) ![]const u8 {
    const prefix = "SERVICE_";
    const buf = try ct.allocator.alloc(u8, prefix.len + name.len);
    @memcpy(buf[0..prefix.len], prefix);

    var i: usize = prefix.len;
    for (name) |ch| {
        const up: u8 = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
        buf[i] = if (up == '-' or up == ' ') '_' else up;
        i += 1;
    }

    return buf[0..i];
}

fn cfgGet(ct: *root.container, prefix: []const u8, suffix: []const u8) []const u8 {
    const key = std.fmt.allocPrint(
        ct.allocator,
        "{s}_{s}",
        .{ prefix, suffix },
    ) catch return "";
    defer ct.allocator.free(key);

    return ct.config.getOrDefault(key, "");
}

fn optCfgGet(ct: *root.container, prefix: []const u8, suffix: []const u8) ?[]const u8 {
    const v = cfgGet(ct, prefix, suffix);

    if (std.mem.eql(u8, v, "")) {
        return null;
    }

    return v;
}

pub fn metric(
    self: *Self,
    duration: f64,
    method: []const u8,
    status: u16,
    path: []const u8,
) !void {
    try self.container.metricz.clientResponse(.{
        .method = method,
        .path = path,
        .status = status,
    }, duration);
}

pub fn log(
    _: *Self,
    ctx: *Context,
    traceId: []const u8,
    duration: f32,
    method: []const u8,
    status: u16,
    path: []const u8,
) !void {
    var buffer: []u8 = undefined;
    buffer = try ctx.allocator.alloc(u8, 200);
    buffer = try std.fmt.bufPrint(buffer, "{s}\t {d} {d}ms {s} {s}", .{ traceId, status, duration, method, path });
    ctx.info(buffer);
}

fn retryBackoffMs(self: *Self, attempt: u32) i64 {
    const base = self.retry_base_ms orelse constants.DEFAULT_SERVICE_RETRY_BASE_MS;
    return @as(i64, base) * @as(i64, attempt);
}

/// Backoff before the next retry. Honor a `Retry-After` hint (integer seconds) on
/// 429 or 503, capped at 60s; otherwise use the linear `base * attempt` backoff.
fn retryDelayMs(self: *Self, attempt: u32, res: zul.http.Response) i64 {
    if (res.header("Retry-After")) |ra| {
        const secs = std.fmt.parseUnsigned(u64, std.mem.trim(u8, ra, " \r\n"), 10) catch 0;
        if (secs > 0) {
            const capped: u64 = if (secs > 60) 60 else secs;
            return @as(i64, @intCast(capped)) * 1000;
        }
    }
    return self.retryBackoffMs(attempt);
}

pub fn get(
    self: *Self,
    ctx: *Context,
    comptime response: type,
    path: []const u8,
    queryParams: ?std.StringHashMap([]const u8),
    headers: ?std.StringHashMap([]const u8),
) !?response {
    return self.createAndSendRequest(
        ctx,
        std.http.Method.GET,
        path,
        queryParams,
        headers,
        null,
        response,
    );
}

/// Lightweight health probe for a downstream. Send one GET to `path` and return
/// the HTTP status (transport failure gives 0). It skips the circuit breaker and
/// retry loop so a health check cannot trip the breaker for real traffic.
pub fn ping(self: *Self, ctx: *Context, path: []const u8) !u16 {
    var url: []const u8 = undefined;
    url = try utils.combine(ctx.allocator, "{s}{s}", .{ self.url.?, path });
    defer ctx.allocator.free(url);

    // Reuse the persistent client from `createWithConfig` instead of opening a
    // new TCP/TLS connection for each ping.
    var req = try self.client.allocRequest(ctx.allocator, url);
    defer req.deinit();
    req.method = .GET;

    if (ctx.request) |r| {
        if (r.header("X-Correlation-ID")) |cid| {
            try req.header("X-Correlation-ID", cid);
        }
    }

    const res = try req.getResponse(.{});
    return res.status;
}

pub fn post(
    self: *Self,
    ctx: *Context,
    comptime response: type,
    path: []const u8,
    queryParams: ?std.StringHashMap([]const u8),
    headers: ?std.StringHashMap([]const u8),
    payload: ?[]const u8,
) !?response {
    return self.createAndSendRequest(
        ctx,
        std.http.Method.POST,
        path,
        queryParams,
        headers,
        payload,
        response,
    );
}

pub fn put(
    self: *Self,
    ctx: *Context,
    comptime response: type,
    path: []const u8,
    queryParams: ?std.StringHashMap([]const u8),
    headers: ?std.StringHashMap([]const u8),
    payload: ?[]const u8,
) !?response {
    return self.createAndSendRequest(
        ctx,
        std.http.Method.PUT,
        path,
        queryParams,
        headers,
        payload,
        response,
    );
}

pub fn delete(
    self: *Self,
    ctx: *Context,
    comptime response: type,
    path: []const u8,
    queryParams: ?std.StringHashMap([]const u8),
    headers: ?std.StringHashMap([]const u8),
    payload: ?[]const u8,
) !?response {
    return self.createAndSendRequest(
        ctx,
        std.http.Method.DELETE,
        path,
        queryParams,
        headers,
        payload,
        response,
    );
}

/// Copy query params and headers from the option maps to the outbound request.
fn applyRequestMaps(
    req: *zul.http.Request,
    queryParams: ?std.StringHashMap([]const u8),
    headers: ?std.StringHashMap([]const u8),
) !void {
    if (queryParams) |params| {
        var iterator = params.iterator();
        while (iterator.next()) |param| {
            try req.query(param.key_ptr.*, param.value_ptr.*);
        }
    }
    if (headers) |custom_headers| {
        var iterator = custom_headers.iterator();
        while (iterator.next()) |header| {
            try req.header(header.key_ptr.*, header.value_ptr.*);
        }
    }
}

// Connection-level errors that a fresh socket recovers from: a stale idle
// keep-alive reset or a truncated response. They are not upstream faults and
// must not count toward the circuit breaker. Reconnect and retry once.
fn isConnectionError(e: anyerror) bool {
    return switch (e) {
        error.WriteFailed, error.UnexpectedEof, error.ConnectionResetByPeer => true,
        else => false,
    };
}

/// Run `getResponse` under a whole-request deadline. The pinned zul client has no
/// request-timeout hook, so race the call against an Io timer and cancel on expiry.
/// Cancellation propagates through std.http cancelable points and aborts socket I/O.
fn getResponseWithDeadline(
    req: *zul.http.Request,
    io: std.Io,
    timeout_ms: u64,
) !zul.http.Response {
    const Result = union(enum) {
        response: anyerror!zul.http.Response,
        timeout: void,
    };
    var slots: [2]Result = undefined;
    var select = std.Io.Select(Result).init(io, &slots);
    defer select.cancelDiscard(); // Cancels the task that did not win.

    const Fetch = struct {
        fn call(r: *zul.http.Request) anyerror!zul.http.Response {
            return r.getResponse(.{});
        }
    };
    const Timer = struct {
        fn call(t_io: std.Io, ms: u64) void {
            std.Io.sleep(t_io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
        }
    };

    const started = std.Io.Timestamp.now(io, .awake);
    select.async(.response, Fetch.call, .{req});
    select.async(.timeout, Timer.call, .{ io, timeout_ms });

    const first = try select.await();
    return switch (first) {
        .response => |res| blk: {
            // A late timer can let the response win the Select race. Check the
            // clock too so an over-deadline response is still rejected.
            const elapsed_ns = std.Io.Timestamp.durationTo(
                started,
                std.Io.Timestamp.now(io, .awake),
            ).nanoseconds;
            if (elapsed_ns > @as(i128, timeout_ms) * std.time.ns_per_ms) {
                break :blk error.RequestTimeout;
            }
            break :blk res;
        },
        .timeout => error.RequestTimeout,
    };
}

fn createAndSendRequest(
    self: *Self,
    ctx: *Context,
    method: std.http.Method,
    path: []const u8,
    queryParams: ?std.StringHashMap([]const u8),
    headers: ?std.StringHashMap([]const u8),
    payload: ?[]const u8,
    comptime response: type,
) !?response {
    // `absoluteURL` is `self.url` (container-owned, do not free) or a newly
    // allocated `utils.combine` result that this function frees when `path` is
    // set. Do not free `&absoluteURL`: it is a stack-local slice header, so that
    // corrupts the heap.
    var absoluteURL: []const u8 = self.url.?;

    if (path.len > 0) {
        absoluteURL = try utils.combine(
            ctx.allocator,
            "{s}{s}",
            .{ self.url.?, path },
        );
    }
    defer if (path.len > 0) ctx.allocator.free(absoluteURL);

    var req: zul.http.Request = undefined;
    var req_owned = false;

    var res: zul.http.Response = undefined;
    var replayed: bool = false;
    var attempt: u32 = 0;
    var elapsed: f32 = 0;
    var elapsed_s: f64 = 0;
    const max_attempts = self.max_retries orelse 0;
    var conn_retry: u8 = 0;

    // Reuse the persistent client from `createWithConfig` so keep-alive sockets
    // are reused across requests. A stale idle socket that resets on first write
    // is handled by `req.deinit()` in the retry path, which evicts the dead
    // connection before the next attempt. Release `req` to the pool on return.
    defer if (req_owned) req.deinit();

    // The circuit breaker is consulted once per logical request before the retry
    // loop. It fails fast when open and is not tripped mid-flight. Transient
    // connection errors that are auto-retried do not count.
    if (self.breaker) |*b| {
        b.before() catch {
            self.container.metricz.circuitOpen(.{ .name = self.name }) catch {};
            return ClientError.CircuitOpen;
        };
    }

    while (true) {
        if (req_owned) {
            req.deinit();
        }
        req_owned = false;
        req = try self.client.allocRequest(ctx.allocator, absoluteURL);
        req_owned = true;

        req.method = method;

        // Propagate the inbound correlation id to the outbound request for
        // cross-service tracing. This does nothing when none is present.
        if (ctx.request) |r| {
            if (r.header("X-Correlation-ID")) |cid| {
                try req.header("X-Correlation-ID", cid);
            }
        }

        // Propagate the active OpenTelemetry trace with W3C traceparent to continue
        // the server span across the outbound call. It does nothing when OTEL is disabled.
        if (ctx.span()) |active| {
            var tp_buf: [55]u8 = undefined;
            const tp = otel.formatTraceparent(&tp_buf, otel.spanContextFromActive(ctx.allocator, active));
            try req.header("traceparent", tp);
        }

        // Propagate inbound W3C Baggage to the downstream call so cross-service
        // context (tenant, user, feature flags) survives the hop. Handlers can
        // mutate `ctx.baggage` before the call; serialize the current members and
        // drop the update if it exceeds the scratch buffer.
        if (ctx.baggage) |b| {
            if (b.count() > 0) {
                var bg_buf: [2048]u8 = undefined;
                if (b.format(&bg_buf)) |bg| {
                    try req.header("baggage", bg);
                }
            }
        }

        try applyRequestMaps(&req, queryParams, headers);

        if (payload) |body| {
            req.body(body);
        }

        // Downstream rate limiter: fail fast if the per-service window is exhausted.
        if (self.limiter) |*rl| {
            rl.before() catch return ClientError.RateLimited;
        }

        // Attach outbound auth: API key, basic auth, or OAuth bearer token.
        self.applyAuth(ctx, &req) catch |e| return switch (e) {
            error.OAuthTokenFetchFailed => ClientError.OAuthTokenFetchFailed,
            else => e,
        };

        const start = utils.nowMonotonic();

        const response_result = if (self.timeout_ms) |ms|
            getResponseWithDeadline(&req, self.container.io, ms)
        else
            req.getResponse(.{});

        res = response_result catch |e| {
            // A stale idle keep-alive socket can reset on the first write after a
            // quiet period. It is a connection blip, not an upstream fault:
            // reconnect once and retry without counting a failure.
            if (isConnectionError(e) and conn_retry < 1) {
                conn_retry += 1;
                // The dead socket is still in the client pool. `req.deinit()`
                // evicts it, so the next `allocRequest` on `self.client` opens a
                // fresh connection instead of reusing the reset one.
                if (req_owned) {
                    req.deinit();
                    req_owned = false;
                }
                continue;
            }
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            if (attempt < max_attempts) {
                attempt += 1;
                const backoff = self.retryBackoffMs(attempt);
                std.Io.sleep(self.container.io, std.Io.Duration.fromMilliseconds(backoff), .awake) catch {};
                continue;
            }
            return e;
        };

        elapsed = utils.elapsedMs(start);
        elapsed_s = utils.elapsedSeconds(start);

        switch (res.status) {
            404 => {
                // The downstream responded, so the circuit is healthy and closes.
                // A 404 is a business error, not an outage. Without this, a terminal
                // 404 leaves the half-open trial unresolved and pins the breaker.
                if (self.breaker) |*b| {
                    b.recordSuccess();
                }
                return ClientError.EntityNotFound;
            },
            429 => {
                // 429 is a backpressure signal, not an outage. Retry and honor
                // `Retry-After` to pace to the upstream request instead of hammering.
                if (attempt < max_attempts) {
                    attempt += 1;
                    const backoff = self.retryDelayMs(attempt, res);
                    std.Io.sleep(self.container.io, std.Io.Duration.fromMilliseconds(backoff), .awake) catch {};
                    continue;
                }
                if (self.breaker) |*b| {
                    b.recordFailure();
                }
                return ClientError.ServiceNotReachable;
            },
            500...600 => {
                if (attempt < max_attempts) {
                    attempt += 1;
                    const backoff = self.retryDelayMs(attempt, res);
                    std.Io.sleep(self.container.io, std.Io.Duration.fromMilliseconds(backoff), .awake) catch {};
                    continue;
                }
                // One failure per logical request, not one per retry attempt.
                if (self.breaker) |*b| {
                    b.recordFailure();
                }
                return ClientError.ServiceNotReachable;
            },
            else => {
                if (self.breaker) |*b| {
                    b.recordSuccess();
                }
            },
        }

        // An OAuth token can expire mid-flight: force a refresh and replay once.
        // This is an auth-refresh event, not an upstream fault, so it must not
        // count against the circuit breaker.
        if (res.status == 401 and self.auth != null and self.auth.?.mode == .oauth and !replayed) {
            replayed = true;
            // Clear the cached token under the OAuth mutex so concurrent requests
            // in `ensureOAuthToken` cannot dereference a token we are about to free
            // (use-after-free).
            self.oauth_mutex.lockUncancelable(self.container.io);
            if (self.oauth_token) |old| {
                self.container.allocator.free(old);
            }
            self.oauth_token = null;
            self.oauth_mutex.unlock(self.container.io);
            const backoff = self.retryBackoffMs(attempt + 1);
            std.Io.sleep(self.container.io, std.Io.Duration.fromMilliseconds(backoff), .awake) catch {};
            continue;
        }

        break;
    }

    const responseTraceID = res.header("X-Correlation-ID");
    // `traceID` is either the response header slice `_id` (owned by the response;
    // `res.deinit` frees it, so do not free it here) or a buffer from
    // `getResponseTraceIDBuffer` (which this function frees). Never free
    // `&traceID`; it is a stack-local slice header, so that corrupts the heap.
    var free_trace: bool = false;
    var traceID: []const u8 = undefined;
    if (responseTraceID) |_id| {
        traceID = _id;
    } else {
        traceID = try self.getResponseTraceIDBuffer(ctx.allocator);
        free_trace = true;
    }
    defer if (free_trace) ctx.allocator.free(traceID);

    // Read the body once for parsing and failure logs. Default `res.json` options
    // reject unknown fields and return only a bare `MissingField` or `UnknownField`
    // with no body context. Keycloak's JWKS response, for example, carries `x5c`
    // and `x5t` fields that a caller struct does not declare. Parse with
    // `ignore_unknown_fields` and return `ResponseParseFailed` with a body log.
    var body_sb = res.allocBody(ctx.allocator, .{ .max_size = 16 * 1024 * 1024 }) catch {
        return ClientError.ResponseParseFailed;
    };
    defer body_sb.deinit();
    const body_slice = body_sb.string();

    const parsed = std.json.parseFromSlice(
        response,
        ctx.allocator,
        body_slice,
        .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
            .parse_numbers = true,
        },
    ) catch |e| {
        const cap = if (body_slice.len > 512) 512 else body_slice.len;
        const msg = std.fmt.allocPrint(
            ctx.allocator,
            "service {s} response parse failed ({s}): {s}",
            .{ self.name, @errorName(e), body_slice[0..cap] },
        ) catch "service response parse failed";
        ctx.err(msg);
        return ClientError.ResponseParseFailed;
    };

    // Return `parsed.value`; its slices point into the arena that
    // `std.json.parseFromSlice` built inside `parsed`. Do not deinit `parsed` here:
    // that frees the arena before the caller reads the value (use-after-free).
    // The arena lives in `ctx.allocator` and is reclaimed with the per-request
    // arena, so the value stays valid for the caller and does not leak past request.

    try self.metric(
        elapsed_s,
        @tagName(method),
        res.status,
        absoluteURL,
    );

    try self.log(
        ctx,
        traceID,
        elapsed,
        @tagName(method),
        res.status,
        absoluteURL,
    );

    return parsed.value;
}

fn applyAuth(self: *Self, ctx: *Context, req: *zul.http.Request) !void {
    if (self.auth == null) return;

    if (self.auth.?.mode == .oauth) {
        const token = try self.ensureOAuthToken();
        const value = try std.fmt.allocPrint(
            ctx.allocator,
            "Bearer {s}",
            .{token},
        );

        try req.header("authorization", value);

        return;
    }

    if (try OutboundAuth.buildHeader(self.auth.?, ctx.allocator)) |h| {
        try req.header(h.name, h.value);
    }
}

const OAuthFetchResult = struct {
    token: []const u8,
    expires_in: u64,
};

/// Fetch a fresh OAuth token from the IdP. This does not touch `oauth_token` and
/// does not take `oauth_mutex`; the caller handles caching and locking so the
/// mutex is never held across the network round-trip. On failure it returns an
/// error, and the caller decides whether to fall back to a stale cached token.
fn fetchOAuthToken(self: *Self) !OAuthFetchResult {
    const cfg = self.auth.?.oauth orelse return error.OAuthTokenFetchFailed;

    // The circuit breaker guards the token endpoint so a flapping IdP cannot pin
    // every outbound call in a retry storm. When open, the caller can fall back to
    // the last cached token (possibly stale) so in-flight requests can still try.
    if (self.oauth_breaker) |*b| {
        b.before() catch return error.OAuthTokenFetchFailed;
    }

    // Use a fresh HTTP client for each token fetch. std.http's pool can return a
    // dead idle socket without a liveness check, which would poison later fetches.
    // A per-call client always opens a live connection.
    var token_client = zul.http.Client.init(self.container.io, self.container.allocator);
    defer token_client.deinit();

    var body = std.array_list.Managed(u8).init(self.container.allocator);
    defer body.deinit();

    try body.appendSlice("grant_type=client_credentials");
    try body.appendSlice("&client_id=");
    try body.appendSlice(cfg.clientId);

    try body.appendSlice("&client_secret=");
    try body.appendSlice(cfg.clientSecret);

    if (cfg.scope) |s| {
        try body.appendSlice("&scope=");
        try body.appendSlice(s);
    }

    if (cfg.audience) |a| {
        try body.appendSlice("&audience=");
        try body.appendSlice(a);
    }

    var req: zul.http.Request = undefined;
    var req_owned = false;
    defer if (req_owned) req.deinit();

    var res: zul.http.Response = undefined;
    var token_conn_retry: u8 = 0;

    while (true) {
        if (req_owned) {
            req.deinit();
        }
        req_owned = false;
        req = try token_client.allocRequest(
            self.container.allocator,
            cfg.tokenUrl,
        );
        req_owned = true;

        req.method = std.http.Method.POST;
        try req.header("content-type", "application/x-www-form-urlencoded");
        req.body(body.items);

        res = req.getResponse(.{}) catch |e| {
            // A stale idle socket can reset after a quiet period: reconnect once and
            // retry without counting a breaker failure (not an IdP fault).
            if (isConnectionError(e) and token_conn_retry < 1) {
                token_conn_retry += 1;
                // Drop the poisoned client and open a fresh one so the retry gets a
                // live connection instead of the same reset socket.
                if (req_owned) {
                    req.deinit();
                    req_owned = false;
                }
                token_client.deinit();
                token_client = zul.http.Client.init(self.container.io, self.container.allocator);
                continue;
            }
            if (self.oauth_breaker) |*b| {
                b.recordFailure();
            }
            return error.OAuthTokenFetchFailed;
        };
        break;
    }

    if (res.status < 200 or res.status > 299) {
        if (self.oauth_breaker) |*b| {
            b.recordFailure();
        }
        const dbg = res.allocBody(
            self.container.allocator,
            .{ .max_size = 16 * 1024 * 1024 },
        ) catch null;

        if (dbg) |*b2| {
            const slice = b2.string();
            const cap = if (slice.len > 512) 512 else slice.len;
            const msg = std.fmt.allocPrint(
                self.container.allocator,
                "oauth token fetch failed: status {d} body: {s}",
                .{ res.status, slice[0..cap] },
            ) catch "oauth token fetch failed";
            self.container.log.Err(self.container.allocator, msg);
            b2.deinit();
        } else {
            const msg = std.fmt.allocPrint(
                self.container.allocator,
                "oauth token fetch failed: status {d}",
                .{res.status},
            ) catch "oauth token fetch failed";
            self.container.log.Err(self.container.allocator, msg);
        }

        return error.OAuthTokenFetchFailed;
    }

    if (self.oauth_breaker) |*b| {
        b.recordSuccess();
    }

    const parsed = res.json(
        TokenResponse,
        self.container.allocator,
        .{
            .ignore_unknown_fields = true,
            .parse_numbers = true,
        },
    ) catch {
        // The response did not parse as a token (for example, an `{"error":...}`
        // body or a missing `access_token`). Treat it as a fetch failure so the
        // caller gets a meaningful client error, not internal `MissingField`.
        if (self.oauth_breaker) |*b| {
            b.recordFailure();
        }
        return error.OAuthTokenFetchFailed;
    };
    defer parsed.deinit();

    const token = parsed.value.access_token;
    const expires_in = parsed.value.expires_in orelse 3600;
    const owned = try self.container.allocator.dupe(u8, token);
    return .{ .token = owned, .expires_in = expires_in };
}

/// Resolve a valid OAuth bearer token, cached until shortly before expiry.
/// Uses double-checked locking: the fast path reads a valid cache under the
/// mutex and returns without I/O; the slow path fetches the token without the
/// mutex so concurrent calls do not block on the IdP round-trip. Prefer a newer
/// token produced by a concurrent refresh over the one just fetched.
fn ensureOAuthToken(self: *Self) ![]const u8 {
    // Fast path: return a still-valid cached token. Hold the mutex only long
    // enough to read the cache, never across the network.
    {
        self.oauth_mutex.lockUncancelable(self.container.io);
        const now = utils.nowMonotonic().nanoseconds;
        if (self.oauth_token) |token| {
            // oauth_expires_at includes a 5s skew so this refreshes slightly early.
            if (now < self.oauth_expires_at) {
                self.oauth_mutex.unlock(self.container.io);
                return token;
            }
        }
        self.oauth_mutex.unlock(self.container.io);
    }

    const fetched = self.fetchOAuthToken() catch |e| {
        // Refresh failed: a concurrent refresh may have a valid token, or a stale
        // one is worth reusing. Re-check under the lock.
        self.oauth_mutex.lockUncancelable(self.container.io);
        defer self.oauth_mutex.unlock(self.container.io);
        if (self.oauth_token) |token| {
            const now2 = utils.nowMonotonic().nanoseconds;
            if (now2 < self.oauth_expires_at) return token;
        }
        return e;
    };

    self.oauth_mutex.lockUncancelable(self.container.io);
    defer self.oauth_mutex.unlock(self.container.io);
    const now3 = utils.nowMonotonic().nanoseconds;
    // Prefer a newer token from a concurrent refresh. Free our fetched token to
    // avoid a leak or a use-after-free of the newer token.
    if (self.oauth_token) |existing| {
        if (now3 < self.oauth_expires_at) {
            self.container.allocator.free(fetched.token);
            return existing;
        }
    }
    if (self.oauth_token) |old| {
        self.container.allocator.free(old);
    }
    self.oauth_token = fetched.token;
    self.oauth_expires_at = now3 +
        (@as(i128, fetched.expires_in) * 1_000_000_000) - (5_000 * 1_000_000);
    return fetched.token;
}

fn getResponseTraceIDBuffer(_: *Self, allocator: std.mem.Allocator) ![]const u8 {
    return try std.fmt.allocPrint(allocator, "{s:>36}", .{" "});
}

// The downstream rate-limiter test moved to client_test.zig because this source
// is above the 500-line test-split threshold. See src/tests.zig for registration.

test "client: isConnectionError classifies transient socket resets" {
    // A stale idle keep-alive socket surfaces as these errors on the first write
    // or read after a quiet period. Retry them; do not count upstream faults.
    try std.testing.expect(isConnectionError(error.WriteFailed));
    try std.testing.expect(isConnectionError(error.UnexpectedEof));
    try std.testing.expect(isConnectionError(error.ConnectionResetByPeer));

    // Real upstream problems (timeout, DNS) must not be swallowed as retries.
    try std.testing.expect(!isConnectionError(error.OutOfMemory));
}

test "client: getResponseWithDeadline times out a stalled downstream" {
    const FakeServer = @import("../datasource/fakeserver.zig").FakeServer;
    const std_io = @import("../utils.zig").io;

    var fs = try FakeServer.start(.{
        .body = "too late",
        .delay_ms = 2000,
    });
    defer fs.stop();

    var client = zul.http.Client.init(std_io, std.testing.allocator);
    defer client.deinit();

    const url = try std.fmt.allocPrint(
        std.testing.allocator,
        "http://127.0.0.1:{d}/slow",
        .{fs.port},
    );
    defer std.testing.allocator.free(url);

    var req = try client.allocRequest(std.testing.allocator, url);
    defer req.deinit();

    // The fake server stalls far past the deadline. The helper must reject the
    // response with RequestTimeout regardless of which Select task wins.
    const result = getResponseWithDeadline(&req, std_io, 50);
    try std.testing.expectError(error.RequestTimeout, result);
}

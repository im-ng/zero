const std = @import("std");
const httpz = @import("httpz");
const root = @import("../zero.zig");
const utils = root.utils;
const constants = root.constants;
const rediz = root.rediz;

pub const rateLimiter = @This();

pub const KeyMode = enum {
    ip,
    header,
};

/// Where the counter lives. `.memory` uses a per-process hashmap with no shared
/// state. `.redis` uses a shared Redis key, so all replicas and processes share
/// the limit.
pub const Store = enum {
    memory,
    redis,
};

pub const Config = struct {
    allocator: std.mem.Allocator,
    enabled: bool = false,
    limit: u64 = constants.DEFAULT_RATE_LIMIT_MAX,
    window_ms: i64 = constants.DEFAULT_RATE_LIMIT_WINDOW_MS,
    key_mode: KeyMode = .ip,
    header_name: []const u8 = "X-Forwarded-For",
    /// When `key_mode == .header`, trust the `X-Forwarded-For` header only if
    /// the immediate peer is one of these proxy IPs. Otherwise a client can spoof
    /// the header and dodge the limit. Empty means never trust the header; fall
    /// back to the peer address.
    trusted_proxies: []const []const u8 = &[0][]const u8{},
    /// When true, Redis errors and map-capacity exhaustion reject the request
    /// instead of failing open. Default false: a limiter or store outage must not
    /// take down the service, so fail-open is the availability-safe default.
    fail_closed: bool = false,
    /// Backing store for the counter. Defaults to the in-process map.
    store: Store = .memory,
    /// Borrowed Redis client, used only when `store == .redis`. `container.redis`
    /// owns the connection and outlives the limiter.
    redis: ?rediz.Client = null,
    /// Shared Redis socket and lock. When `store == .redis`, INCR and PEXPIRE
    /// run under `rdz.mu` so they cannot interleave with KV or health commands on
    /// the single shared socket.
    rdz: ?*root.rdz = null,
};

const Window = struct {
    count: u64,
    reset_at: i128,
};

const max_entries = 1_000_000;

allocator: std.mem.Allocator,
enabled: bool,
limit: u64,
window_ns: i128,
key_mode: KeyMode,
header_name: []const u8,
trusted_proxies: []const []const u8,
fail_closed: bool,
store: Store,
redis: ?rediz.Client,
rdz: ?*root.rdz,
mu: std.Io.Mutex,
buckets: std.AutoHashMap(u64, Window),

pub fn init(c: Config) !rateLimiter {
    return .{
        .allocator = c.allocator,
        .enabled = c.enabled,
        .limit = c.limit,
        .window_ns = @as(i128, c.window_ms) * 1_000_000,
        .key_mode = c.key_mode,
        .header_name = c.header_name,
        .trusted_proxies = c.trusted_proxies,
        .fail_closed = c.fail_closed,
        .store = c.store,
        .redis = c.redis,
        .rdz = c.rdz,
        .mu = .init,
        .buckets = std.AutoHashMap(u64, Window).init(c.allocator),
    };
}

/// httpz calls this from `Server.deinit()` for every registered middleware. The
/// bucket map grows on the request path with the app allocator. Without this
/// hook, its buckets survive shutdown and show up as leaks.
pub fn deinit(self: *rateLimiter) void {
    self.buckets.deinit();
}

pub fn execute(self: *rateLimiter, req: *httpz.Request, res: *httpz.Response, executor: anytype) !void {
    if (!self.enabled) {
        return executor.next();
    }

    if (std.mem.startsWith(u8, req.url.path, "/.well-known")) {
        return executor.next();
    }

    // Distributed path: shared Redis counter keyed by the same identity hash.
    // A Lua EVAL would be atomic, but INCR and PEXPIRE on the first hit enforce a
    // fixed window across replicas. The expiry race only lets the counter persist
    // a little past the window, so requests are still rate-limited.
    if (self.store == .redis) {
        if (self.redis == null or self.rdz == null) return executor.next();
        const kh = self.keyFor(req) orelse return executor.next();
        var key_buf: [32]u8 = undefined;
        const redis_key = std.fmt.bufPrint(&key_buf, "rl:{x}", .{kh}) catch return executor.next();
        const win_ms = @as(i64, @intCast(@divTrunc(self.window_ns, 1_000_000)));
        const Decision = enum { next, reject };
        var decision: Decision = .next;
        // A conservative Retry-After for the fixed window. The memory store
        // computes the exact remaining time; Redis avoids a second round trip
        // and reports the full window.
        const retry_after: i64 = @max(1, @divFloor(win_ms + 999, 1000));

        // INCR and PEXPIRE are one critical section on the shared socket. Do
        // not hold the Redis mutex across `executor.next()`: the route handler
        // can use Redis KV or another Redis command and would deadlock on the
        // same non-reentrant mutex.
        {
            self.rdz.?.mu.lockUncancelable(utils.io);
            defer self.rdz.?.mu.unlock(utils.io);
            if (self.redis.?.send(i64, .{ "INCR", redis_key })) |count| {
                if (count == 1) {
                    self.redis.?.send(void, .{ "PEXPIRE", redis_key, win_ms }) catch {
                        // A key without an expiry stays above the limit forever.
                        // Remove it so the next request starts a fresh window. The
                        // delete is best-effort; the request policy below decides
                        // whether a Redis failure fails open or closes.
                        self.redis.?.send(void, .{ "DEL", redis_key }) catch {};
                        if (self.fail_closed) {
                            decision = .reject;
                        }
                    };
                }
                if (decision == .next and count > self.limit) {
                    decision = .reject;
                }
            } else |_| {
                // Redis is unreachable. By default, fail open so a Redis outage
                // does not take down the service. `fail_closed` reverses this.
                if (self.fail_closed) {
                    decision = .reject;
                }
            }
        }

        if (decision == .reject) {
            reject(res);
            try setRetryAfter(req.arena, res, retry_after);
            return;
        }
        return executor.next();
    }

    const key = self.keyFor(req) orelse return executor.next();
    const now = utils.nowMonotonic().nanoseconds;
    const Decision = enum { next, reject };
    var decision: Decision = .next;
    var retry_after: i64 = 1;

    {
        self.mu.lockUncancelable(utils.io);
        // The defer guarantees the mutex is released on every path, including
        // an allocation error while evicting expired buckets.
        defer self.mu.unlock(utils.io);

        if (self.buckets.count() >= max_entries) {
            // The map is at capacity. Evict expired windows first. Otherwise a
            // long-lived server fills the map with stale keys and stops limiting
            // new ones.
            var expired: std.ArrayList(u64) = .empty;
            defer expired.deinit(self.allocator);
            var sweep = self.buckets.iterator();
            while (sweep.next()) |e| {
                if ((now - e.value_ptr.*.reset_at) >= self.window_ns) {
                    try expired.append(self.allocator, e.key_ptr.*);
                }
            }
            for (expired.items) |k| {
                _ = self.buckets.remove(k);
            }
        }

        if (self.buckets.count() >= max_entries) {
            // Still at capacity. Fail open by default for availability;
            // `fail_closed` rejects so an overflowing map cannot be bypassed.
            if (self.fail_closed) {
                decision = .reject;
            }
        } else if (self.buckets.getOrPut(key)) |gop| {
            if (!gop.found_existing or (now - gop.value_ptr.*.reset_at) >= self.window_ns) {
                gop.value_ptr.* = .{ .count = 0, .reset_at = now };
            }
            gop.value_ptr.*.count += 1;
            // Seconds remaining in the window, for the Retry-After header. The
            // window resets at `reset_at + window_ns`. The old code used
            // `reset_at - now`, which is <= 0 and always reported 1s.
            const remaining_ns: i128 = (gop.value_ptr.*.reset_at + self.window_ns) - now;
            retry_after = @intCast(@max(1, @divTrunc(remaining_ns + 999_999_999, 1_000_000_000)));
            if (gop.value_ptr.*.count > self.limit) {
                decision = .reject;
            }
        } else |_| {
            if (self.fail_closed) {
                decision = .reject;
            }
        }
    }

    if (decision == .reject) {
        reject(res);
        try setRetryAfter(req.arena, res, retry_after);
        return;
    }

    return executor.next();
}

/// Respond 429 with a plain body. The `Retry-After` header is added separately.
fn reject(res: *httpz.Response) void {
    res.setStatus(std.http.Status.too_many_requests);
    res.content_type = .TEXT;
    res.body = "rate limit exceeded";
}

fn setRetryAfter(allocator: std.mem.Allocator, res: *httpz.Response, seconds: i64) !void {
    // Allocate the value in the request arena. `httpz.Response.header` stores the
    // slice by reference without copying, so a stack buffer would dangle after
    // this function returns, before the header is serialized.
    const s = try std.fmt.allocPrint(allocator, "{d}", .{seconds});
    res.header("Retry-After", s);
}

fn keyFor(self: *const rateLimiter, req: *httpz.Request) ?u64 {
    if (self.key_mode == .header and self.isTrustedPeer(req)) {
        if (req.header(self.header_name)) |h| {
            // Use the original client IP: the leftmost entry of the chain, not
            // the proxy that appended its own. Trim whitespace around commas.
            var it = std.mem.splitScalar(u8, h, ',');
            const first = it.first();
            const trimmed = std.mem.trim(u8, first, " ");
            if (trimmed.len > 0) {
                return std.hash.XxHash3.hash(0, trimmed);
            }
        }
    }

    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{}", .{req.address}) catch return null;

    return std.hash.XxHash3.hash(0, s);
}

/// True when the immediate peer is a configured trusted proxy, so its forwarded
/// headers can be trusted. Otherwise `X-Forwarded-For` is client-controlled and
/// can be spoofed.
fn isTrustedPeer(self: *const rateLimiter, req: *httpz.Request) bool {
    if (self.trusted_proxies.len == 0) return false;
    var buf: [64]u8 = undefined;
    const full = std.fmt.bufPrint(&buf, "{}", .{req.address}) catch return false;
    // Strip the trailing ":port" and any IPv6 brackets to compare only the IP.
    const ip = if (std.mem.lastIndexOfScalar(u8, full, ':')) |i| full[0..i] else full;
    const bare = if (ip.len >= 2 and ip[0] == '[')
        ip[1..(if (ip[ip.len - 1] == ']') ip.len - 1 else ip.len)]
    else
        ip;
    for (self.trusted_proxies) |tp| {
        if (std.mem.eql(u8, bare, tp)) return true;
    }
    return false;
}

test "rateLimiter: memory limit rejects with Retry-After after the window" {
    const t = httpz.testing;
    var testing = t.init(.{});
    defer testing.deinit();

    var rl = try rateLimiter.init(.{
        .allocator = testing.arena,
        .enabled = true,
        .limit = 1,
        .window_ms = 1000,
    });
    defer rl.deinit();

    var calls: usize = 0;
    const Exec = struct {
        calls: *usize,
        fn next(self: @This()) !void {
            self.calls.* += 1;
        }
    };

    try rl.execute(testing.req, testing.res, Exec{ .calls = &calls });
    try std.testing.expectEqual(@as(usize, 1), calls);

    try rl.execute(testing.req, testing.res, Exec{ .calls = &calls });
    try std.testing.expectEqual(@as(usize, 1), calls);
    try testing.expectStatusCode(.too_many_requests);
    try testing.expectHeader("Retry-After", "1");
}

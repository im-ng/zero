const std = @import("std");
const root = @import("../zero.zig");
const utils = root.utils;

/// In-process KV store with no external dependencies. It is safe for `zig test`
/// because it uses no I/O. Keys and values are copied into the store's allocator.
/// `expire` uses a monotonic deadline in milliseconds.
pub const KVMemory = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap([]const u8),
    exp: std.StringHashMap(i128),
    mu: std.Io.Mutex,
    // Cap the collection so unique keys cannot grow it without bound. 0 means
    // unlimited; production callers should set a value.
    max_entries: usize = 100_000,

    pub fn create(allocator: std.mem.Allocator) !*KVMemory {
        const m = try allocator.create(KVMemory);
        m.* = .{
            .allocator = allocator,
            .map = std.StringHashMap([]const u8).init(allocator),
            .exp = std.StringHashMap(i128).init(allocator),
            .mu = .init,
        };
        return m;
    }

    pub fn get(self: *KVMemory, ctx: *root.Context, key: []const u8) !?[]const u8 {
        self.mu.lockUncancelable(utils.io);
        const v = self.map.get(key);
        const e = self.exp.get(key) orelse 0;
        const expired = e != 0 and utils.nowMonotonic().nanoseconds >= e;
        if (v == null or expired) {
            // Evict on read so expired keys and values cannot accumulate. A cache
            // that never reclaims memory leaks.
            if (self.map.fetchRemove(key)) |removed| {
                self.allocator.free(removed.key);
                self.allocator.free(removed.value);
            }
            if (self.exp.fetchRemove(key)) |removed| {
                self.allocator.free(removed.key);
            }
            self.mu.unlock(utils.io);
            return null;
        }
        const duped = try ctx.allocator.dupe(u8, v.?);
        self.mu.unlock(utils.io);
        return duped;
    }

    pub fn set(self: *KVMemory, _: *root.Context, key: []const u8, value: []const u8) !void {
        self.mu.lockUncancelable(utils.io);
        // Free the old duped key and value on overwrite to avoid a leak.
        if (self.map.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        const k = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(k);
        const v = try self.allocator.dupe(u8, value);
        self.map.put(k, v) catch {
            self.allocator.free(v);
            self.mu.unlock(utils.io);
            return error.OutOfMemory;
        };
        // The `exp` map keeps its own key copy so the indexes free independently.
        const ek = try self.allocator.dupe(u8, key);
        if (self.exp.fetchRemove(key)) |old_exp| {
            self.allocator.free(old_exp.key);
        }
        self.exp.put(ek, 0) catch {
            self.allocator.free(ek);
        };
        // Enforce the cap while the lock is held; the hashmap is not safe to
        // mutate during a concurrent read.
        self.enforceCap();
        self.mu.unlock(utils.io);
    }

    /// Evict entries while `max_entries` is exceeded and free both keys and the
    /// value. `set` calls this while it holds the lock; `enforceCap` only shrinks
    /// the map, so concurrent reads are safe and can see one extra entry briefly.
    fn enforceCap(self: *KVMemory) void {
        if (self.max_entries == 0) return;
        while (self.map.count() > self.max_entries) {
            var it = self.map.iterator();
            const kv = it.next() orelse return;
            const k = kv.key_ptr.*;
            if (self.exp.fetchRemove(k)) |e| self.allocator.free(e.key);
            self.allocator.free(k);
            self.allocator.free(kv.value_ptr.*);
        }
    }

    pub fn delete(self: *KVMemory, _: *root.Context, key: []const u8) !void {
        self.mu.lockUncancelable(utils.io);
        if (self.map.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value);
        }
        // `exp` owns its key copy; free it too so neither index leaks.
        if (self.exp.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
        }
        self.mu.unlock(utils.io);
    }

    pub fn exists(self: *KVMemory, _: *root.Context, key: []const u8) !bool {
        self.mu.lockUncancelable(utils.io);
        const v = self.map.get(key);
        const e = self.exp.get(key) orelse 0;
        const expired = e != 0 and utils.nowMonotonic().nanoseconds >= e;
        if (v == null or expired) {
            // Mirror `get`: reclaim expired entries on read so they cannot leak.
            if (self.map.fetchRemove(key)) |removed| {
                self.allocator.free(removed.key);
                self.allocator.free(removed.value);
            }
            if (self.exp.fetchRemove(key)) |removed| {
                self.allocator.free(removed.key);
            }
            self.mu.unlock(utils.io);
            return false;
        }
        self.mu.unlock(utils.io);
        return true;
    }

    pub fn expire(self: *KVMemory, _: *root.Context, key: []const u8, ms: i64) !void {
        self.mu.lockUncancelable(utils.io);
        // Dupe the key into the store allocator. The caller's `key` can point
        // into a request arena that is freed after this call, so storing it raw
        // would leave `exp` with a dangling pointer (use-after-free).
        const k = try self.allocator.dupe(u8, key);
        if (self.exp.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
        }
        self.exp.put(k, utils.nowMonotonic().nanoseconds + @as(i128, ms) * 1_000_000) catch {
            self.allocator.free(k);
        };
        self.mu.unlock(utils.io);
    }

    /// Free every stored value, both indexes, and the wrapper struct.
    pub fn deinit(self: *KVMemory) void {
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.map.deinit();
        // `set` stores a separate duped key in `exp` so the indexes free
        // independently. Free those keys too or every entry leaks at teardown.
        var exp_it = self.exp.iterator();
        while (exp_it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
        }
        self.exp.deinit();
        self.allocator.destroy(self);
    }
};

test "KVMemory get/set/delete/exists/expire" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    const allocator = gpa.allocator();
    defer _ = gpa.deinit();

    const store = try KVMemory.create(allocator);
    defer store.deinit();
    var ctx: root.Context = .{ .allocator = allocator };

    try store.set(&ctx, "a", "1");
    const v = (try store.get(&ctx, "a")).?;
    defer allocator.free(v);
    try std.testing.expectEqualSlices(u8, "1", v);

    try std.testing.expect(try store.exists(&ctx, "a"));
    try std.testing.expect(!try store.exists(&ctx, "missing"));

    try store.delete(&ctx, "a");
    try std.testing.expect(!try store.exists(&ctx, "a"));
    try std.testing.expect((try store.get(&ctx, "a")) == null);

    try store.set(&ctx, "t", "x");
    try store.expire(&ctx, "t", 1);
    // Zig 0.16 removed std.Thread.sleep. Busy-wait on the monotonic clock until
    // the 1ms TTL elapses so the expiry branch below runs.
    const ttl_deadline = utils.nowMonotonic().nanoseconds + std.time.ns_per_ms * 5;
    while (utils.nowMonotonic().nanoseconds < ttl_deadline) {}
    try std.testing.expect((try store.get(&ctx, "t")) == null);
}

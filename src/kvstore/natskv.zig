const std = @import("std");
const root = @import("../zero.zig");
const natslib = root.natslib;
const utils = root.utils;

/// NATS JetStream KV-backed store. It needs a JetStream-enabled NATS connection
/// (`container.Nats` with `js` initialized). The bucket is created on registration.
pub const KVNats = struct {
    kv: natslib.jetstream.KeyValue,

    /// Frees the wrapper. `kv` is borrowed from `container.Nats` and destroyed
    /// separately.
    pub fn deinit(self: *KVNats, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }

    pub fn get(self: *KVNats, ctx: *root.Context, key: []const u8) !?[]const u8 {
        const entry = try self.kv.get(key);
        if (entry) |e| {
            var owned = e;
            defer owned.deinit();
            // NATS KV keeps a delete/purge marker as the latest entry.
            if (owned.operation != .put) return null;
            return try ctx.allocator.dupe(u8, owned.value);
        }
        return null;
    }

    pub fn set(self: *KVNats, _: *root.Context, key: []const u8, value: []const u8) !void {
        _ = try self.kv.put(key, value);
    }

    pub fn delete(self: *KVNats, _: *root.Context, key: []const u8) !void {
        _ = try self.kv.delete(key);
    }

    pub fn exists(self: *KVNats, _: *root.Context, key: []const u8) !bool {
        const entry = try self.kv.get(key);
        if (entry) |e| {
            var owned = e;
            defer owned.deinit();
            return owned.operation == .put;
        }
        return false;
    }

    pub fn expire(_: *KVNats, _: *root.Context, _: []const u8, _: i64) !void {
        // JetStream KV supports bucket-level TTL only; the protocol has no
        // per-key expiry, so return an error instead of a silent no-op.
        return error.Unsupported;
    }
};

const std = @import("std");
const root = @import("../zero.zig");

/// Unified inbound message. A tagged union over per-backend message types so
/// subscribe hooks can read the payload whatever the backend.
pub const Message = union(enum) {
    mqtt: *root.mqMessage,
    kafka: *root.kafkaMessage,
    nats: *root.natsMessage,
    redis: *root.redisMessage,
    sqs: *root.sqsMessage,
    gcp: *root.gcpMessage,
};

/// Unified pub/sub interface (type-erased VTable).
/// Wraps any configured backend (MQTT, Kafka, NATS) behind a stable
/// function-pointer table. Handler code calls `ctx.PubSub.publish(...)` or
/// `ctx.PubSub.subscribe(...)` without knowing the backend.
pub const Interface = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    /// Set when a backend has a native dead-letter mechanism (SQS redrive
    /// policy, GCP dead-letter subscriptions). Then `dispatch.runHook` skips
    /// the app-level DLQ republish. That republish posts to `<subject>.dlq`,
    /// which re-enters the same queue on a single-queue SQS client and loops
    /// forever.
    native_dlq: bool = false,

    pub const VTable = struct {
        /// Publishes `payload` to `subject`. The optional `key` is the partition
        /// key: Kafka keeps related messages on the same partition. Backends
        /// without partitioning ignore it.
        publish: *const fn (*anyopaque, []const u8, []const u8, ?[]const u8) anyerror!void,
        subscribe: *const fn (*anyopaque, []const u8, *const fn (*root.Context) anyerror!void) anyerror!void,
    };

    /// Builds a handle for an app with no pub/sub backend. `ctx.PubSub` holds
    /// it so handler code calls `publish` and `subscribe` unconditionally. Both
    /// return `error.PubSubNotConfigured`, and code never dereferences `ptr`.
    pub fn unconfigured() Interface {
        return .{ .ptr = undefined, .vtable = &unconfigured_vtable };
    }

    const unconfigured_vtable = VTable{
        .publish = unconfiguredPublish,
        .subscribe = unconfiguredSubscribe,
    };

    fn unconfiguredPublish(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: ?[]const u8,
    ) anyerror!void {
        return error.PubSubNotConfigured;
    }

    fn unconfiguredSubscribe(
        _: *anyopaque,
        _: []const u8,
        _: *const fn (*root.Context) anyerror!void,
    ) anyerror!void {
        return error.PubSubNotConfigured;
    }

    /// Publishes without a partition key.
    pub fn publish(self: Interface, subject: []const u8, payload: []const u8) !void {
        return self.vtable.publish(self.ptr, subject, payload, null);
    }

    /// Publishes with a partition key. Kafka routes messages with the same key
    /// to the same partition and preserves order. Other backends ignore the key.
    pub fn publishWithKey(
        self: Interface,
        subject: []const u8,
        payload: []const u8,
        key: ?[]const u8,
    ) !void {
        return self.vtable.publish(self.ptr, subject, payload, key);
    }

    /// Bounded retry policy for outbound publishes. On a transient failure, it
    /// retries up to `attempts` times and sleeps `backoff_ms` between tries.
    /// `attempts == 1` (the default) is equivalent to `publish`. The caller's
    /// `io` is required so backoff can suspend the task.
    pub const RetryOptions = struct {
        attempts: usize = 1,
        backoff_ms: u64 = 0,
    };

    pub fn publishRetrying(
        self: Interface,
        io: std.Io,
        subject: []const u8,
        payload: []const u8,
        opts: RetryOptions,
    ) !void {
        // Zero attempts used to skip the loop body and report success without
        // publishing. Reject an empty retry policy instead of dropping messages.
        if (opts.attempts == 0) {
            return error.InvalidRetryAttempts;
        }
        var attempt: usize = 0;
        while (attempt < opts.attempts) : (attempt += 1) {
            self.vtable.publish(self.ptr, subject, payload, null) catch |err| {
                if (attempt + 1 < opts.attempts and opts.backoff_ms > 0) {
                    const backoff_ms: i64 = @intCast(opts.backoff_ms);
                    std.Io.sleep(
                        io,
                        std.Io.Duration.fromMilliseconds(backoff_ms),
                        .awake,
                    ) catch {};
                }
                if (attempt + 1 >= opts.attempts) return err;
                continue;
            };
            return;
        }
    }

    pub fn subscribe(self: Interface, subject: []const u8, hook: *const fn (*root.Context) anyerror!void) !void {
        return self.vtable.subscribe(self.ptr, subject, hook);
    }

    /// Alias for `subscribe`, matching the app-level `addPubSubSubscription`
    /// name.
    pub fn addSubscriber(self: Interface, subject: []const u8, hook: *const fn (*root.Context) anyerror!void) !void {
        return self.subscribe(subject, hook);
    }
};

test "publish forwards the partition key through the vtable" {
    const Recorder = struct {
        var key_seen: ?[]const u8 = null;
        var subject_seen: []const u8 = "";

        fn publish(
            ptr: *anyopaque,
            subject: []const u8,
            _: []const u8,
            key: ?[]const u8,
        ) anyerror!void {
            _ = ptr;
            subject_seen = subject;
            key_seen = key;
        }
        fn subscribe(_: *anyopaque, _: []const u8, _: *const fn (*root.Context) anyerror!void) anyerror!void {}
    };

    var state: u8 = 0;
    const vtable = Interface.VTable{ .publish = Recorder.publish, .subscribe = Recorder.subscribe };
    const iface = Interface{ .ptr = &state, .vtable = &vtable };

    try iface.publishWithKey("orders", "{}", "customer-42");
    try std.testing.expectEqualStrings("orders", Recorder.subject_seen);
    try std.testing.expectEqualStrings("customer-42", Recorder.key_seen.?);

    // The key-less publish path must still forward null.
    try iface.publish("orders", "{}");
    try std.testing.expect(Recorder.key_seen == null);
}

test "an unconfigured handle fails every call with PubSubNotConfigured" {
    // `ptr` is undefined on purpose: the unconfigured vtable must return before
    // it reads the backend.
    const ps = Interface.unconfigured();

    const Hook = struct {
        fn hook(_: *root.Context) anyerror!void {}
    };

    try std.testing.expectError(error.PubSubNotConfigured, ps.publish("orders", "{}"));
    try std.testing.expectError(error.PubSubNotConfigured, ps.publishWithKey("orders", "{}", "k"));
    try std.testing.expectError(error.PubSubNotConfigured, ps.subscribe("orders", Hook.hook));
}

test "publishRetrying rejects zero attempts instead of reporting success" {
    const ps = Interface.unconfigured();
    try std.testing.expectError(
        error.InvalidRetryAttempts,
        ps.publishRetrying(std.testing.io, "orders", "{}", .{ .attempts = 0, .backoff_ms = 0 }),
    );
}

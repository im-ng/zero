const std = @import("std");
const root = @import("../zero.zig");
const build_options = @import("build_options");
const constants = root.constants;

/// Outcome of dispatching one message to its subscriber hook(s). Backends use
/// it to decide whether to ACK or delete the message: delete only when
/// `handled`.
pub const DispatchStatus = enum {
    /// The hook succeeded, or the message moved to a DLQ.
    handled,
    /// The hook failed and no DLQ accepted it. Leave the message for native
    /// redelivery (the backend retry/DLQ policy).
    failed,
};

/// Run a subscribe hook for one inbound message. Deliver the message through
/// `context.message` and apply the same retry and dead-letter policy as the
/// Redis backend. Shared by HTTP-based backends (SQS, GCP Pub/Sub) so the
/// dispatch machinery lives in one place.
pub fn runHook(
    container: *root.container,
    hook: *const fn (*root.Context) anyerror!void,
    message: root.pubsubInterface.Message,
) DispatchStatus {
    const allocator = container.allocator;
    const ca = allocator.create(std.heap.ArenaAllocator) catch return .failed;
    ca.* = std.heap.ArenaAllocator.init(allocator);
    // `runHook` returns a non-error enum (`DispatchStatus`), so `errdefer` would
    // never fire on the success path and would leak the per-message arena. Use
    // `defer` to always release it.
    defer {
        ca.deinit();
        allocator.destroy(ca);
    }

    // Give the hook a valid non-socket response. An undefined
    // `*httpz.Response` is UB if the hook touches it. The per-message arena
    // backs it and frees it at the end of this function.
    const res = root.context.makeSyntheticResponse(ca.allocator()) catch return .failed;
    var ctx = root.Context.init(ca.allocator(), container, null, res) catch return .failed;
    defer ctx.cleanup();
    const context = &ctx;
    context.message = message;

    // Each backend message struct stores subject and payload under different
    // fields. Extract them explicitly so this compiles for every variant.
    const extracted = switch (message) {
        .sqs => |m| .{ m.subject, m.payload },
        .gcp => |m| .{ m.subject, m.payload },
        .nats => |m| .{ m.subject, m.payload },
        .redis => |m| .{ m.subject, m.payload },
        .mqtt => |m| .{ @as([]const u8, ""), m.payload orelse "" },
        .kafka => |m| if (comptime build_options.kafka) .{ @as([]const u8, ""), m.payload orelse "" } else unreachable,
    };
    const subject = extracted[0];
    const payload = extracted[1];

    var attempt: u32 = 0;
    const max_attempts: u32 = constants.DEFAULT_PUBSUB_MAX_ATTEMPTS;
    const backoff_ms: i64 = constants.DEFAULT_PUBSUB_BACKOFF_MS;
    while (attempt < max_attempts) : (attempt += 1) {
        hook(context) catch |err| {
            container.log.Any(allocator, err);
            if (attempt + 1 < max_attempts) {
                std.Io.sleep(container.io, std.Io.Duration.fromMilliseconds(backoff_ms), .awake) catch {};
                continue;
            }
            // Final failure. Native-DLQ backends (SQS, GCP) use their own
            // redrive policy. An app-level republish would re-enter the same
            // queue and loop. Leave the message for native redelivery.
            if (container.pubSub) |ps| {
                if (ps.native_dlq) {
                    container.metricz.dlq(.{ .topic = subject, .consumer = "dlq" }) catch {};
                    return .failed;
                }
            }
            const dlq = std.fmt.allocPrint(allocator, "{s}.dlq", .{subject}) catch return .failed;
            defer allocator.free(dlq);
            container.metricz.dlq(.{ .topic = subject, .consumer = "dlq" }) catch {};
            if (container.pubSub) |ps| {
                ps.publish(dlq, payload) catch |dlerr| {
                    container.log.Any(allocator, dlerr);
                    return .failed;
                };
            }
            return .handled;
        };
        break;
    }
    return .handled;
}

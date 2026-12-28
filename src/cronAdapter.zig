const std = @import("std");
const root = @import("zero.zig");
const external = @import("cronz");

// cronz keeps its Cronz type private. Infer it from the constructor so this
// adapter does not need the type to be re-exported.
const ExternalCronz = @typeInfo(
    @TypeOf(external.create_without_signals(undefined, undefined)),
).error_union.payload;

const Cronz = @This();
const Self = @This();

/// Set before a job hook runs. Consumers must treat it as read-only.
pub var current_job_name: ?[]const u8 = null;

const Slot = struct {
    name: []const u8,
    hook: *const fn (*root.Context) anyerror!void,
    container: *root.container,
    response: *root.httpz.Response,
};

scheduler: ExternalCronz = undefined,
container: *root.container = undefined,
slots: std.array_list.Managed(*Slot) = undefined,
response: *root.httpz.Response = undefined,

pub fn create(container: *root.container) !*Cronz {
    const c = try container.bootstrap.create(Cronz);
    errdefer container.bootstrap.destroy(c);

    c.container = container;
    c.slots = std.array_list.Managed(*Slot).init(container.bootstrap);
    // Jobs must never receive an undefined response. The bootstrap arena owns it.
    c.response = try root.context.makeSyntheticResponse(container.bootstrap);
    // zero owns SIGINT and SIGTERM shutdown in App.run, so cronz must not install
    // its own handlers over them.
    c.scheduler = try external.create_without_signals(container.allocator, container.io);

    return c;
}

pub fn addCron(
    self: *Self,
    schedule: []const u8,
    name: []const u8,
    hook: *const fn (*root.Context) anyerror!void,
) !void {
    const slot = try self.container.bootstrap.create(Slot);
    slot.* = .{
        .name = name,
        .hook = hook,
        .container = self.container,
        .response = self.response,
    };

    external.add_cron_job_with_context(
        self.scheduler,
        schedule,
        name,
        @ptrCast(slot),
        runHook,
    ) catch |err| {
        // A bad schedule or allocation failure must fail registration instead of
        // logging success for a job that will never run.
        self.container.log.any(err);
        return err;
    };

    try self.slots.append(slot);

    const msg = root.utils.combine(
        self.container.allocator,
        "{s} {s} cron job added for execution",
        .{ name, schedule },
    ) catch |err| {
        self.container.log.any(err);
        return;
    };
    defer self.container.allocator.free(msg);

    self.container.log.info(msg);
}

/// One trampoline serves every job. cronz passes each job's Slot as userdata,
/// so a hook receives a fresh Context with its own child arena.
fn runHook(userdata: ?*anyopaque) anyerror!void {
    const slot: *Slot = @ptrCast(@alignCast(userdata.?));
    const container = slot.container;

    current_job_name = slot.name;
    defer current_job_name = null;

    const start = root.utils.nowMonotonic();
    const max_attempts: u32 = root.constants.DEFAULT_PUBSUB_MAX_ATTEMPTS;
    const backoff_ms: i64 = root.constants.DEFAULT_PUBSUB_BACKOFF_MS;
    var attempt: u32 = 0;
    var ok = false;

    while (attempt < max_attempts) : (attempt += 1) {
        const ca = try container.allocator.create(std.heap.ArenaAllocator);
        defer {
            ca.deinit();
            container.allocator.destroy(ca);
        }
        ca.* = std.heap.ArenaAllocator.init(container.allocator);

        var ctx = root.Context.init(ca.allocator(), container, null, slot.response) catch |err| {
            container.log.any(err);
            continue;
        };
        defer ctx.cleanup();

        slot.hook(&ctx) catch |err| {
            container.log.any(err);
            if (attempt + 1 < max_attempts) {
                std.Io.sleep(container.io, std.Io.Duration.fromMilliseconds(backoff_ms), .awake) catch {};
                continue;
            }
            break;
        };
        ok = true;
        break;
    }

    if (!ok) {
        container.log.err("cron job failed after retries");
        // cronz logs the error too. Return it to suppress the cronz success line.
        return error.CronJobFailed;
    }

    const elapsed: f32 = root.utils.elapsedMs(start);
    const msg = root.utils.combine(
        container.allocator,
        "completed cron job: {s} in {d}ms",
        .{ slot.name, elapsed },
    ) catch |err| {
        container.log.any(err);
        return;
    };
    defer container.allocator.free(msg);
    container.log.info(msg);
}

pub fn stop(self: *Self) void {
    self.scheduler.stop();
}

pub fn destroy(self: *Self) void {
    // Stop, join and free the external scheduler and its jobs. The adapter, its
    // slots and the synthetic response live in the bootstrap arena.
    self.scheduler.destroy();
    self.slots.deinit();
}

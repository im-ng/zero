const std = @import("std");
const root = @import("../../zero.zig");
const constants = root.constants;
pub const Redis = @This();
const Self = @This();

const Context = root.Context;
const utils = root.utils;
const httpz = root.httpz;
const arena_t = std.heap.ArenaAllocator;
const Thread = std.Thread;
const Atomic = std.atomic.Value;

const Subscriber = struct {
    topic: []const u8,
    exec: *const fn (*root.Context) anyerror!void,
};

allocator: std.mem.Allocator = undefined,
container: *root.container = undefined,

// Request/response connection, used for PUBLISH.
stream: ?std.Io.net.Stream = null,
// Keep full reader and writer wrappers: `Stream.Reader` owns `control_buffer`,
// the stream copy, and state that its vtable finds with `@fieldParentPtr`.
// Storing only `.interface` copies the embedded `Io.Reader` out of the wrapper.
// The first read then derives the wrapper address from unrelated memory and
// panics during SUBSCRIBE. Keep the wrappers alive in this struct.
reader: ?std.Io.net.Stream.Reader = null,
writer: ?std.Io.net.Stream.Writer = null,

// Push connection, used for SUBSCRIBE.
sub_stream: ?std.Io.net.Stream = null,
sub_reader: ?std.Io.net.Stream.Reader = null,
sub_writer: ?std.Io.net.Stream.Writer = null,

rdbuf: [8192]u8 = undefined,
wbuf: [8192]u8 = undefined,
sub_rdbuf: [8192]u8 = undefined,
sub_wbuf: [8192]u8 = undefined,

subscriber: std.array_list.Managed(Subscriber) = undefined,
mu: std.Io.Mutex = undefined,
signal: Atomic(bool) = undefined,
thread: std.Thread = undefined,
started: bool = false,
isPubSubSet: bool = false,
// Retained connection parameters. The consumer uses them to reconnect after a drop.
host: []const u8 = undefined,
port: u16 = 0,
user: []const u8 = undefined,
password: []const u8 = undefined,
db: u16 = 0,

pub fn create(
    container: *root.container,
    host: []const u8,
    port: u16,
    user: []const u8,
    password: []const u8,
    db: u16,
) !*Redis {
    const self = try container.allocator.create(Redis);
    errdefer container.allocator.destroy(self);

    self.* = .{
        .allocator = container.allocator,
        .container = container,
        .subscriber = std.array_list.Managed(Subscriber).init(container.allocator),
    };
    self.mu = .init;
    self.signal = Atomic(bool).init(true);

    // Store the parameters that reconnect uses after a connection drop.
    self.host = host;
    self.port = port;
    self.user = user;
    self.password = password;
    self.db = db;

    try self.connect();

    return self;
}

/// Acquire `mu`, then connect or reconnect both sockets. Authenticate and
/// select the target database on each socket. Close prior sockets first.
/// `mu` prevents concurrent `Publish` and `addSubscriber` calls from seeing a
/// half-mutated connection during a reconnect.
fn connect(self: *Self) !void {
    self.mu.lockUncancelable(self.container.io);
    defer self.mu.unlock(self.container.io);
    return self.connectLocked();
}

/// Connect or reconnect both sockets when the caller already holds `mu`.
/// The Publish heal path runs under the same lock that serializes writes.
fn connectLocked(self: *Self) !void {
    self.disconnect();
    try self.connectRequestLocked();
    try self.connectPushLocked();
    self.isPubSubSet = true;
}

/// Connect or reconnect only the request/response (PUBLISH) socket. The push
/// (SUBSCRIBE) socket belongs to the consumer thread, which blocks on its read
/// without holding `mu`. Closing that socket here aborts the process because a
/// blocked read on a closed fd raises a `BADF` panic. The consumer reconnects
/// the push socket itself when its read fails.
fn connectRequestLocked(self: *Self) !void {
    // Clear the wrappers first. If the connect below fails, the next Publish must
    // see `null` and return `RedisPublishFailed`. It must not see a wrapper for a
    // closed fd, because Zig's Io panics on EBADF writes.
    self.stream = null;
    self.reader = null;
    self.writer = null;
    const hostname: std.Io.net.HostName = try .init(self.host);
    const conn = try hostname.connect(
        self.container.io,
        self.port,
        .{ .mode = .stream },
    );
    self.stream = conn;
    self.reader = conn.reader(self.container.io, &self.rdbuf);
    self.writer = conn.writer(self.container.io, &self.wbuf);

    if (self.password.len > 0) {
        if (self.user.len > 0) {
            try execCommand(&self.writer.?.interface, &.{ "AUTH", self.user, self.password });
        } else {
            try execCommand(&self.writer.?.interface, &.{ "AUTH", self.password });
        }
        _ = try takeLine(&self.reader.?.interface, self.allocator);
    }

    if (self.db > 0) {
        var db_buf: [8]u8 = undefined;
        const db_str = try std.fmt.bufPrint(&db_buf, "{d}", .{self.db});
        try execCommand(&self.writer.?.interface, &.{ "SELECT", db_str });
        _ = try takeLine(&self.reader.?.interface, self.allocator);
    }
}

/// Connect or reconnect only the push (SUBSCRIBE) socket. The caller holds
/// `mu` and knows that the consumer thread is not parked on the old socket.
/// This runs from the consumer reconnect path after its own read fails.
fn connectPushLocked(self: *Self) !void {
    self.sub_stream = null;
    self.sub_reader = null;
    self.sub_writer = null;
    const hostname: std.Io.net.HostName = try .init(self.host);
    const sconn = try hostname.connect(
        self.container.io,
        self.port,
        .{ .mode = .stream },
    );
    self.sub_stream = sconn;
    self.sub_reader = sconn.reader(self.container.io, &self.sub_rdbuf);
    self.sub_writer = sconn.writer(self.container.io, &self.sub_wbuf);

    if (self.password.len > 0) {
        // Redis authentication is per connection. The push socket must authenticate
        // too, or Redis rejects SUBSCRIBE with NOAUTH and the subscription never exists.
        if (self.user.len > 0) {
            try execCommand(&self.sub_writer.?.interface, &.{ "AUTH", self.user, self.password });
        } else {
            try execCommand(&self.sub_writer.?.interface, &.{ "AUTH", self.password });
        }
        _ = try takeLine(&self.sub_reader.?.interface, self.allocator);
    }

    if (self.db > 0) {
        var db_buf: [8]u8 = undefined;
        const db_str = try std.fmt.bufPrint(&db_buf, "{d}", .{self.db});
        try execCommand(&self.sub_writer.?.interface, &.{ "SELECT", db_str });
        _ = try takeLine(&self.sub_reader.?.interface, self.allocator);
    }
}

/// Close the active sockets on a best-effort basis. Safe to call when not
/// connected. This also clears the reader and writer wrappers: a stale wrapper
/// gives the next writer a closed fd, and Zig's Io panics on `EBADF` writes.
/// The caller holds `mu`, or is the consumer after its own read returned, so
/// no thread can be inside a socket operation here.
fn disconnect(self: *Self) void {
    if (self.stream) |s| {
        s.close(self.container.io);
    }
    if (self.sub_stream) |s| {
        s.close(self.container.io);
    }
    self.stream = null;
    self.sub_stream = null;
    self.reader = null;
    self.writer = null;
    self.sub_reader = null;
    self.sub_writer = null;
}

/// Re-issue SUBSCRIBE for every registered topic on the reconnected push
/// socket. Acquire `mu` because HTTP threads also write push sockets in
/// `addSubscriber`, and all sockets close only under this lock.
fn resubscribe(self: *Self) void {
    self.mu.lockUncancelable(self.container.io);
    defer self.mu.unlock(self.container.io);
    for (self.subscriber.items) |sub| {
        const w = if (self.sub_writer) |*sw| &sw.interface else break;
        execCommand(w, &.{ "SUBSCRIBE", sub.topic }) catch continue;
        if (self.sub_reader) |*sr| {
            if (readSubFrame(&sr.interface, self.allocator) catch null) |frame| {
                freeFrame(frame, self.allocator);
            }
        }
    }
}

pub fn destroy(self: *Self) void {
    self.signal.store(false, .release);
    if (self.subscriber.items.len > 0) {
        self.thread.join();
    }
    if (self.stream) |s| {
        s.close(self.container.io);
    }
    if (self.sub_stream) |s| {
        s.close(self.container.io);
    }
}

pub fn Publish(self: *Self, subject: []const u8, payload: []const u8) !void {
    // Serialize concurrent publishes from HTTP handlers and cron. This also
    // excludes the reconnect path, which takes `mu` too.
    self.mu.lockUncancelable(self.container.io);
    defer self.mu.unlock(self.container.io);

    // Retry with one reconnect. Publish is often the first path to notice a
    // dropped broker. The consumer thread may be parked on a half-open push read
    // that never errors, so the consumer might not recover first.
    var attempt: usize = 0;
    while (attempt < 3) : (attempt += 1) {
        if (attempt > 0) {
            // Reconnect only the request connection (see `connectRequestLocked`).
            // Closing the push socket under the consumer's blocked read aborts the
            // process. The consumer reconnects the push side itself.
            if (self.stream) |s| {
                s.close(self.container.io);
            }
            self.connectRequestLocked() catch return error.RedisPublishFailed;
        }
        const w = if (self.writer) |*wr| &wr.interface else continue;
        const r = if (self.reader) |*rd| &rd.interface else continue;
        execCommand(w, &.{ "PUBLISH", subject, payload }) catch continue;
        const reply = (takeLine(r, self.allocator) catch continue) orelse continue;
        defer self.allocator.free(reply);
        if (reply.len > 0 and reply[0] == '-') {
            // A server-side rejection (for example, NOAUTH during an outage)
            // triggers another reconnect and retry before the loop gives up.
            self.container.log.info(reply);
            continue;
        }
        return;
    }
    return error.RedisPublishFailed;
}

pub fn addSubscriber(self: *Self, topic: []const u8, hook: *const fn (*root.Context) anyerror!void) !void {
    self.mu.lockUncancelable(self.container.io);
    try self.subscriber.append(.{ .topic = topic, .exec = hook });
    self.mu.unlock(self.container.io);

    // Hold `mu` so a concurrent reconnect cannot clear the push socket during
    // this write. Return if the connection is down instead of unwrapping null.
    self.mu.lockUncancelable(self.container.io);
    defer self.mu.unlock(self.container.io);
    const w = if (self.sub_writer) |*sw| &sw.interface else return;
    try execCommand(w, &.{ "SUBSCRIBE", topic });
    // Consume the initial SUBSCRIBE confirmation frame.
    if (self.sub_reader) |*sr| {
        if (try readSubFrame(&sr.interface, self.allocator)) |frame| {
            freeFrame(frame, self.allocator);
        }
    }

    const msg = utils.combine(self.allocator, "topic:{s} redis subscriber added", .{topic}) catch return;
    self.container.log.info(msg);
    self.allocator.free(msg);
}

pub fn startSubscription(self: *Self) !void {
    if (self.started) {
        return;
    }

    if (self.subscriber.items.len == 0) {
        return;
    }

    self.thread = Thread.spawn(.{}, Self.subscriptions, .{self}) catch |err| {
        self.container.log.Any(self.allocator, err);
        return;
    };

    self.started = true;
}

fn subscriptions(self: *Self) !void {
    while (self.signal.load(.monotonic)) {
        self.consume() catch |err| {
            self.container.log.Any(self.allocator, err);
            // The connection dropped. Reconnect, subscribe again, and resume. This
            // keeps the subscription alive across Redis restarts and network failures
            // instead of terminating the consumer thread. `connect` takes `mu` before
            // it closes sockets. A direct `disconnect` here could close the request
            // socket during a concurrent Publish and cause an EBADF on its blocked
            // write.
            self.connect() catch |e| {
                self.container.log.Any(self.allocator, e);
                std.Io.sleep(self.container.io, std.Io.Duration.fromSeconds(2), .awake) catch {};
                continue;
            };

            self.resubscribe();

            std.Io.sleep(self.container.io, std.Io.Duration.fromMilliseconds(500), .awake) catch {};

            continue;
        };
        break;
    }
}

fn consume(self: *Self) !void {
    while (self.signal.load(.monotonic)) {
        // Only the reconnect path changes the push socket, and it runs after this
        // returns an error. A null socket means the connection is down. Signal a
        // reconnect and do not unwrap null.
        const r = if (self.sub_reader) |*rd| &rd.interface else return error.RedisNotConnected;
        // EOF (a null frame) means the connection is gone. Return so the caller
        // reconnects and subscribes again. Treating it as no frame would spin forever
        // on a dead socket, and no subscription would be restored.
        const frame = try readSubFrame(r, self.allocator) orelse return error.RedisNotConnected;
        if (std.mem.eql(u8, frame.kind, "message") and frame.elements.len >= 3) {
            self.dispatch(frame.elements[1], frame.elements[2]);
        }
        freeFrame(frame, self.allocator);
    }
}

fn dispatch(self: *Self, channel: []const u8, payload: []const u8) void {
    // Copy the matching hooks while holding the lock, then release it before
    // calling them. `addSubscriber` appends under this lock, and a hook can call
    // `Publish`, which also takes `mu`. Do not hold the lock across the call.
    var matched = std.array_list.Managed(*const fn (*root.Context) anyerror!void).init(self.allocator);
    {
        self.mu.lockUncancelable(self.container.io);
        for (self.subscriber.items) |sub| {
            if (std.mem.eql(u8, sub.topic, channel)) {
                matched.append(sub.exec) catch {};
            }
        }
        self.mu.unlock(self.container.io);
    }
    for (matched.items) |hook| {
        self.runHook(hook, channel, payload);
    }
    matched.deinit();
}

fn runHook(self: *Self, hook: *const fn (*root.Context) anyerror!void, channel: []const u8, payload: []const u8) void {
    const ca = self.allocator.create(arena_t) catch return;
    ca.* = arena_t.init(self.allocator);
    // `runHook` returns `void`. An `errdefer` would never run on the normal path
    // and would leak the per-message arena on every message. Use `defer`.
    defer {
        ca.deinit();
        self.allocator.destroy(ca);
    }

    // Give the subscriber hook's Context a valid, non-socket response. An
    // undefined `*httpz.Response` is undefined behavior if the hook touches it.
    // The per-message arena backs the response and frees it when `ca` deinits.
    const res = root.context.makeSyntheticResponse(ca.allocator()) catch return;
    var ctx = Context.init(ca.allocator(), self.container, null, res) catch return;
    defer ctx.cleanup();
    const context = &ctx;

    var message = root.redisMessage{
        .context = context,
        .subject = channel,
        .payload = payload,
    };
    context.message = .{ .redis = &message };

    // Retry the handler several times. If all attempts fail, dead-letter the
    // message to `<channel>.dlq`.
    var attempt: u32 = 0;
    const max_attempts: u32 = constants.DEFAULT_PUBSUB_MAX_ATTEMPTS;
    const backoff_ms: i64 = constants.DEFAULT_PUBSUB_BACKOFF_MS;
    while (attempt < max_attempts) : (attempt += 1) {
        hook(context) catch |err| {
            self.container.log.Any(self.allocator, err);
            if (attempt + 1 < max_attempts) {
                std.Io.sleep(self.container.io, std.Io.Duration.fromMilliseconds(backoff_ms), .awake) catch {};
                continue;
            }

            const dlq = std.fmt.allocPrint(self.allocator, "{s}.dlq", .{channel}) catch break;
            defer self.allocator.free(dlq);

            self.container.metricz.dlq(.{ .topic = channel, .consumer = "dlq" }) catch {};
            self.Publish(dlq, payload) catch |dlerr| self.container.log.Any(self.allocator, dlerr);

            break;
        };
        break;
    }
}

fn encodeCommand(w: *std.Io.Writer, args: []const []const u8) !void {
    try w.print("*{d}\r\n", .{args.len});
    for (args) |a| {
        try w.print("${d}\r\n{s}\r\n", .{ a.len, a });
    }
}

fn execCommand(w: *std.Io.Writer, args: []const []const u8) !void {
    try encodeCommand(w, args);
    // The stream writer buffers. Without an explicit flush, the RESP command
    // never reaches the socket and the reply read blocks forever.
    try w.flush();
}

/// Read a push frame from a subscribe connection. Return `null` at stream end.
fn readSubFrame(r: *std.Io.Reader, alloc: std.mem.Allocator) !?Frame {
    const first = try takeLine(r, alloc) orelse return null;
    if (first.len == 0 or first[0] != '*') {
        alloc.free(first);
        return null;
    }
    const count = std.fmt.parseInt(usize, first[1..], 10) catch {
        alloc.free(first);
        return null;
    };
    alloc.free(first);

    const elements = try alloc.alloc([]u8, count);
    errdefer alloc.free(elements);
    for (elements) |*e| e.* = &.{};

    var kind: []u8 = &.{};
    for (elements, 0..) |*e, i| {
        const line = try takeLine(r, alloc) orelse return null;
        if (line.len > 0 and line[0] == '$') {
            const len = std.fmt.parseInt(usize, line[1..], 10) catch {
                alloc.free(line);
                return null;
            };
            alloc.free(line);
            e.* = try r.readAlloc(alloc, len);
            _ = try r.takeDelimiterInclusive('\n');
        } else {
            // Integer or simple-string element, such as a confirmation.
            e.* = line;
        }
        if (i == 0) {
            kind = e.*;
        }
    }

    return Frame{ .kind = kind, .elements = elements };
}

fn freeFrame(frame: Frame, alloc: std.mem.Allocator) void {
    for (frame.elements) |e| {
        alloc.free(e);
    }
    alloc.free(frame.elements);
    // `frame.kind` aliases `elements[0]`, which is already freed above.
}

/// Read through `'\n'`, trim CR and LF, and return an owned copy. Return
/// `null` at EOF.
fn takeLine(r: *std.Io.Reader, alloc: std.mem.Allocator) !?[]u8 {
    const slice = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return null,
        else => return err,
    };
    const trimmed = std.mem.trim(u8, slice, "\r\n");
    return try alloc.dupe(u8, trimmed);
}

const Frame = struct {
    kind: []u8,
    elements: [][]u8,
};

/// Type-erased vtable for `pubsubInterface.Interface.VTable`.
pub const vtable = root.pubsubInterface.Interface.VTable{
    .publish = struct {
        fn call(ptr: *anyopaque, subject: []const u8, payload: []const u8, _: ?[]const u8) anyerror!void {
            const self: *Redis = @ptrCast(@alignCast(ptr));
            try self.Publish(subject, payload);
        }
    }.call,
    .subscribe = struct {
        fn call(ptr: *anyopaque, subject: []const u8, hook: *const fn (*root.Context) anyerror!void) anyerror!void {
            const self: *Redis = @ptrCast(@alignCast(ptr));
            try self.addSubscriber(subject, hook);
        }
    }.call,
};

fn writtenLen(buf: []const u8) usize {
    var i: usize = 0;
    while (i < buf.len and buf[i] != 0) : (i += 1) {}
    return i;
}

test "redis readSubFrame parses a message push frame" {
    const payload = "*3\r\n$7\r\nmessage\r\n$5\r\nusers\r\n$11\r\nhello world\r\n";
    var r = std.Io.Reader.fixed(payload);
    const frame = (try readSubFrame(&r, std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer freeFrame(frame, std.testing.allocator);
    try std.testing.expectEqualStrings("message", frame.kind);
    try std.testing.expectEqualStrings("users", frame.elements[1]);
    try std.testing.expectEqualStrings("hello world", frame.elements[2]);
}

test "redis readSubFrame returns null on EOF" {
    var r = std.Io.Reader.fixed("");
    try std.testing.expect((try readSubFrame(&r, std.testing.allocator)) == null);
}

test "redis encodeCommand emits a valid RESP frame" {
    var buf: [128]u8 = std.mem.zeroes([128]u8);
    var w = std.Io.Writer.fixed(&buf);
    try encodeCommand(&w, &.{ "PUBLISH", "users", "hi" });
    // Count the bytes written by reading back the fixed writer buffer.
    const written = writtenLen(&buf);
    const expected = "*3\r\n$7\r\nPUBLISH\r\n$5\r\nusers\r\n$2\r\nhi\r\n";
    try std.testing.expectEqualStrings(expected, buf[0..written]);
}

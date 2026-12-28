const std = @import("std");
const root = @import("zero.zig");
const httpz = root.httpz;
const Context = @import("context.zig").Context;
const utils = root.utils;

// Tests for Context, kept outside `context.zig` so the source file stays free
// of test code. All exercised Context methods here are `pub`.

test "context: protobuf bindProto and protobuf round-trip" {
    const protobuf = @import("protobuf");
    const t = httpz.testing;

    // A minimal protobuf message defined with the generic `protobuf.encode` and
    // `protobuf.decode` primitives. No generated code is needed here.
    const TestMsg = struct {
        value: []const u8 = &.{},

        pub const _desc_table = .{
            .value = protobuf.fd(1, .{ .scalar = .string }),
        };

        pub fn encode(self: @This(), writer: *std.Io.Writer, allocator: std.mem.Allocator) !void {
            return protobuf.encode(writer, allocator, self);
        }
        pub fn decode(reader: *std.Io.Reader, allocator: std.mem.Allocator) !@This() {
            return protobuf.decode(@This(), reader, allocator);
        }
    };

    var testing = t.init(.{});
    defer testing.deinit();

    // Serialize a `TestMsg` to protobuf bytes.
    const msg = TestMsg{ .value = "hello protobuf" };
    var w: std.Io.Writer.Allocating = .init(testing.arena);
    try msg.encode(&w.writer, testing.arena);
    const encoded = w.written();

    // Set the request body to the encoded bytes.
    testing.body(encoded);

    // Build a Context around the mock request and response.
    var ctx: Context = undefined;
    ctx.allocator = testing.arena;
    ctx.request = testing.req;
    ctx.response = testing.res;

    // `bindProto` decodes the request body.
    const decoded = (try ctx.bindProto(TestMsg)).?;
    try std.testing.expectEqualStrings("hello protobuf", decoded.value);

    // `protobuf` serializes the value into the response.
    try ctx.protobuf(decoded);
    try testing.expectStatusCode(.ok);
    try testing.expectHeader("content-type", "application/x-protobuf");
    try testing.expectBody(encoded);
}

test "context: xml writes application/xml body" {
    const t = httpz.testing;
    var testing = t.init(.{});
    defer testing.deinit();

    var ctx: Context = undefined;
    ctx.allocator = testing.arena;
    ctx.request = testing.req;
    ctx.response = testing.res;

    try ctx.xml("<note><to>Zero</to></note>");
    try testing.expectStatusCode(.ok);
    try testing.expectHeader("content-type", "application/xml");
    try testing.expectBody("<note><to>Zero</to></note>");
}

test "context: getFile parses a multipart upload" {
    const t = httpz.testing;
    var testing = t.init(.{ .request = .{ .max_multiform_count = 5 } });
    defer testing.deinit();

    const body =
        "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n" ++
        "\r\n" ++
        "hello file\r\n" ++
        "--BOUND--\r\n";
    testing.header("content-type", "multipart/form-data; boundary=BOUND");
    testing.body(body);

    var ctx: Context = undefined;
    ctx.allocator = testing.arena;
    ctx.request = testing.req;
    ctx.response = testing.res;

    const f = (try ctx.getFile("file")).?;
    try std.testing.expectEqualStrings("a.txt", f.filename);
    try std.testing.expectEqualStrings("hello file", f.data);
    try std.testing.expectEqual(@as(usize, 10), f.size);
}

test "context: file serves a local file as a download" {
    const t = httpz.testing;
    var testing = t.init(.{});
    defer testing.deinit();

    const dir = ".ztmp-filestore-ctx";
    defer std.Io.Dir.cwd().deleteTree(utils.io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(utils.io, dir);
    const path = try std.fmt.allocPrint(testing.arena, "{s}/serve.txt", .{dir});
    const fh = try std.Io.Dir.cwd().createFile(utils.io, path, .{});
    defer fh.close(utils.io);
    try fh.writeStreamingAll(utils.io, "download me");

    var ctx: Context = undefined;
    ctx.allocator = testing.arena;
    ctx.io = std.testing.io;
    ctx.request = testing.req;
    ctx.response = testing.res;

    try ctx.file(path);
    try testing.expectStatusCode(.ok);
    try testing.expectHeader("content-disposition", "attachment; filename=\"serve.txt\"");
    try testing.expectHeader("content-type", "text/plain");
    try testing.expectBody("download me");
}

/// Minimal container with no backend wired, so `Context.init` takes the
/// not-configured path for every handle. It has the same shape as the mock
/// container in `validation/memory_test.zig`.
fn containerWithoutBackends() root.container {
    return root.container{
        .allocator = std.testing.allocator,
        .appName = undefined,
        .appVersion = undefined,
        .log = undefined,
        .config = undefined,
        .metricz = undefined,
        .authProvider = undefined,
        .redis = null,
        .rdz = null,
        .SQL = null,
        .SQLite = null,
        .datasource = undefined,
        .services = null,
        .mqtt = null,
        .Kafka = null,
        .Nats = null,
        .pubSub = null,
    };
}

test "context: cleanup is idempotent and frees CLI params" {
    var c = containerWithoutBackends();
    var ctx = try Context.initCli(std.testing.allocator, &c);
    try ctx.params.put("name", "alice");
    try std.testing.expectEqualStrings("alice", ctx.cliParam("name").?);
    try std.testing.expect(ctx.getService("missing") == null);

    ctx.cleanup();
    // A second cleanup must not double-free the parameter map or touch a
    // released SQL session.
    ctx.cleanup();
}

test "context: with no backend configured, handles are safe to touch" {
    const t = httpz.testing;
    var testing = t.init(.{});
    defer testing.deinit();

    var c = containerWithoutBackends();
    var ctx = try Context.init(testing.arena, &c, testing.req, testing.res);

    // SQL keeps its type and reports the missing backend. It does not read an
    // undefined backend pointer.
    try std.testing.expectEqual(root.datasourceInterface.Dialect.none, ctx.SQL.dialect);
    try std.testing.expectError(error.SQLNotConfigured, ctx.SQL.exec(&ctx, "SELECT 1", .{}));

    // An unconfigured backend is `null`, not an undefined pointer.
    try std.testing.expect(ctx.MQ == null);
    try std.testing.expect(ctx.KF == null);
    try std.testing.expect(ctx.NATS == null);

    // PubSub, like SQL, keeps its type and reports the missing backend.
    try std.testing.expectError(error.PubSubNotConfigured, ctx.PubSub.publish("orders", "{}"));
    const Hook = struct {
        fn hook(_: *Context) anyerror!void {}
    };
    try std.testing.expectError(error.PubSubNotConfigured, ctx.PubSub.subscribe("orders", Hook.hook));

    // An HTTP request carries no CLI flags. The lookup must read a valid empty map
    // and return `null`.
    try std.testing.expect(ctx.cliParam("name") == null);
}

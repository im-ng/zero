const std = @import("std");
const root = @import("../../zero.zig");
const zul = root.zul;
const utils = root.utils;

/// Couchbase document backend over N1QL/HTTP.
/// It reaches the query service (`8093`) through the framework HTTP client with
/// HTTP Basic auth. Documents map to a Couchbase bucket/collection: the
/// document id is `meta().id` and the JSON body is the document value.
pub const Couchbase = struct {
    allocator: std.mem.Allocator,
    client: zul.http.Client,
    contact_point: []const u8,
    bucket: []const u8,
    user: ?[]const u8,
    password: ?[]const u8,
    // Last upstream failure, read by `lastError()` from other threads. The HTTP
    // status and an `ErrorKind` live in atomics (no shared heap buffer), so
    // concurrent requests and the health probe read them without a lock or a
    // use-after-free. Both reset at the start of each call.
    last_status: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    last_kind: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    pub fn create(allocator: std.mem.Allocator, opts: struct {
        contact_points: []const u8,
        bucket: []const u8,
        user: ?[]const u8 = null,
        password: ?[]const u8 = null,
    }) !*Couchbase {
        // Use the first contact point from the comma-separated list.
        var cp = std.mem.splitScalar(u8, opts.contact_points, ',');
        const first = cp.first();
        const self = try allocator.create(Couchbase);
        self.* = .{
            .allocator = allocator,
            .client = zul.http.Client.init(utils.io, allocator),
            .contact_point = try allocator.dupe(u8, first),
            .bucket = try allocator.dupe(u8, opts.bucket),
            .user = if (opts.user) |u| try allocator.dupe(u8, u) else null,
            .password = if (opts.password) |p| try allocator.dupe(u8, p) else null,
        };
        return self;
    }

    /// Runs N1QL `statement` and returns the parsed response as `std.json.Value`,
    /// owned by `ctx.allocator`. Query-service errors return
    /// `error.CouchbaseQueryFailed`.
    fn runN1ql(self: *Couchbase, ctx: *root.Context, statement: []const u8) !std.json.Value {
        self.last_status.store(0, .monotonic);
        self.last_kind.store(@backingInt(root.Error.ErrorKind.none), .monotonic);
        const url = try std.fmt.allocPrint(ctx.allocator, "http://{s}/query", .{self.contact_point});
        var req = try self.client.allocRequest(ctx.allocator, url);
        defer {
            ctx.allocator.free(url);
            req.deinit();
        }
        req.method = .POST;
        try req.header("content-type", "application/json");
        if (self.user) |u| {
            const creds = try std.fmt.allocPrint(ctx.allocator, "{s}:{s}", .{ u, self.password orelse "" });
            defer ctx.allocator.free(creds);
            const enc = std.base64.standard.Encoder;
            const b64 = try ctx.allocator.alloc(u8, enc.calcSize(creds.len));
            const encoded = enc.encode(b64, creds);
            defer ctx.allocator.free(b64);
            try req.header("authorization", try std.fmt.allocPrint(ctx.allocator, "Basic {s}", .{encoded}));
        }

        // Build the JSON request body; let std.json escape the statement.
        // `request_plus` makes a list after a write observe the new document.
        var obj = std.json.ObjectMap.empty;
        try obj.put(ctx.allocator, "statement", std.json.Value{ .string = statement });
        try obj.put(ctx.allocator, "scan_consistency", std.json.Value{ .string = "request_plus" });
        const body = try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = obj }, .{});
        defer ctx.allocator.free(body);
        req.body(body);

        var res: zul.http.Response = try req.getResponse(.{});
        if (res.status < 200 or res.status > 299) {
            const sb = try res.allocBody(ctx.allocator, .{});
            defer sb.deinit();
            self.last_status.store(res.status, .monotonic);
            self.last_kind.store(@backingInt(root.Error.classifyHttpStatus(res.status)), .monotonic);
            return error.CouchbaseQueryFailed;
        }
        const sb = try res.allocBody(ctx.allocator, .{});
        defer sb.deinit();
        var parsed = try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, sb.buf[0..sb.pos], .{ .ignore_unknown_fields = true });
        if (parsed == .object) {
            if (parsed.object.get("errors")) |errs| {
                if (errs == .array and errs.array.items.len > 0) {
                    self.last_status.store(res.status, .monotonic);
                    self.last_kind.store(@backingInt(root.Error.classifyHttpStatus(res.status)), .monotonic);
                    return error.CouchbaseQueryFailed;
                }
            }
        }
        return parsed;
    }

    /// Extracts the `results` array from a N1QL response. It can be empty.
    fn results(self: *Couchbase, resp: std.json.Value) ![]std.json.Value {
        _ = self;
        if (resp == .object) {
            if (resp.object.get("results")) |r| {
                if (r == .array) return r.array.items;
            }
        }
        return &[0]std.json.Value{};
    }

    /// Serializes a `std.json.Value` into a caller-owned `[]const u8`.
    fn dump(self: *Couchbase, alloc: std.mem.Allocator, value: std.json.Value) ![]const u8 {
        _ = self;
        return try std.json.Stringify.valueAlloc(alloc, value, .{});
    }

    pub fn get(self: *Couchbase, ctx: *root.Context, statement: []const u8) !?[]const u8 {
        const resp = try self.runN1ql(ctx, statement);
        const rows = try self.results(resp);
        if (rows.len == 0) return null;
        return try self.dump(ctx.allocator, rows[0]);
    }

    /// Runs a N1QL write `statement` (UPSERT/INSERT/DELETE). It parses the
    /// response only to surface query-service errors.
    pub fn put(self: *Couchbase, ctx: *root.Context, statement: []const u8) !void {
        _ = try self.runN1ql(ctx, statement);
    }

    pub fn delete(self: *Couchbase, ctx: *root.Context, statement: []const u8) !void {
        _ = try self.runN1ql(ctx, statement);
    }

    /// Runs N1QL `statement` and returns the `results` array as JSON, owned by
    /// `ctx.allocator`. The caller frees it.
    pub fn query(self: *Couchbase, ctx: *root.Context, statement: []const u8) ![]const u8 {
        const resp = try self.runN1ql(ctx, statement);
        const rows = try self.results(resp);
        var arr = std.json.Array.init(ctx.allocator);
        for (rows) |r| {
            try arr.append(r);
        }
        return try self.dump(ctx.allocator, std.json.Value{ .array = arr });
    }

    /// Thread-safe last-failure accessor. Returns `null` when the most recent
    /// attempt succeeded or no attempt was made. `code` names the `ErrorKind`
    /// and `status` is the last HTTP status (0 for non-HTTP). This returns a
    /// copy with no shared heap buffer, so reads are safe.
    pub fn lastError(self: *Couchbase) ?root.Error.DataSourceError {
        const kind = @as(root.Error.ErrorKind, @fromBackingInt(@intCast(self.last_kind.load(.monotonic))));
        if (kind == .none) return null;
        return .{
            .status = self.last_status.load(.monotonic),
            .code = @tagName(kind),
            .message = "",
        };
    }

    /// Frees the handle and its allocated strings.
    pub fn deinit(self: *Couchbase, allocator: std.mem.Allocator) void {
        self.client.deinit();
        allocator.free(self.contact_point);
        allocator.free(self.bucket);
        if (self.user) |u| {
            allocator.free(u);
        }
        if (self.password) |p| {
            allocator.free(p);
        }
        allocator.destroy(self);
    }
};

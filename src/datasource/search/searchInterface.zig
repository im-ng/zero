const std = @import("std");
const root = @import("../../zero.zig");
const service = root.circuit_breaker;
const utils = root.utils;

/// Search backends. Runtime config resolves the backend so one type-erased
/// `Search` handle works for any configured backend. Add new backends
/// (Elasticsearch, Meilisearch, …) here and a case in the `switch`.
pub const Backend = enum {
    solr,
    /// Self-hosted REST search engine. See `meili.zig` and `meiliClient.zig`.
    meilisearch,
    /// Test-only backend backed by `MockBackend`. It exercises `Search`
    /// dispatch without a running Solr.
    mock,
};

/// Connection options for a `Search` backend.
pub const Options = struct {
    url: []const u8,
    /// Default collection or core used when a call omits `collection`.
    default_collection: []const u8,
    /// Optional `?auth_user=...&auth_pass=...` style value. It stays a raw header here.
    basic_auth: ?[]const u8 = null,
    /// Optional Meilisearch API key. Sent as `Authorization: Bearer <key>`.
    api_key: ?[]const u8 = null,
};

/// Unified, type-erased search interface.
/// Usage (mirrors `ctx.SQL`):
///   try ctx.Search.index(ctx, "products", "{\"id\":\"1\",\"title\":\"shoe\"}");
///   const hits = try ctx.Search.query(ctx, "products", "title:shoe");
pub const Search = struct {
    ptr: *anyopaque,
    backend: Backend,
    breaker: ?service.CircuitBreaker = null,
    metricz: ?*root.metricz = null,

    pub fn init(ptr: anytype, backend: Backend, breaker: ?service.CircuitBreaker, metricz: ?*root.metricz) Search {
        return .{
            .ptr = @ptrCast(@alignCast(ptr)),
            .backend = backend,
            .breaker = breaker,
            .metricz = metricz,
        };
    }

    fn backendName(b: Backend) []const u8 {
        return switch (b) {
            .solr => "solr",
            .meilisearch => "meilisearch",
            .mock => "mock",
        };
    }

    fn dsError(self: *Search, op: []const u8) void {
        var status: u16 = 0;
        if (self.lastError()) |d| status = d.status;
        if (self.metricz) |mz| {
            mz.datasourceError(.{ .backend = backendName(self.backend), .name = "", .operation = op, .status = status }) catch {};
        }
    }

    fn dsOk(self: *Search, op: []const u8, start: std.Io.Timestamp) void {
        if (self.metricz) |mz| {
            mz.datasourceResponse(.{ .backend = backendName(self.backend), .name = "", .operation = op, .status = 200 }, utils.elapsedMs(start)) catch {};
        }
    }

    pub fn build(container: *root.container, backend: Backend, opts: Options) !*Search {
        const impl: *anyopaque = switch (backend) {
            .solr => blk: {
                const c = try root.Solr.create(container.allocator, .{
                    .url = opts.url,
                    .default_collection = opts.default_collection,
                    .basic_auth = opts.basic_auth,
                });
                break :blk @as(*anyopaque, c);
            },
            .meilisearch => blk: {
                const c = try root.Meili.create(container.allocator, .{
                    .url = opts.url,
                    .default_collection = opts.default_collection,
                    .api_key = opts.api_key,
                });
                break :blk @as(*anyopaque, c);
            },
            .mock => blk: {
                const mb = try container.allocator.create(MockBackend);
                mb.* = MockBackend{ .last_doc = "" };
                break :blk @as(*anyopaque, mb);
            },
        };
        const handle = try container.allocator.create(Search);
        handle.* = Search.init(impl, backend, null, container.metricz);
        return handle;
    }

    /// Frees the type-erased handle and the wrapped backend. The backend owns
    /// its connections and duplicated config strings, so each branch destroys
    /// the impl before it destroys the handle struct.
    pub fn deinit(self: *Search, allocator: std.mem.Allocator) void {
        switch (self.backend) {
            .solr => {
                const c = @as(*root.Solr, @ptrCast(@alignCast(self.ptr)));
                c.deinit(allocator);
            },
            .meilisearch => {
                const c = @as(*root.Meili, @ptrCast(@alignCast(self.ptr)));
                c.deinit(allocator);
            },
            .mock => {
                const mb = @as(*MockBackend, @ptrCast(@alignCast(self.ptr)));
                allocator.destroy(mb);
            },
        }
        allocator.destroy(self);
    }

    /// Indexes (upserts) a JSON document into `collection`.
    pub fn index(self: *Search, ctx: *root.Context, collection: []const u8, doc_json: []const u8) !void {
        if (self.breaker) |*b| b.before() catch return error.CircuitOpen;
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .solr => @as(*root.Solr, @ptrCast(@alignCast(self.ptr))).index(ctx, collection, doc_json),
            .meilisearch => @as(*root.Meili, @ptrCast(@alignCast(self.ptr))).index(ctx, collection, doc_json),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).index(ctx, collection, doc_json),
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("index");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("index", start);
        return r;
    }

    /// Runs a query against `collection` and returns the JSON response body,
    /// owned by `ctx.allocator`. The caller frees it.
    pub fn query(self: *Search, ctx: *root.Context, collection: []const u8, q: []const u8) ![]const u8 {
        if (self.breaker) |*b| b.before() catch return error.CircuitOpen;
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .solr => @as(*root.Solr, @ptrCast(@alignCast(self.ptr))).query(ctx, collection, q),
            .meilisearch => @as(*root.Meili, @ptrCast(@alignCast(self.ptr))).query(ctx, collection, q),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).query(ctx, collection, q),
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("query");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("query", start);
        return r;
    }

    /// Fetches a document by id from `collection`. Returns the JSON body, owned
    /// by `ctx.allocator`, or `null` on 404. The caller frees it.
    pub fn get(self: *Search, ctx: *root.Context, collection: []const u8, id: []const u8) !?[]const u8 {
        if (self.breaker) |*b| b.before() catch return error.CircuitOpen;
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .solr => @as(*root.Solr, @ptrCast(@alignCast(self.ptr))).get(ctx, collection, id),
            .meilisearch => @as(*root.Meili, @ptrCast(@alignCast(self.ptr))).get(ctx, collection, id),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).get(ctx, collection, id),
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("get");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("get", start);
        return r;
    }

    /// Deletes a document by id from `collection`.
    pub fn delete(self: *Search, ctx: *root.Context, collection: []const u8, id: []const u8) !void {
        if (self.breaker) |*b| b.before() catch return error.CircuitOpen;
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .solr => @as(*root.Solr, @ptrCast(@alignCast(self.ptr))).delete(ctx, collection, id),
            .meilisearch => @as(*root.Meili, @ptrCast(@alignCast(self.ptr))).delete(ctx, collection, id),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).delete(ctx, collection, id),
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("delete");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("delete", start);
        return r;
    }

    /// Returns the last upstream failure recorded by the backend, if any. Call
    /// it right after catching a `Solr*Failed` error to report the failure class
    /// to the health probe. `lastError()` returns a copy of the status and
    /// `ErrorKind` (no shared heap buffer), so the probe can call it safely
    /// while requests run concurrently.
    pub fn lastError(self: *Search) ?root.Error.DataSourceError {
        return switch (self.backend) {
            .solr => @as(*root.Solr, @ptrCast(@alignCast(self.ptr))).lastError(),
            .meilisearch => @as(*root.Meili, @ptrCast(@alignCast(self.ptr))).lastError(),
            .mock => null,
        };
    }
};

/// Native-free backend for tests to verify `Search` dispatch without a running
/// Solr.
pub const MockBackend = struct {
    indexes: u32 = 0,
    queries: u32 = 0,
    last_doc: []const u8,
    /// When set, every operation returns `error.MockFailed` so tests exercise
    /// the interface's breaker-recording and metric-emitting failure arms.
    fail_all: bool = false,

    pub fn index(self: *MockBackend, _: *root.Context, _: []const u8, doc_json: []const u8) !void {
        if (self.fail_all) return error.MockFailed;
        self.indexes += 1;
        self.last_doc = doc_json;
    }

    pub fn query(self: *MockBackend, _: *root.Context, _: []const u8, _: []const u8) ![]const u8 {
        if (self.fail_all) return error.MockFailed;
        self.queries += 1;
        return "";
    }

    pub fn get(self: *MockBackend, _: *root.Context, _: []const u8, _: []const u8) !?[]const u8 {
        if (self.fail_all) return error.MockFailed;
        return null;
    }

    pub fn delete(self: *MockBackend, _: *root.Context, _: []const u8, _: []const u8) !void {
        if (self.fail_all) return error.MockFailed;
    }
};

test "Search dispatches through the type-erased handle" {
    var mock: MockBackend = .{ .last_doc = "" };
    var s = Search.init(&mock, .mock, null, null);
    var ctx_storage: root.Context = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    ctx_storage.allocator = arena.allocator();

    try s.index(&ctx_storage, "products", "{\"id\":\"1\"}");
    try std.testing.expectEqual(@as(u32, 1), mock.indexes);
    try std.testing.expectEqualStrings("{\"id\":\"1\"}", mock.last_doc);

    _ = try s.query(&ctx_storage, "products", "title:shoe");
    try std.testing.expectEqual(@as(u32, 1), mock.queries);

    const got = try s.get(&ctx_storage, "products", "1");
    try std.testing.expect(got == null);
}

test "Search mock backend failure arms record breaker failure and emit metrics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const mz = try root.metricz.initialize(alloc, .{ .prefix = "", .exclude = null }, null);
    defer alloc.destroy(mz);

    var mock: MockBackend = .{ .last_doc = "", .fail_all = true };
    // Use threshold 5 so the breaker stays closed through the four failures
    // below. `recordFailure` opens the breaker only when failures reach the
    // threshold, so each call reaches the backend failure arm.
    var s = Search.init(&mock, .mock, service.CircuitBreaker.init(.{ .failure_threshold = 5 }), mz);
    var ctx_storage: root.Context = undefined;
    ctx_storage.allocator = alloc;

    // Each operation hits the failure arm: the breaker records a failure and
    // `dsError` emits the datasource error counter. The status is unknown
    // because the mock's `lastError` returns null.
    try std.testing.expectError(error.MockFailed, s.index(&ctx_storage, "products", "{}"));
    try std.testing.expectError(error.MockFailed, s.query(&ctx_storage, "products", "x"));
    try std.testing.expectError(error.MockFailed, s.get(&ctx_storage, "products", "1"));
    try std.testing.expectError(error.MockFailed, s.delete(&ctx_storage, "products", "1"));
    try std.testing.expectEqual(@as(u32, 4), s.breaker.?.failures);

    // One success after two recorded failures keeps the breaker closed and
    // covers the success-recording and latency-emission arm.
    mock.fail_all = false;
    try s.index(&ctx_storage, "products", "{\"id\":\"1\"}");
    try std.testing.expectEqual(@as(u32, 1), mock.indexes);
    try std.testing.expectEqual(service.CircuitState.closed, s.breaker.?.state);
}

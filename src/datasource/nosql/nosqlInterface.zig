const std = @import("std");
const root = @import("../../zero.zig");
const service = root.circuit_breaker;
const utils = root.utils;

/// NoSQL backends (document / wide-column). The runtime resolves them from
/// config, so the same type-erased `NoSQL` handle works for any backend. Add new
/// backends here and add a case to each `switch`.
pub const Backend = enum {
    cassandra,
    /// Document backend over N1QL and HTTP (no `libcouchbase` C link). Backed by
    /// `src/datasource/nosql/couchbase.zig` (HTTP via `zul`).
    couchbase,
    /// Document backend over the pure-Zig OP_MSG wire protocol (no
    /// `mongo-c-driver` C link). Backed by `src/datasource/nosql/mongodb.zig`.
    mongodb,
    /// Multi-model (document) backend over the ArangoDB HTTP API (`/_api/cursor`,
    /// `/_api/document`). Backed by `src/datasource/nosql/arangodb.zig`.
    arangodb,
    /// Test-only backend backed by `MockBackend`. It lets tests exercise `NoSQL`
    /// dispatch without a running database.
    mock,
};

/// Connection options for a `NoSQL` backend.
pub const Options = struct {
    /// Comma-separated contact points (for example, "127.0.0.1:9042").
    contact_points: []const u8,
    keyspace: []const u8,
    user: ?[]const u8 = null,
    password: ?[]const u8 = null,
    /// Optional TLS (Cassandra backend only; ignored by others).
    tls_enabled: bool = false,
    tls_verify: bool = false,
    tls_ca_path: ?[]const u8 = null,
    /// Optional TLS server name for certificate verification. Zig's TLS client
    /// matches only `dNSName` SANs, not `iPAddress` SANs. When the contact point
    /// is an IP literal, the cert must verify against a hostname that appears as
    /// a `dNSName` (for example, `localhost`). Defaults to the contact-point host.
    tls_server_name: ?[]const u8 = null,
    /// Optional client certificate (PEM) for mutual TLS (Cassandra/MongoDB).
    tls_cert_file: ?[]const u8 = null,
    /// Optional client private key (PEM) for mutual TLS.
    tls_key_file: ?[]const u8 = null,
};

/// Unified, type-erased NoSQL interface. Callers supply the statement, as with
/// `ctx.SQL`:
///   try ctx.NoSQL.put(ctx, "INSERT INTO users (id, data) VALUES ('alice', '{...}')");
///   const doc = try ctx.NoSQL.get(ctx, "SELECT data FROM users WHERE id = 'alice'");
pub const NoSQL = struct {
    ptr: *anyopaque,
    backend: Backend,
    breaker: ?service.CircuitBreaker = null,
    metricz: ?*root.metricz = null,

    pub fn init(ptr: anytype, backend: Backend, breaker: ?service.CircuitBreaker, metricz: ?*root.metricz) NoSQL {
        return .{
            .ptr = @ptrCast(@alignCast(ptr)),
            .backend = backend,
            .breaker = breaker,
            .metricz = metricz,
        };
    }

    fn backendName(b: Backend) []const u8 {
        return switch (b) {
            .cassandra => "cassandra",
            .couchbase => "couchbase",
            .mongodb => "mongodb",
            .arangodb => "arangodb",
            .mock => "mock",
        };
    }

    fn dsError(self: *NoSQL, op: []const u8) void {
        var status: u16 = 0;
        if (self.lastError()) |d| status = d.status;
        if (self.metricz) |mz| {
            mz.datasourceError(.{ .backend = backendName(self.backend), .name = "", .operation = op, .status = status }) catch {};
        }
    }

    fn dsOk(self: *NoSQL, op: []const u8, start: std.Io.Timestamp) void {
        if (self.metricz) |mz| {
            mz.datasourceResponse(.{ .backend = backendName(self.backend), .name = "", .operation = op, .status = 200 }, utils.elapsedMs(start)) catch {};
        }
    }

    pub fn build(container: *root.container, backend: Backend, opts: Options) !*NoSQL {
        const impl: *anyopaque = switch (backend) {
            .cassandra => blk: {
                const c = try root.Cassandra.create(container.allocator, .{
                    .contact_points = opts.contact_points,
                    .keyspace = opts.keyspace,
                    .user = opts.user,
                    .password = opts.password,
                    .tls_enabled = opts.tls_enabled,
                    .tls_verify = opts.tls_verify,
                    .tls_ca_path = opts.tls_ca_path,
                    .tls_server_name = opts.tls_server_name,
                    .tls_cert_file = opts.tls_cert_file,
                    .tls_key_file = opts.tls_key_file,
                });
                break :blk @as(*anyopaque, c);
            },
            .couchbase => blk: {
                const cb = try root.Couchbase.create(container.allocator, .{
                    .contact_points = opts.contact_points,
                    .bucket = opts.keyspace,
                    .user = opts.user,
                    .password = opts.password,
                });
                break :blk @as(*anyopaque, cb);
            },
            .mock => blk: {
                const mb = try container.allocator.create(MockBackend);
                mb.* = MockBackend{ .last_value = "" };
                break :blk @as(*anyopaque, mb);
            },
            .mongodb => blk: {
                const m = try root.MongoDB.create(container.allocator, .{
                    .contact_points = opts.contact_points,
                    .user = opts.user orelse "",
                    .pass = opts.password orelse "",
                    .auth_source = "admin",
                    .db = opts.keyspace,
                    .tls_enabled = opts.tls_enabled,
                    .tls_verify = opts.tls_verify,
                    .tls_ca_path = opts.tls_ca_path,
                    .tls_server_name = opts.tls_server_name,
                    .tls_cert_file = opts.tls_cert_file,
                    .tls_key_file = opts.tls_key_file,
                });
                break :blk @as(*anyopaque, m);
            },
            .arangodb => blk: {
                const a = try root.ArangoDB.create(container.allocator, .{
                    .url = opts.contact_points,
                    .db = opts.keyspace,
                    .user = opts.user,
                    .password = opts.password,
                });
                break :blk @as(*anyopaque, a);
            },
        };
        const handle = try container.allocator.create(NoSQL);
        handle.* = NoSQL.init(impl, backend, null, container.metricz);
        return handle;
    }

    /// Free the type-erased handle and its backend implementation. The backend
    /// owns its connections and config strings; tear them down before the handle.
    pub fn deinit(self: *NoSQL, allocator: std.mem.Allocator) void {
        switch (self.backend) {
            .cassandra => {
                const c = @as(*root.Cassandra, @ptrCast(@alignCast(self.ptr)));
                c.conn.deinit();
                allocator.destroy(c);
            },
            .couchbase => {
                const cb = @as(*root.Couchbase, @ptrCast(@alignCast(self.ptr)));
                cb.deinit(allocator);
            },
            .mongodb => {
                const m = @as(*root.MongoDB, @ptrCast(@alignCast(self.ptr)));
                m.deinit(allocator);
            },
            .arangodb => {
                const a = @as(*root.ArangoDB, @ptrCast(@alignCast(self.ptr)));
                a.deinit(allocator);
            },
            .mock => {
                const mb = @as(*MockBackend, @ptrCast(@alignCast(self.ptr)));
                allocator.destroy(mb);
            },
        }
        allocator.destroy(self);
    }

    /// Fetch the first column of the first row from `query` as a slice owned by
    /// `ctx.allocator`, or return `null` when no row matches. Caller frees. Callers
    /// supply the full CQL/N1QL statement; this dispatch layer builds nothing.
    pub fn get(self: *NoSQL, ctx: *root.Context, statement: []const u8) !?[]const u8 {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .cassandra => @as(*root.Cassandra, @ptrCast(@alignCast(self.ptr))).get(ctx, statement),
            .couchbase => @as(*root.Couchbase, @ptrCast(@alignCast(self.ptr))).get(ctx, statement),
            .mongodb => @as(*root.MongoDB, @ptrCast(@alignCast(self.ptr))).get(ctx, statement),
            .arangodb => @as(*root.ArangoDB, @ptrCast(@alignCast(self.ptr))).get(ctx, statement),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).get(ctx, statement),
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

    /// Run a write statement (`query`); discard the result set.
    pub fn put(self: *NoSQL, ctx: *root.Context, statement: []const u8) !void {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .cassandra => @as(*root.Cassandra, @ptrCast(@alignCast(self.ptr))).put(ctx, statement),
            .couchbase => @as(*root.Couchbase, @ptrCast(@alignCast(self.ptr))).put(ctx, statement),
            .mongodb => @as(*root.MongoDB, @ptrCast(@alignCast(self.ptr))).put(ctx, statement),
            .arangodb => @as(*root.ArangoDB, @ptrCast(@alignCast(self.ptr))).put(ctx, statement),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).put(ctx, statement),
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("put");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("put", start);
        return r;
    }

    /// Run a DELETE statement (`query`); discard the result set.
    pub fn delete(self: *NoSQL, ctx: *root.Context, statement: []const u8) !void {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .cassandra => @as(*root.Cassandra, @ptrCast(@alignCast(self.ptr))).delete(ctx, statement),
            .couchbase => @as(*root.Couchbase, @ptrCast(@alignCast(self.ptr))).delete(ctx, statement),
            .mongodb => @as(*root.MongoDB, @ptrCast(@alignCast(self.ptr))).delete(ctx, statement),
            .arangodb => @as(*root.ArangoDB, @ptrCast(@alignCast(self.ptr))).delete(ctx, statement),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).delete(ctx, statement),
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

    /// Run an arbitrary backend-native statement (CQL or N1QL) and return the
    /// rows as a JSON array, owned by `ctx.allocator`. Caller frees.
    pub fn query(self: *NoSQL, ctx: *root.Context, statement: []const u8) ![]const u8 {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .cassandra => @as(*root.Cassandra, @ptrCast(@alignCast(self.ptr))).query(ctx, statement),
            .couchbase => @as(*root.Couchbase, @ptrCast(@alignCast(self.ptr))).query(ctx, statement),
            .mongodb => @as(*root.MongoDB, @ptrCast(@alignCast(self.ptr))).query(ctx, statement),
            .arangodb => @as(*root.ArangoDB, @ptrCast(@alignCast(self.ptr))).query(ctx, statement),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).query(ctx, statement),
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

    /// Drop an existing collection by name. MongoDB sends the native `drop`
    /// command; other backends return `NoSQLBackendNotImplemented`.
    pub fn dropCollection(self: *NoSQL, ctx: *root.Context, name: []const u8) ![]const u8 {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.backend) {
            .mongodb => @as(*root.MongoDB, @ptrCast(@alignCast(self.ptr))).dropCollection(ctx, name),
            .cassandra, .couchbase, .arangodb => return error.NoSQLBackendNotImplemented,
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).dropCollection(ctx, name),
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("dropCollection");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("dropCollection", start);
        return r;
    }

    /// Return the last upstream failure recorded by the backend, if any. Report it
    /// to the health probe right after catching a NoSQL failure. `lastError()`
    /// returns a copy of status and `ErrorKind` with no shared heap buffer, so
    /// the probe can call it safely while requests run concurrently.
    pub fn lastError(self: *NoSQL) ?root.Error.DataSourceError {
        return switch (self.backend) {
            .couchbase => @as(*root.Couchbase, @ptrCast(@alignCast(self.ptr))).lastError(),
            .mongodb => @as(*root.MongoDB, @ptrCast(@alignCast(self.ptr))).lastError(),
            .arangodb => @as(*root.ArangoDB, @ptrCast(@alignCast(self.ptr))).lastError(),
            else => null,
        };
    }
};

/// Native-free backend for tests of `NoSQL` dispatch.
pub const MockBackend = struct {
    gets: u32 = 0,
    puts: u32 = 0,
    deletes: u32 = 0,
    queries: u32 = 0,
    drop_collections: u32 = 0,
    last_value: []const u8,

    pub fn get(self: *MockBackend, _: *root.Context, _: []const u8) !?[]const u8 {
        self.gets += 1;
        return null;
    }

    pub fn put(self: *MockBackend, _: *root.Context, _: []const u8) !void {
        self.puts += 1;
        self.last_value = "";
    }

    pub fn delete(self: *MockBackend, _: *root.Context, _: []const u8) !void {
        self.deletes += 1;
    }

    pub fn query(self: *MockBackend, _: *root.Context, _: []const u8) ![]const u8 {
        self.queries += 1;
        return "";
    }

    pub fn dropCollection(self: *MockBackend, _: *root.Context, _: []const u8) ![]const u8 {
        self.drop_collections += 1;
        return "";
    }
};

const std = @import("std");
const root = @import("zero.zig");
const build_options = @import("build_options");
const otel = root.otel;
const httpz = root.httpz;
const zeroClient = root.client;
const pubSub = root.MQTT;
const mqMessage = root.mqMessage;
const natsMessage = root.natsMessage;
const Error = root.Error;
const Responder = root.responder;
const constants = root.constants;
const jwtClaims = root.jwtClaims;
const kafka = root.kafka;
const kafkaMessage = root.kafkaMessage;
const gql = @import("graphql.zig");

pub const Context = struct {
    // Handle fields are PascalCase because each names the backend it reaches.
    // Methods are camelCase (`getSQL`, `getFileStore`).
    //
    // Three handle kinds:
    // - `SQL` and `PubSub` are always safe to call. Without a configured
    //   backend, calls return `error.SQLNotConfigured` or
    //   `error.PubSubNotConfigured`.
    // - Optional stores (`KV`, `FileStore`, ...) and raw pub/sub clients (`MQ`,
    //   `KF`, `NATS`) are null until configured. `request` is null outside an
    //   HTTP request.
    // - `response`, `io`, `params` and related fields are set by the
    //   constructor: `init` for HTTP, `initCli` for cron, pub/sub and CLI.

    // Null outside an HTTP request (cron, pub/sub handlers, CLI). Guard on null.
    request: ?*httpz.Request = null,
    response: *httpz.Response = undefined,
    allocator: std.mem.Allocator = undefined,
    container: *root.container = undefined,
    io: std.Io = undefined,

    /// The default SQL datasource. Every call returns `error.SQLNotConfigured`
    /// when the app wired no SQL backend.
    SQL: root.Datasource = undefined,
    KV: ?*root.KVStore = null,
    FileStore: ?*root.FileStore = null,
    Timeseries: ?*root.Timeseries = null,
    Search: ?*root.Search = null,
    NoSQL: ?*root.NoSQL = null,
    Graph: ?*root.Graph = null,
    provider: *root.AuthProvider = undefined,
    /// Raw per-backend clients. Null unless that backend is configured.
    /// `PubSub` is the backend-independent handle for publish and subscribe.
    MQ: ?*root.MQTT = null,
    KF: ?*root.kafka = null,
    NATS: ?*root.nats = null,

    /// Unified pub/sub handle for the backend wired from `PUBSUB_BACKEND`.
    /// Always safe to call: without a backend, `publish` and `subscribe` return
    /// `error.PubSubNotConfigured`.
    PubSub: root.PubSub = undefined,
    message: ?root.pubsubInterface.Message = null,

    wsMessage: ?[]const u8 = null,
    /// Set before a websocket handler runs. Undefined in other contexts.
    wsClient: *root.httpz.websocket.Conn = undefined,
    action: *const fn (*root.Context) anyerror!void = undefined,

    /// CLI command parameters parsed from argv (e.g. `--name John` gives "John").
    /// Read with `cliParam`. Outside a CLI command no flags are parsed and the
    /// map stays empty.
    params: std.StringHashMap([]const u8) = undefined,

    /// Active OpenTelemetry span for this request, set by the `tracz`
    /// middleware before dispatch. Null when OTel is disabled or outside a
    /// request.
    otel_span: ?otel.ActiveSpan = null,

    /// W3C Baggage parsed from the inbound `baggage` header. Handlers can read
    /// and modify members; the outbound service client re-serializes them on
    /// downstream calls. Null when no baggage header was present.
    baggage: ?root.baggage.Baggage = null,

    /// Shared wiring for `init` (HTTP) and `initCli` (CLI, cron, pub/sub): the
    /// per-request SQL session and optional service handles. One place keeps
    /// the two entry points from drifting apart.
    fn initHandles(c: *Context) !void {
        const container = c.container;
        if (container.SQL != null) {
            // Each request gets its own session over the shared, thread-safe
            // connection pool. Session-local transaction, last-id and row state
            // cannot leak between concurrent requests.
            const session = try root.SQL.createSession(c.allocator, container.SQL.?);
            c.SQL = root.Datasource.init(
                session,
                .postgres,
                container.datasource.breaker,
                container.metricz,
            );
        } else if (container.MySQL != null) {
            // Each request borrows a pooled connection and pins it for
            // transactions. Concurrent requests never share a socket.
            const session = try root.MySQL.createSession(c.allocator, container.MySQL.?);
            c.SQL = root.Datasource.init(session, .mysql, container.datasource.breaker, container.metricz);
        } else if (container.SQLite != null) {
            if (comptime build_options.sqlite) {
                // Each request borrows a connection per call. WAL readers can
                // run alongside a writer, and session state stays isolated.
                const session = try root.SQLite.createSession(c.allocator, container.SQLite.?);
                c.SQL = root.Datasource.init(
                    session,
                    .sqlite,
                    container.datasource.breaker,
                    container.metricz,
                );
            } else {
                unreachable;
            }
        } else if (container.DuckDB != null or container.ClickHouse != null or
            container.DuckGres != null)
        {
            // These backends reuse one shared connection. Per-request sessions
            // do not apply to them.
            c.SQL = container.datasource;
        } else {
            // No SQL backend is wired. Return a handle that fails with
            // `error.SQLNotConfigured`, not an undefined backend pointer.
            c.SQL = root.Datasource.unconfigured();
        }

        if (container.defaultKV) |kv| {
            c.KV = kv;
        }
        if (container.Timeseries) |ts| {
            c.Timeseries = ts;
        }
        if (container.Search) |s| {
            c.Search = s;
        }
        if (container.NoSQL) |n| {
            c.NoSQL = n;
        }
        if (container.Graph) |g| {
            c.Graph = g;
        }
        if (container.defaultFileStore) |fs| {
            c.FileStore = fs;
        }
        // The container stores raw clients as optional pointers. Unconfigured
        // backends stay null on the context.
        c.MQ = container.mqtt;
        c.KF = container.Kafka;
        c.NATS = container.Nats;
        // `PubSub` is a small value, so the context owns a copy. With no backend
        // it holds the unconfigured handle, which fails calls with
        // `error.PubSubNotConfigured`.
        c.PubSub = if (container.pubSub) |ps| ps.* else root.PubSub.unconfigured();
        c.provider = container.authProvider;
    }

    /// Build a request context from an HTTP request and response.
    pub fn init(
        allocator: std.mem.Allocator,
        container: *root.container,
        req: ?*httpz.Request,
        res: *httpz.Response,
    ) !Context {
        var c = Context{
            .allocator = allocator,
            .container = container,
            .io = container.io,
            .request = req,
            .response = res,
            // An HTTP request has no CLI flags, but `cliParam` still needs a
            // valid map. An empty map allocates nothing until an entry is added.
            .params = std.StringHashMap([]const u8).init(allocator),
        };

        try c.initHandles();

        c.otel_span = otel.currentSpan();

        // Parse the inbound W3C Baggage header. Handlers can read or modify
        // members; the outbound service client re-emits them downstream.
        if (c.request) |r| {
            if (r.header("baggage")) |bg| {
                c.baggage = root.baggage.Baggage.parse(allocator, bg);
            }
        }

        return c;
    }

    /// Build a context for CLI, cron and pub/sub use. It derives the same
    /// datasource handles as `init` and needs no HTTP request or response.
    pub fn initCli(allocator: std.mem.Allocator, container: *root.container) !Context {
        var c = Context{
            .allocator = allocator,
            .container = container,
            .io = container.io,
            .params = std.StringHashMap([]const u8).init(allocator),
        };

        try c.initHandles();

        return c;
    }

    /// Return a parsed CLI flag value (e.g. `--name John` gives `"John"`).
    /// Return `null` when the flag was not passed or outside a CLI command.
    pub fn cliParam(self: *Context, name: []const u8) ?[]const u8 {
        return self.params.get(name);
    }

    /// Print to stdout without a trailing newline.
    pub fn print(self: *Context, comptime fmt: []const u8, args: anytype) void {
        const out = std.Io.File.stdout();
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        defer self.allocator.free(msg);
        out.writeStreamingAll(self.io, msg) catch {};
    }

    /// Print a line to stdout.
    pub fn println(self: *Context, comptime fmt: []const u8, args: anytype) void {
        self.print(fmt, args);
        const out = std.Io.File.stdout();
        out.writeStreamingAll(self.io, "\n") catch {};
    }

    /// Access the framework logger.
    pub fn logger(self: *Context) *root.logger {
        return self.container.log;
    }

    /// Log a debug message through the context allocator.
    pub fn debug(self: *Context, message: []const u8) void {
        self.container.log.Debug(self.allocator, message);
    }

    /// Log an info message through the context allocator.
    pub fn info(self: *Context, message: []const u8) void {
        self.container.log.Info(self.allocator, message);
    }

    /// Log a value of any type through the context allocator as info.
    pub fn any(self: *Context, message: anytype) void {
        self.container.log.Any(self.allocator, message);
    }

    /// Log an error message through the context allocator.
    pub fn err(self: *Context, message: []const u8) void {
        self.container.log.Err(self.allocator, message);
    }

    /// Log a warning message through the context allocator.
    pub fn warn(self: *Context, message: []const u8) void {
        self.container.log.Warn(self.allocator, message);
    }

    /// Log a fatal message through the context allocator.
    pub fn fatal(self: *Context, message: []const u8) void {
        self.container.log.Fatal(self.allocator, message);
    }

    /// Full teardown: run `cleanup`, then free the context. Stack-allocated
    /// contexts call `cleanup` only.
    pub fn deinit(self: *Context) void {
        self.cleanup();
        self.allocator.destroy(self);
    }

    /// Tear down a context. HTTP handlers call this via `defer ctx.cleanup()`.
    /// Roll back a transaction this context left open, release its per-request
    /// SQL session, free W3C baggage, and free the CLI parameter map. On DuckDB
    /// and DuckGres every request shares transaction state, so roll back only a
    /// transaction this handle opened. Do not free request-arena memory here:
    /// httpz resets the arena after the handler returns, so freeing it here would
    /// double-free. Safe to call twice: the SQL handle is reset to the
    /// unconfigured one and the parameter map is reinitialized empty.
    pub fn cleanup(self: *Context) void {
        // An open transaction would leak its pinned pool connection when the
        // request arena resets. The per-request session frees before
        // `transaction_conn` is released, and the server-side transaction stays
        // open until timeout. Per-request `rollback` is a no-op with no active
        // transaction.
        const has_sql = self.container.SQL != null or self.container.MySQL != null or
            self.container.SQLite != null or self.container.DuckDB != null or
            self.container.ClickHouse != null or self.container.DuckGres != null;
        if (has_sql) {
            self.SQL.rollback();
            self.releaseSqlSession();
            // Mark the handle torn down so a second cleanup call is a no-op
            // instead of rolling back or freeing a released session.
            self.SQL = root.Datasource.unconfigured();
        }
        if (self.baggage) |*b| {
            b.deinit();
            self.baggage = null;
        }
        self.params.deinit();
        self.params = std.StringHashMap([]const u8).init(self.allocator);
    }

    /// Free a heap-owned per-request Postgres, MySQL or SQLite session. Session
    /// structs allocated from a request arena are released by the allocator's
    /// no-op free; heap contexts (CLI, cron, pubsub, websocket) must free them
    /// here because their allocator outlives the context. DuckDB, DuckGres and
    /// ClickHouse reuse the shared container handle, so never destroy those.
    fn releaseSqlSession(self: *Context) void {
        if (self.SQL.dialect == .none) {
            return;
        }
        const container = self.container;
        if (container.SQL != null) {
            const session: *root.SQL = @ptrCast(@alignCast(self.SQL.ptr));
            self.allocator.destroy(session);
        } else if (container.MySQL != null) {
            const session: *root.MySQL = @ptrCast(@alignCast(self.SQL.ptr));
            self.allocator.destroy(session);
        } else if (container.SQLite != null) {
            if (comptime build_options.sqlite) {
                const session: *root.SQLite = @ptrCast(@alignCast(self.SQL.ptr));
                self.allocator.destroy(session);
            }
        }
    }

    /// Return the W3C trace id of the service request. Use the inbound
    /// `traceparent` trace id when present; otherwise fall back to the
    /// correlation id, which tracz generates in trace-id shape.
    pub fn trace(self: *Context) ?[]const u8 {
        if (self.request) |r| {
            if (r.header("traceparent")) |tp| {
                if (tp.len >= 35 and tp[0] == '0' and tp[1] == '0' and tp[2] == '-') {
                    return tp[3..35];
                }
            }
            return r.headers.get("X-Correlation-ID");
        }
        return null;
    }

    /// Return the correlation id of the request.
    pub fn getCorrelationID(self: *Context) ?[]const u8 {
        if (self.request) |r| {
            return r.headers.get("X-Correlation-ID");
        }
        return null;
    }

    /// Return the active OpenTelemetry span for this request, or null when OTel
    /// is disabled or outside a request.
    pub fn span(self: *Context) ?otel.ActiveSpan {
        return self.otel_span;
    }

    /// Start a child span under the active request span. Returns null when OTel
    /// is disabled. The caller must `defer span.deinit()` and call
    /// `ctx.endSpan(&span)` when the work completes.
    pub fn startChildSpan(self: *Context, name: []const u8) !?otel.Span {
        return self.container.otel.startChildSpan(self.allocator, name, .Internal);
    }

    /// End a span from `startChildSpan` and run processors and exporters.
    pub fn endSpan(self: *Context, sp: *otel.Span) void {
        self.container.otel.endSpan(sp);
    }

    /// Return the basic auth username, or `null` when the request has no auth
    /// header. An empty username is distinct from `null`.
    pub fn getUsername(self: *Context) !?[]const u8 {
        const req = self.request orelse return null;
        const header = req.header(constants.AUTH_HEADER) orelse return null;
        return try self.container.authProvider.retrieveUserName(self.allocator, header);
    }

    /// Return parsed basic auth claims, or `null` when there is no request or
    /// auth header. Guard instead of `.?` so a missing header is `null`.
    pub fn getAuthClaims(self: *Context) !?jwtClaims {
        const req = self.request orelse return null;
        const header = req.header(constants.AUTH_HEADER) orelse return null;
        return try self.container.authProvider.retrieveClaims(self.allocator, header);
    }

    /// Return the API key, or `null` when the request has no API-key header.
    pub fn getAuthKey(self: *Context) !?[]const u8 {
        const req = self.request orelse return null;
        return req.header(constants.APIKEY_HEADER);
    }

    /// Return a registered HTTP service client by name.
    pub fn getService(self: *Context, svc: []const u8) ?*zeroClient {
        const services = self.container.services orelse return null;
        return services.get(svc);
    }

    /// Look up a named KV store from `App.addKVStore`. The default store is also
    /// available as `ctx.KV`.
    pub fn getKVStore(self: *Context, name: []const u8) ?*root.KVStore {
        return self.container.kvStores.get(name);
    }

    /// Look up a named file store from `App.addFileStore`. The default store is
    /// also available as `ctx.FileStore`.
    pub fn getFileStore(self: *Context, name: []const u8) ?*root.FileStore {
        return self.container.fileStores.get(name);
    }

    /// Look up a named SQL datasource from `App.addSQL`. The default datasource
    /// is also available as `ctx.SQL` and under the `"default"` key.
    pub fn getSQL(self: *Context, name: []const u8) ?root.Datasource {
        return self.container.sqlStores.get(name);
    }

    /// Look up a named pub/sub backend from `App.addPubSub`. The default backend
    /// is also available as `ctx.PubSub` and under the `"default"` key.
    pub fn getPubSub(self: *Context, name: []const u8) ?*root.PubSub {
        return self.container.pubSubBackends.get(name);
    }

    /// Return an uploaded file from a `multipart/form-data` request, or `null`
    /// when no field has that name. The `data` slice is arena-owned and valid
    /// only for the request. Copy it to persist.
    pub fn getFile(self: *Context, field: []const u8) !?root.UploadedFile {
        const form = try self.request.?.multiFormData();
        const f = form.get(field) orelse return null;
        // Keep only the basename so a client filename such as `../../etc/x`
        // cannot become a traversal key when the caller saves it.
        const raw_name = f.filename orelse "";
        const safe_name = std.fs.path.basename(raw_name);
        return root.UploadedFile{
            .data = f.value,
            .filename = safe_name,
            .size = f.value.len,
        };
    }

    /// Stream a local file to the client as a download. Set `Content-Type` from
    /// the extension and `Content-Disposition` to attachment. The file contents
    /// use `ctx.allocator`.
    pub fn file(self: *Context, path: []const u8) !void {
        const fh = try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer fh.close(self.io);

        var rbuf: [8192]u8 = undefined;
        var reader = fh.reader(self.io, &rbuf);
        const data = try reader.interface.allocRemainingAlignedSentinel(
            self.allocator,
            std.Io.Limit.limited(constants.DEFAULT_REQUEST_BODY_LIMIT_BYTES),
            std.mem.Alignment.@"1",
            null,
        );
        self.response.header("content-type", mimeForPath(path));

        const name = std.fs.path.basename(path);
        const disp = try std.fmt.allocPrint(
            self.allocator,
            "attachment; filename=\"{s}\"",
            .{name},
        );
        self.response.header("content-disposition", disp);
        self.response.setStatus(.ok);

        // Write the body through the response writer, not `response.body`. The
        // slice is request-arena owned and would be freed before httpz flushes
        // `response.body` to the socket.
        const w = self.response.writer();
        try w.writeAll(data);
    }

    /// Read a file from a named file store. The returned slice is request-arena
    /// owned and valid until the request ends. Assign it to `ctx.response.body`
    /// directly; do not free it.
    pub fn getFileFromStore(self: *Context, name: []const u8, key: []const u8) !?[]const u8 {
        const store = self.getFileStore(name) orelse return error.FileStoreNotFound;
        return try store.get(self, key);
    }

    /// Write `data` to a named file store under `key`.
    pub fn saveFileToStore(self: *Context, name: []const u8, key: []const u8, data: []const u8) !void {
        const store = self.getFileStore(name) orelse return error.FileStoreNotFound;
        try store.create(self, key, data);
    }

    /// Delete `key` from a named file store.
    pub fn deleteFileFromStore(self: *Context, name: []const u8, key: []const u8) !void {
        const store = self.getFileStore(name) orelse return error.FileStoreNotFound;
        try store.delete(self, key);
    }

    fn mimeForPath(path: []const u8) []const u8 {
        const ext = std.fs.path.extension(path);
        if (ext.len == 0) return "application/octet-stream";
        const map = [_]struct { ext: []const u8, mime: []const u8 }{
            .{ .ext = ".txt", .mime = "text/plain" },
            .{ .ext = ".html", .mime = "text/html" },
            .{ .ext = ".htm", .mime = "text/html" },
            .{ .ext = ".css", .mime = "text/css" },
            .{ .ext = ".js", .mime = "application/javascript" },
            .{ .ext = ".json", .mime = "application/json" },
            .{ .ext = ".csv", .mime = "text/csv" },
            .{ .ext = ".png", .mime = "image/png" },
            .{ .ext = ".jpg", .mime = "image/jpeg" },
            .{ .ext = ".jpeg", .mime = "image/jpeg" },
            .{ .ext = ".gif", .mime = "image/gif" },
            .{ .ext = ".webp", .mime = "image/webp" },
            .{ .ext = ".svg", .mime = "image/svg+xml" },
            .{ .ext = ".pdf", .mime = "application/pdf" },
            .{ .ext = ".zip", .mime = "application/zip" },
            .{ .ext = ".xml", .mime = "application/xml" },
            .{ .ext = ".bin", .mime = "application/octet-stream" },
        };
        for (map) |m| {
            if (std.ascii.eqlIgnoreCase(m.ext, ext)) return m.mime;
        }
        return "application/octet-stream";
    }

    /// Return true when a pub/sub backend is configured.
    pub fn getPubSubAvailability(self: *Context) bool {
        if (self.container.pubSub == null) {
            return false;
        }
        return true;
    }

    /// Return the registered pub/sub client, or `error.PubSubNotConfigured`
    /// when no backend is configured. Check `getPubSubAvailability` first.
    pub fn getPublisher(self: *Context) !*root.PubSub {
        return self.container.pubSub orelse error.PubSubNotConfigured;
    }

    /// Return the registered pub/sub subscriber client, or
    /// `error.PubSubNotConfigured` when no backend is configured.
    pub fn getSubscriber(self: *Context) !*root.PubSub {
        return self.container.pubSub orelse error.PubSubNotConfigured;
    }

    /// Write `data` as `{ "data": ... }` JSON with status 200.
    pub fn json(self: *Context, data: anytype) !void {
        self.response.setStatus(.ok);
        try self.response.json(.{
            .data = data,
        }, .{});
    }

    /// Issue a 3xx redirect. Defaults to 302 Found; use `redirectWith` for an
    /// explicit status (e.g. `.moved_permanently`, `.see_other`,
    /// `.temporary_redirect`).
    pub fn redirect(self: *Context, url: []const u8) void {
        self.redirectWith(std.http.Status.found, url);
    }

    pub fn redirectWith(self: *Context, status: std.http.Status, url: []const u8) void {
        self.response.setStatus(status);
        self.response.header("Location", url);
    }

    /// Parse the incoming request JSON into `T`. Returns `null` when the body is
    /// absent. Unknown fields are ignored.
    pub fn bind(self: *Context, comptime T: type) !?T {
        const b = self.request.?.body() orelse return null;
        return try std.json.parseFromSliceLeaky(T, self.allocator, b, .{ .ignore_unknown_fields = true });
    }

    /// Decode an `application/x-protobuf` request body into `T`, a generated
    /// protobuf message that exposes `decode`. Decoding uses the request arena,
    /// released at request end.
    pub fn bindProto(self: *Context, comptime T: type) !?T {
        const b = self.request.?.body() orelse return null;
        var reader: std.Io.Reader = .fixed(b);
        return try T.decode(&reader, self.allocator);
    }

    /// Serialize `data` (a protobuf message that exposes `encode`) into the
    /// response with `Content-Type: application/x-protobuf`.
    pub fn protobuf(self: *Context, data: anytype) !void {
        var w: std.Io.Writer.Allocating = .init(self.allocator);
        try data.encode(&w.writer, self.allocator);
        self.response.body = w.written();
        self.response.header("content-type", "application/x-protobuf");
        self.response.setStatus(.ok);
    }

    /// Write a serialized XML string to the response with
    /// `Content-Type: application/xml`. The writer copies `body` immediately, so
    /// arena-backed memory is safe to pass.
    pub fn xml(self: *Context, body: []const u8) !void {
        self.response.setStatus(.ok);
        self.response.header("content-type", "application/xml");
        try self.response.writer().writeAll(body);
    }

    /// Run a GraphQL query against the resolver roots and write a
    /// `Content-Type: application/json` `{ data, errors }` response.
    /// `mutation_root` can be null when the operation is always a query.
    pub fn graphql(
        self: *Context,
        comptime Query: type,
        comptime Mutation: ?type,
        query_root: *const Query,
        mutation_root: ?*const anyopaque,
    ) !void {
        try gql.handle(self, Query, Mutation, query_root, mutation_root);
    }

    /// Return a path parameter, or an empty string when the name is absent.
    pub fn param(self: *Context, name: []const u8) []const u8 {
        const value = self.request.?.param(name);
        if (value == null) {
            return "";
        }

        return value.?;
    }
};

/// Build a valid `httpz.Response` for non-HTTP contexts (cron jobs, pub/sub
/// dispatch) so `Context` never holds an undefined response pointer. The
/// response accessors these contexts use (`setStatus`, `body`, `header`, `json`,
/// `writer`) touch only `status`, `body`, `headers` and an allocating buffer;
/// none touch the socket. A synthetic connection with only `res_state`
/// initialized is sufficient. `allocator` owns the response and its connection.
pub fn makeSyntheticResponse(allocator: std.mem.Allocator) !*httpz.Response {
    const conn = try allocator.create(httpz.HTTPConn);
    conn.res_state = try httpz.Response.State.init(allocator, &httpz.Config.Response{});
    const res = try allocator.create(httpz.Response);
    res.* = httpz.Response.init(allocator, conn);
    return res;
}

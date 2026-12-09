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
    // Handles come in three kinds, and the type says which:
    //
    //   * Always safe to call: `SQL` and `PubSub`. When the app wired no such
    //     backend, every call returns `error.SQLNotConfigured` or
    //     `error.PubSubNotConfigured`.
    //   * Null until their backend is configured: the optional stores (`KV`,
    //     `FileStore`, ...) and the raw pub/sub clients (`MQ`, `KF`, `NATS`).
    //     `request` is null outside an HTTP request.
    //   * Set by the constructor that builds the context: `response`, `io`,
    //     `params` and the rest (`init` for HTTP, `initCli` for cron, pub/sub
    //     and CLI).
    //
    // Handle fields are PascalCase (`SQL`, `KV`, `FileStore`, `PubSub`) because
    // each is named after the backend it reaches, the same way that backend's
    // type is named. Methods are camelCase (`getSQL`, `getFileStore`).

    // Null outside an HTTP request (cron jobs, pub/sub message handlers, CLI).
    // Code that reads it must guard on null instead of assuming a request.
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
    /// Raw per-backend clients. `null` unless that backend is configured.
    /// `PubSub` is the backend-independent way to publish and subscribe.
    MQ: ?*root.MQTT = null,
    KF: ?*root.kafka = null,
    NATS: ?*root.nats = null,

    /// Unified pub/sub handle for the backend wired from `PUBSUB_BACKEND`.
    /// Always safe to call: `publish` and `subscribe` return
    /// `error.PubSubNotConfigured` when no backend is configured.
    PubSub: root.PubSub = undefined,
    message: ?root.pubsubInterface.Message = null,

    wsMessage: ?[]const u8 = null,
    /// Set before a websocket handler runs. Undefined in every other context.
    wsClient: *root.httpz.websocket.Conn = undefined,
    action: *const fn (*root.Context) anyerror!void = undefined,

    /// CLI command parameters parsed from argv (e.g. `--name John` -> "John").
    /// Read with `cliParam`. The map is empty (never allocated) outside a CLI
    /// command, where no flags are parsed.
    params: std.StringHashMap([]const u8) = undefined,

    /// Active OpenTelemetry span for this request (set by the `tracz` middleware
    /// before dispatch). Null when OTel is disabled (no endpoint) or outside a request.
    otel_span: ?otel.ActiveSpan = null,

    /// W3C Baggage parsed from the inbound `baggage` header. Handlers read and
    /// mutate members; the outbound service client re-serializes them onto
    /// downstream calls. Null when no baggage header was present.
    baggage: ?root.baggage.Baggage = null,

    /// Shared wiring used by both `init` (HTTP request) and `initCli` (CLI /
    /// cron / pub/sub): the per-request SQL session and the optional service
    /// handles. Keeping it in one place means the two entry points cannot
    /// drift apart — a shared Postgres datasource here would let two
    /// concurrent handlers share a transaction connection.
    fn initHandles(c: *Context) !void {
        const container = c.container;
        if (container.SQL != null) {
            // Postgres: hand each request its own session that borrows the
            // shared (thread-safe) connection pool but isolates transaction_conn
            // /lastId/rows so concurrent requests can't share a transaction or
            // clobber each other's last-insert-id.
            const session = try root.SQL.createSession(c.allocator, container.SQL.?);
            c.SQL = root.Datasource.init(
                session,
                .postgres,
                container.datasource.breaker,
                container.metricz,
            );
        } else if (container.MySQL != null) {
            // MySQL: same per-request session model as Postgres. Each request
            // borrows a pooled connection (pinned for transactions) so
            // concurrent requests never share a socket or a transaction.
            const session = try root.MySQL.createSession(c.allocator, container.MySQL.?);
            c.SQL = root.Datasource.init(session, .mysql, container.datasource.breaker, container.metricz);
        } else if (container.SQLite != null) {
            if (comptime build_options.sqlite) {
                // SQLite has a real connection pool now: each request borrows a
                // connection per call, so WAL readers run alongside a writer and
                // last-id/rows state stays isolated to this session.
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
            // These backends still reuse a single shared connection; the
            // per-request session does not apply to them.
            c.SQL = container.datasource;
        } else {
            // No SQL backend is wired. Give the handler a handle that fails with
            // `error.SQLNotConfigured` instead of an undefined backend pointer.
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
        // The container already stores the raw clients as optional pointers, so
        // a backend that is not configured simply stays `null` on the context.
        c.MQ = container.mqtt;
        c.KF = container.Kafka;
        c.NATS = container.Nats;
        // `PubSub` is a small value (backend pointer, vtable, one flag), so the
        // context owns a copy. With no backend it holds the unconfigured handle,
        // which fails every call with `error.PubSubNotConfigured`.
        c.PubSub = if (container.pubSub) |ps| ps.* else root.PubSub.unconfigured();
        c.provider = container.authProvider;
    }

    /// initialize context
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
            // An HTTP request carries no CLI flags, but `cliParam` must still
            // read a valid (empty) map. An empty map allocates nothing until a
            // value is put into it, so nothing needs freeing at request end.
            .params = std.StringHashMap([]const u8).init(allocator),
        };

        try c.initHandles();

        c.otel_span = otel.currentSpan();

        // Parse the inbound W3C Baggage header so handlers can read/modify
        // members and the outbound service client re-emits them downstream.
        if (c.request) |r| {
            if (r.header("baggage")) |bg| {
                c.baggage = root.baggage.Baggage.parse(allocator, bg);
            }
        }

        return c;
    }

    /// Initialize a context for CLI / non-HTTP use. Derives the same datasource
    /// handles as `init` but requires no httpz Request/Response.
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

    /// Get a parsed CLI flag value (e.g. `--name John` -> cliParam("name") == "John").
    /// Returns `null` for a flag that was not passed, and always outside a CLI
    /// command, where no flags are parsed.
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

    /// log debug message through context allocator
    pub fn debug(self: *Context, message: []const u8) void {
        self.container.log.Debug(self.allocator, message);
    }

    /// log info message through context allocator
    pub fn info(self: *Context, message: []const u8) void {
        self.container.log.Info(self.allocator, message);
    }

    /// log info message of anytype through context allocator
    pub fn any(self: *Context, message: anytype) void {
        self.container.log.Any(self.allocator, message);
    }

    /// log error message through context allocator
    pub fn err(self: *Context, message: []const u8) void {
        self.container.log.Err(self.allocator, message);
    }

    /// log warn message through context allocator
    pub fn warn(self: *Context, message: []const u8) void {
        self.container.log.Warn(self.allocator, message);
    }

    /// log fatal message through context allocator
    pub fn fatal(self: *Context, message: []const u8) void {
        self.container.log.Fatal(self.allocator, message);
    }

    /// Full teardown: run the request cleanup first so an open transaction is
    /// rolled back, then release the context itself. Callers that only need to
    /// end a request (stack-allocated contexts) use `cleanup` directly.
    pub fn deinit(self: *Context) void {
        self.cleanup();
        self.allocator.destroy(self);
    }

    /// Tear down a request context. Called via `defer ctx.cleanup()` at the end of
    /// each HTTP handler. Rolls back a transaction this request left open, so a
    /// handler error can't leak one onto a pooled connection, and frees the W3C
    /// baggage. On DuckDB and DuckGres, where every request shares the backend's
    /// transaction state, only a transaction this request opened is rolled back.
    /// The request arena is reset by httpz after the handler returns, which
    /// frees the per-request SQL session and every arena allocation, so we must not
    /// free those here (doing so would double-free). Replaces the old
    /// `defer req.arena.destroy(&ctx)`, which destroyed the on-stack `ctx` value
    /// through the arena
    pub fn cleanup(self: *Context) void {
        // An open transaction would otherwise leak its pinned pool connection:
        // the per-request SQL session is freed when the request arena resets,
        // so `transaction_conn` is never released and the server-side
        // transaction stays open until it times out. For the per-request
        // sessions `rollback` is a no-op when no transaction is active.
        const has_sql = self.container.SQL != null or self.container.MySQL != null or
            self.container.SQLite != null or self.container.DuckDB != null or
            self.container.ClickHouse != null or self.container.DuckGres != null;
        if (has_sql) {
            self.SQL.rollback();
        }
        if (self.baggage) |*b| {
            b.deinit();
            self.baggage = null;
        }
    }

    /// Returns the W3C trace id of the service request. When an inbound
    /// `traceparent` is present its 32-hex trace id is used; otherwise fall back
    /// to the correlation id, which tracz generates in the same trace-id shape.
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

    /// returns correlationID of the request
    pub fn getCorrelationID(self: *Context) ?[]const u8 {
        if (self.request) |r| {
            return r.headers.get("X-Correlation-ID");
        }
        return null;
    }

    /// Returns the active OpenTelemetry span handle for this request, or null when
    /// OTel is disabled (no endpoint) or outside a request context.
    pub fn span(self: *Context) ?otel.ActiveSpan {
        return self.otel_span;
    }

    /// Start a child span parented to the active request span. Returns the span
    /// (or null when OTel is disabled). Caller must `defer span.deinit()` and
    /// call `ctx.endSpan(&span)` when the work completes.
    pub fn startChildSpan(self: *Context, name: []const u8) !?otel.Span {
        return self.container.otel.startChildSpan(self.allocator, name, .Internal);
    }

    /// End a span started via `startChildSpan` (runs processors/exporters).
    pub fn endSpan(self: *Context, sp: *otel.Span) void {
        self.container.otel.endSpan(sp);
    }

    /// Returns the basic auth username, or `null` when the request carries no
    /// auth header — distinct from an authenticated but empty username.
    pub fn getUsername(self: *Context) !?[]const u8 {
        const req = self.request orelse return null;
        const header = req.header(constants.AUTH_HEADER) orelse return null;
        return try self.container.authProvider.retrieveUserName(self.allocator, header);
    }

    /// Returns the parsed basic auth claims, or `null` when there is no request
    /// or auth header. Guards instead of `.?` so a missing header is a clean
    /// `null`, not a panic.
    pub fn getAuthClaims(self: *Context) !?jwtClaims {
        const req = self.request orelse return null;
        const header = req.header(constants.AUTH_HEADER) orelse return null;
        return try self.container.authProvider.retrieveClaims(self.allocator, header);
    }

    /// Returns the api key, or `null` when the request carries no api-key header.
    pub fn getAuthKey(self: *Context) !?[]const u8 {
        const req = self.request orelse return null;
        return req.header(constants.APIKEY_HEADER);
    }

    /// returns registered http service
    pub fn getService(self: *Context, svc: []const u8) ?*zeroClient {
        return self.container.services.?.get(svc);
    }

    /// Look up a named KV store registered via `App.addKVStore`. The default
    /// store (e.g. Redis when configured) is also available as `ctx.KV`.
    pub fn getKVStore(self: *Context, name: []const u8) ?*root.KVStore {
        return self.container.kvStores.get(name);
    }

    /// Look up a named file store registered via `App.addFileStore`. The default
    /// store (the `local` backend when `FILE_STORE_ROOT` is configured) is also
    /// available as `ctx.FileStore`.
    pub fn getFileStore(self: *Context, name: []const u8) ?*root.FileStore {
        return self.container.fileStores.get(name);
    }

    /// Look up a named SQL datasource registered via `App.addSQL`. The default
    /// datasource (wired from `DB_*`/`SQL_*` config) is also available as
    /// `ctx.SQL` and under the `"default"` key.
    pub fn getSQL(self: *Context, name: []const u8) ?root.Datasource {
        return self.container.sqlStores.get(name);
    }

    /// Look up a named pub/sub backend registered via `App.addPubSub`. The default
    /// backend (wired from `PUBSUB_BACKEND`) is also available as `ctx.PubSub`
    /// and under the `"default"` key.
    pub fn getPubSub(self: *Context, name: []const u8) ?*root.PubSub {
        return self.container.pubSubBackends.get(name);
    }

    /// Returns an uploaded file from a `multipart/form-data` request, or `null`
    /// if no field with that name was submitted. The `data` slice is valid only
    /// for the lifetime of the request (arena-owned) — copy it to persist.
    pub fn getFile(self: *Context, field: []const u8) !?root.UploadedFile {
        const form = try self.request.?.multiFormData();
        const f = form.get(field) orelse return null;
        // Keep only the basename: a client-supplied filename like `../../etc/x`
        // must never become a traversal key when the caller saves it to a store
        const raw_name = f.filename orelse "";
        const safe_name = std.fs.path.basename(raw_name);
        return root.UploadedFile{
            .data = f.value,
            .filename = safe_name,
            .size = f.value.len,
        };
    }

    /// Streams a local file to the client as a download, setting
    /// `Content-Type` (from the extension) and a `Content-Disposition`
    /// attachment header. The file contents are allocated with `ctx.allocator`.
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

        // Write the body through the response writer (not `response.body`): the
        // returned slice is request-arena owned and would be freed before httpz
        // flushes `response.body` to the socket.
        const w = self.response.writer();
        try w.writeAll(data);
    }

    /// Reads a file from a named file store. The returned slice is allocated
    /// from the request arena and is valid for the lifetime of the handler (it is
    /// freed when the request ends) — assign it to `ctx.response.body` directly
    /// rather than freeing it yourself.
    pub fn getFileFromStore(self: *Context, name: []const u8, key: []const u8) !?[]const u8 {
        const store = self.getFileStore(name) orelse return error.FileStoreNotFound;
        return try store.get(self, key);
    }

    /// Writes `data` to a named file store under `key`.
    pub fn saveFileToStore(self: *Context, name: []const u8, key: []const u8, data: []const u8) !void {
        const store = self.getFileStore(name) orelse return error.FileStoreNotFound;
        try store.create(self, key, data);
    }

    /// Deletes `key` from a named file store.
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

    /// checks availability of the pubsub service
    pub fn getPubSubAvailability(self: *Context) bool {
        if (self.container.pubSub == null) {
            return false;
        }
        return true;
    }

    /// retrieves registered pubsub client, or `error.PubSubNotConfigured` when
    /// no pub/sub backend is configured (check `getPubSubAvailability` first).
    pub fn getPublisher(self: *Context) !*root.PubSub {
        return self.container.pubSub orelse error.PubSubNotConfigured;
    }

    /// retrieves registered pub/sub subscriber client, or
    /// `error.PubSubNotConfigured` when no pub/sub backend is configured.
    pub fn getSubscriber(self: *Context) !*root.PubSub {
        return self.container.pubSub orelse error.PubSubNotConfigured;
    }

    /// packs response in custom json to respond
    pub fn json(self: *Context, data: anytype) !void {
        self.response.setStatus(.ok);
        try self.response.json(.{
            .data = data,
        }, .{});
    }

    /// Issues a 3xx redirect. Defaults to 302 Found; use redirectWith for an
    /// explicit status (e.g..moved_permanently /.see_other /.temporary_redirect).
    pub fn redirect(self: *Context, url: []const u8) void {
        self.redirectWith(std.http.Status.found, url);
    }

    pub fn redirectWith(self: *Context, status: std.http.Status, url: []const u8) void {
        self.response.setStatus(status);
        self.response.header("Location", url);
    }

    /// transforms incoming request json to comptime type
    pub fn bind(self: *Context, comptime T: type) !?T {
        const b = self.request.?.body() orelse return null;
        return try std.json.parseFromSliceLeaky(T, self.allocator, b, .{ .ignore_unknown_fields = true });
    }

    /// transforms an incoming protobuf request body (application/x-protobuf) into
    /// the comptime type `T` (a generated protobuf message exposing `decode`).
    /// Decoding uses the per-request arena allocator, released at request end.
    pub fn bindProto(self: *Context, comptime T: type) !?T {
        const b = self.request.?.body() orelse return null;
        var reader: std.Io.Reader = .fixed(b);
        return try T.decode(&reader, self.allocator);
    }

    /// serializes `data` (a protobuf message exposing `encode`) into the response
    /// body with `Content-Type: application/x-protobuf`.
    pub fn protobuf(self: *Context, data: anytype) !void {
        var w: std.Io.Writer.Allocating = .init(self.allocator);
        try data.encode(&w.writer, self.allocator);
        self.response.body = w.written();
        self.response.header("content-type", "application/x-protobuf");
        self.response.setStatus(.ok);
    }

    /// writes a raw, already-serialized XML string to the response with
    /// `Content-Type: application/xml`. The caller owns `body` (it is copied
    /// into the response buffer immediately via the writer, so arena-backed
    /// memory is safe to pass).
    pub fn xml(self: *Context, body: []const u8) !void {
        self.response.setStatus(.ok);
        self.response.header("content-type", "application/xml");
        try self.response.writer().writeAll(body);
    }

    /// Executes a GraphQL query against the given resolver root(s) and writes a
    /// `Content-Type: application/json` `{ data, errors }` response.
    /// `mutation_root` may be null when the operation is always a query.
    pub fn graphql(
        self: *Context,
        comptime Query: type,
        comptime Mutation: ?type,
        query_root: *const Query,
        mutation_root: ?*const anyopaque,
    ) !void {
        try gql.handle(self, Query, Mutation, query_root, mutation_root);
    }

    /// returns if path param exist
    pub fn param(self: *Context, name: []const u8) []const u8 {
        const value = self.request.?.param(name);
        if (value == null) {
            return "";
        }

        return value.?;
    }
};

/// Build a valid `httpz.Response` for non-HTTP contexts (cron jobs, pub/sub
/// subscriber dispatch) so `Context` never carries an undefined response pointer
///. The response accessors these contexts use — `setStatus`, `body`,
/// `header`, `json`, `writer` — only read `status`, `body`, `headers`, and an
/// allocating buffer; none touch the socket, so a synthetic connection with only
/// `res_state` initialized is sufficient. The returned response (and its backing
/// connection) is owned by `allocator` and freed when that allocator is released.
pub fn makeSyntheticResponse(allocator: std.mem.Allocator) !*httpz.Response {
    const conn = try allocator.create(httpz.HTTPConn);
    conn.res_state = try httpz.Response.State.init(allocator, &httpz.Config.Response{});
    const res = try allocator.create(httpz.Response);
    res.* = httpz.Response.init(allocator, conn);
    return res;
}

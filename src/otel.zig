const std = @import("std");
const root = @import("zero.zig");
const sdk = @import("opentelemetry-sdk");

const api = sdk.api;
const trace_api = api.trace;

pub const Span = trace_api.Span;
pub const SpanContext = trace_api.SpanContext;
pub const TraceID = trace_api.TraceID;
pub const SpanID = trace_api.SpanID;
pub const TraceFlags = trace_api.TraceFlags;
pub const SpanKind = trace_api.SpanKind;
pub const Status = trace_api.Status;

const InstrumentationScope = sdk.InstrumentationScope;
const Context = api.context.Context;
const EnvMap = std.process.Environ.Map;
pub const log = std.log.scoped(.otel);

/// Allocation-free handle to the active span. Carries only what is needed to
/// parent a new span: trace/span IDs and flags. The SDK-owned `TraceState` is
/// omitted because v1 does not emit W3C tracestate.
pub const ActiveSpan = struct {
    trace_id: TraceID,
    span_id: SpanID,
    trace_flags: TraceFlags,
    is_remote: bool = false,
};

/// App-wide OpenTelemetry provider. When `enabled` is false, every method is a
/// no-op and no SDK objects are allocated. Disabled OTel costs nothing.
pub const Provider = struct {
    enabled: bool = false,

    config: ?*sdk.otlp.ConfigOptions = null,
    allocator: std.mem.Allocator = undefined,
    io: std.Io = undefined,

    /// Narrow `OTEL_*` env map, resolved through the framework config. Built in
    /// `init` and owned for the provider's lifetime.
    otel_env: EnvMap = undefined,

    server_scope: InstrumentationScope = undefined,
    prng: ?*std.Random.DefaultPrng = null,
    tracer_provider: ?*sdk.trace.TracerProvider = null,
    tracer: ?*trace_api.TracerImpl = null,
    otlp_exporter: ?*sdk.trace.OTLPExporter = null,
    batch_processor: ?*sdk.trace.BatchingProcessor = null,

    logger: ?*sdk.logs.Logger = null,
    logger_provider: ?*sdk.logs.LoggerProvider = null,
    log_processor: ?*sdk.logs.BatchingLogRecordProcessor = null,
    log_exporter: ?*sdk.logs.OTLPExporter = null,
    log_config: ?*sdk.otlp.ConfigOptions = null,

    /// Build the provider. `cfg` is the framework config. The SDK reads its
    /// settings from an `EnvMap`, but it receives only the `OTEL_*` subset
    /// resolved through `cfg`, not the full process environment. When `enabled`
    /// is false, the returned provider is inert.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, cfg: *root.config, enabled: bool) !Provider {
        var p: Provider = .{
            .enabled = enabled,
            .allocator = allocator,
            .io = io,
        };

        if (!enabled) {
            return p;
        }

        // OTel provider state lives for the process lifetime. `shutdown` does
        // not free the SDK structs because a background export fiber may still
        // be unwinding; the OS reclaims them at exit. Allocating them with the
        // app's tracking allocator makes `detectLeaks()` flag them at shutdown.
        // Use `c_allocator` (libc malloc/free) instead: it is non-tracking, so
        // the DebugAllocator never sees it, and it still frees per-flush batch
        // buffers during operation. Per-request spans still use the tracked
        // `allocator`.
        const la = std.heap.c_allocator;

        // Narrow, config-resolved env map for the SDK. This limits the OTel SDK
        // to `OTEL_*` keys (with `.env` and env overrides), not the full process
        // environment.
        p.otel_env = try cfg.getEnvironSubset(la, "OTEL_");

        // Make the SDK honor `OTEL_*` config (service.name resource, sampler,
        // propagators, resource attributes). Derive service.name from APP_NAME so
        // no new config keys are required.
        if (sdk.config.Configuration.get() == null) {
            if (p.otel_env.get("OTEL_SERVICE_NAME") == null) {
                const app_name = try la.dupe(u8, cfg.getOrDefault("APP_NAME", "zero"));
                try p.otel_env.put("OTEL_SERVICE_NAME", app_name);
            }
            const configuration = try sdk.config.Configuration.init(la, io, &p.otel_env);
            sdk.config.Configuration.set(configuration);
        }

        // Seed the ID generator from the monotonic clock. Use std.Io.Timestamp
        // (portable monotonic nanoseconds), not platform-specific clock_gettime,
        // so this compiles on Linux and macOS.
        const mono = std.Io.Timestamp.now(io, .awake);
        const seed: u64 = @as(u64, @intCast(mono.nanoseconds));

        // The ID generator stores a `std.Random` interface that points at `prng`.
        // Heap-allocate `prng` so it lives for the provider's whole lifetime.
        p.prng = try la.create(std.Random.DefaultPrng);
        p.prng.?.* = std.Random.DefaultPrng.init(seed);
        const id_generator = sdk.trace.IDGenerator{ .Random = sdk.trace.RandomIDGenerator.init(p.prng.?.random()) };

        p.tracer_provider = try sdk.trace.TracerProvider.init(la, io, id_generator);
        p.config = try sdk.otlp.ConfigOptions.init(la, &p.otel_env);
        p.otlp_exporter = try sdk.trace.OTLPExporter.init(la, io, p.config.?);
        p.batch_processor = try sdk.trace.BatchingProcessor.init(la, io, p.otlp_exporter.?.asSpanExporter(), .{});

        try p.tracer_provider.?.addSpanProcessor(p.batch_processor.?.asSpanProcessor());

        p.server_scope = .{
            .name = "zero",
            .version = root.constants.FRAMEWORK_VERSION,
            .schema_url = "https://opentelemetry.io/schemas/1.21.0",
        };
        p.tracer = try p.tracer_provider.?.getTracer(p.server_scope);

        // Logs: a parallel OTLP exporter alongside the existing stdout writer.
        // When no collector is reachable, the background exporter logs and drops
        // records. The app still logs locally.
        p.log_config = try sdk.otlp.ConfigOptions.init(la, &p.otel_env);
        p.log_exporter = try sdk.logs.OTLPExporter.init(la, io, p.log_config.?);
        p.log_processor = try sdk.logs.BatchingLogRecordProcessor.init(
            la,
            io,
            p.log_exporter.?.asLogRecordExporter(),
            .{},
        );
        p.logger_provider = try sdk.logs.LoggerProvider.init(la, io, null);
        try p.logger_provider.?.addLogRecordProcessor(p.log_processor.?.asLogRecordProcessor());
        p.logger = try p.logger_provider.?.getLogger(p.server_scope);
        active_log_logger = p.logger;
        logs_export_enabled = true;

        // OTEL_EXPORTER_OTLP_AUTH_HEADER is a bare credential such as
        // "Bearer <token>"; map it to the `Authorization` header.
        // OTEL_EXPORTER_OTLP_HEADERS holds raw "Key=Value,..." custom headers.
        try applyOtlpHeaders(la, cfg, p.config.?);

        try applyOtlpHeaders(la, cfg, p.log_config.?);

        return p;
    }

    // Read OTLP auth and custom headers from the framework config and install
    // them on a ConfigOptions instance. The SDK exporter consumes
    // `config.headers` on every send. The provider's non-tracking lifetime
    // allocator (`la` = c_allocator) owns the result, so it is not freed
    // explicitly; the OS reclaims it at exit.
    fn applyOtlpHeaders(allocator: std.mem.Allocator, cfg: *root.config, config: *sdk.otlp.ConfigOptions) !void {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        // Map a bare credential to `Authorization: <value>`.
        const auth = cfg.getOrDefault("OTEL_EXPORTER_OTLP_AUTH_HEADER", "");
        if (auth.len > 0) {
            try buf.appendSlice(allocator, "Authorization=");
            try buf.appendSlice(allocator, auth);
        }

        // Add raw custom headers ("Key=Value,...").
        const headers = cfg.getOrDefault("OTEL_EXPORTER_OTLP_HEADERS", "");
        if (headers.len > 0) {
            if (buf.items.len > 0) {
                try buf.append(allocator, ',');
            }
            try buf.appendSlice(allocator, headers);
        }

        if (buf.items.len == 0) return;

        config.headers = try buf.toOwnedSlice(allocator);
    }

    /// Flush in-flight telemetry and stop background exporters. Safe to call
    /// once. Called from App.run teardown after the HTTP server thread joins, so
    /// it must not block forever. Signal both processors to stop (cancel and
    /// await export tasks) and stop log export, then return. Do not free SDK
    /// structs or arenas here: a background export fiber may still be unwinding,
    /// and freeing its arena corrupts the heap. The OS reclaims them at exit.
    pub fn shutdown(self: *Provider) void {
        if (!self.enabled) {
            return;
        }

        // Traces: stop the background export task and wait for it to exit; it
        // drains pending spans first. Do not call forceFlush() concurrently with
        // the running task, because it races on the shared exporter queue.
        if (self.tracer_provider) |tp| {
            tp.shutdown();
        }

        // Logs: stop exporting before teardown so a log emitted during shutdown
        // does not hit a half-torn-down provider.
        logs_export_enabled = false;
        active_log_logger = null;

        if (self.logger_provider) |lp| lp.shutdown() catch {};
    }

    /// Start a span parented to `parent`, or start a fresh trace when `parent`
    /// is null. The caller owns the returned span: end it with `endSpan` and free
    /// it with `deinit`.
    pub fn startSpan(
        self: *Provider,
        allocator: std.mem.Allocator,
        name: []const u8,
        parent: ?ActiveSpan,
        kind: SpanKind,
    ) !?Span {
        if (!self.enabled) return null;
        const tracer = self.tracer orelse return null;

        var parent_ctx: ?Context = null;
        var owned: ?Context = null;
        if (parent) |p| {
            owned = try parentContext(allocator, p);
            parent_ctx = owned;
        }
        const span = try tracer.startSpan(
            allocator,
            name,
            .{ .kind = kind, .parent_context = parent_ctx },
        );
        if (owned) |*ctx| {
            trace_api.freeSerializedSpanContext(allocator, ctx.*);
            ctx.deinit();
        }
        return span;
    }

    /// Start a span parented to the active span (see `pushSpan`/`currentSpan`).
    /// Return null when disabled or when there is no active parent.
    pub fn startChildSpan(
        self: *Provider,
        allocator: std.mem.Allocator,
        name: []const u8,
        kind: SpanKind,
    ) !?Span {
        if (!self.enabled) return null;
        const cur = currentSpan() orelse return null;
        return try self.startSpan(allocator, name, cur, kind);
    }

    /// End a span through the SDK, which runs processors and exporters. The
    /// caller still owns the memory and must call `span.deinit()` afterwards.
    pub fn endSpan(self: *Provider, span: *Span) void {
        if (!self.enabled) return;
        const tracer = self.tracer orelse return;
        tracer.endSpan(span);
    }

    /// Return the SDK tracer instance, or null when disabled.
    pub fn serverTracer(self: *Provider) ?*trace_api.TracerImpl {
        return self.tracer;
    }
};

/// Active OTel log bridge state, consumed by `logger.custom` (the global std.log
/// sink). It is module-level because `custom` is a free function with no access
/// to the `Provider` instance.
var active_log_logger: ?*sdk.logs.Logger = null;
var logs_export_enabled: bool = false;
threadlocal var in_emit_log: bool = false;

/// True when the OTel log exporter is active (`otel_experimental=true`).
pub fn logsEnabled() bool {
    return logs_export_enabled;
}

/// Bridge a std.log record into OpenTelemetry logs. This is a no-op when disabled
/// or during an emit. The recursion guard is needed because SDK export errors
/// also flow through std.log. The record carries the active span when one exists.
pub fn emitLog(level: std.log.Level, body: []const u8) void {
    if (!logs_export_enabled) {
        return;
    }

    if (in_emit_log) {
        return;
    }

    in_emit_log = true;
    defer in_emit_log = false;

    const lg = active_log_logger orelse return;
    const severity: sdk.logs.Severity = switch (level) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .err,
    };

    const span_context = if (currentSpan()) |active|
        spanContextFromActive(std.heap.page_allocator, active)
    else
        null;

    lg.emit(severity, body, .{ .span_context = span_context });
}

/// Per-thread stack of active spans. The `tracz` middleware pushes the server
/// span on entry and pops it after the handler returns. Handlers, SQL and service
/// code can then parent child spans to the request via `Context.startChildSpan`.
const MAX_NESTED: usize = 16;
threadlocal var span_stack: [MAX_NESTED]ActiveSpan = undefined;
threadlocal var span_stack_len: usize = 0;

pub fn pushSpan(s: ActiveSpan) void {
    if (span_stack_len < MAX_NESTED) {
        span_stack[span_stack_len] = s;
        span_stack_len += 1;
    }
}

pub fn popSpan() void {
    if (span_stack_len > 0) {
        span_stack_len -= 1;
    }
}

pub fn currentSpan() ?ActiveSpan {
    if (span_stack_len == 0) return null;
    return span_stack[span_stack_len - 1];
}

pub fn activeFromSpan(sc: SpanContext) ActiveSpan {
    return .{
        .trace_id = sc.trace_id,
        .span_id = sc.span_id,
        .trace_flags = sc.trace_flags,
        .is_remote = sc.isRemote(),
    };
}

pub fn spanContextFromActive(allocator: std.mem.Allocator, a: ActiveSpan) SpanContext {
    return SpanContext.init(
        a.trace_id,
        a.span_id,
        a.trace_flags,
        trace_api.TraceState.init(allocator),
        a.is_remote,
    );
}

fn parentContext(allocator: std.mem.Allocator, parent: ActiveSpan) !Context {
    const sc = SpanContext.init(
        parent.trace_id,
        parent.span_id,
        parent.trace_flags,
        trace_api.TraceState.init(allocator),
        parent.is_remote,
    );
    return try trace_api.insertSpanContext(allocator, sc);
}

/// Parse a W3C `traceparent` header (`00-<trace_id>-<span_id>-<flags>`).
/// Return null on malformed input.
pub fn parseTraceparent(header: []const u8) ?ActiveSpan {
    var it = std.mem.splitScalar(u8, header, '-');

    const ver = it.next() orelse return null;
    if (ver.len != 2) {
        return null;
    }

    const tid = it.next() orelse return null;
    if (tid.len != 32) {
        return null;
    }

    const sid = it.next() orelse return null;
    if (sid.len != 16) {
        return null;
    }

    const fl = it.next() orelse return null;
    if (fl.len != 2) {
        return null;
    }

    const trace_id = TraceID.fromHex(tid) catch return null;

    const span_id = SpanID.fromHex(sid) catch return null;

    const flags_val = std.fmt.parseInt(u8, fl, 16) catch return null;

    return ActiveSpan{
        .trace_id = trace_id,
        .span_id = span_id,
        .trace_flags = TraceFlags.init(flags_val),
        .is_remote = true,
    };
}

/// Format a `traceparent` header from a span context into `buf` (55 bytes).
/// The returned slice is a subslice of `buf`.
pub fn formatTraceparent(buf: *[55]u8, sc: SpanContext) []const u8 {
    var tid: [32]u8 = undefined;
    var sid: [16]u8 = undefined;
    _ = sc.trace_id.toHex(&tid);
    _ = sc.span_id.toHex(&sid);
    return std.fmt.bufPrint(buf, "00-{s}-{s}-{x:0>2}", .{ tid, sid, sc.trace_flags.value }) catch buf[0..0];
}

/// Derive a `TraceID` from a 32-character hex string such as a correlation ID.
pub fn traceIDFromHex(hex: []const u8) ?TraceID {
    if (hex.len != 32) return null;
    return TraceID.fromHex(hex) catch null;
}

test "parseTraceparent round-trips with formatTraceparent" {
    const sc = SpanContext.init(
        TraceID.fromHex("0123456789abcdef0123456789abcdef") catch unreachable,
        SpanID.fromHex("0123456789abcdef") catch unreachable,
        TraceFlags.init(1),
        trace_api.TraceState.init(std.testing.allocator),
        true,
    );
    var buf: [55]u8 = undefined;
    const tp = formatTraceparent(&buf, sc);
    const parsed = parseTraceparent(tp) orelse unreachable;
    try std.testing.expectEqual(sc.trace_id.value, parsed.trace_id.value);
    try std.testing.expectEqual(sc.span_id.value, parsed.span_id.value);
    try std.testing.expectEqual(sc.trace_flags.value, parsed.trace_flags.value);
}

test "Provider is inert when disabled" {
    // No SDK objects are constructed. Methods must be no-ops that return null.
    var p = Provider{ .enabled = false };
    try std.testing.expect((try p.startSpan(std.testing.allocator, "x", null, .Internal)) == null);
    p.shutdown();
}

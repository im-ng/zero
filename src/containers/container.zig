const std = @import("std");
const root = @import("../zero.zig");
const build_options = @import("build_options");
const sql = @import("sql.zig");
const pubsub = @import("pubsub.zig");
const load_metricz = @import("metricz.zig");
const load_redis = @import("redis.zig");
const filestore = @import("filestore.zig");
const timeseries = @import("timeseries.zig");
const search = @import("search.zig");
const nosql = @import("nosql.zig");
const container = @This();
const Self = @This();

// Internal aliases.
const pgz = root.pgz;
const constants = root.constants;
const Context = root.Context;
const Metricz = root.metricz;
const rediz = root.rediz;
const rdzClient = root.rediz.Client;
const rdzDatasource = root.rdz;
const zeroClient = root.client;
const MQTT = root.MQTT;
const mqConfig = root.mqConfig;
const natsConfig = root.natsConfig;
const rdkafka = root.rdkafka;
const kafka = root.kafka;
const utils = root.utils;

pub const HealthCheck = struct {
    name: []const u8,
    check: *const fn (*container) anyerror!void,
};

/// One published health-check result. `name` borrows from the registered
/// `HealthCheck` (strings live for the process lifetime), so the snapshot
/// needs no per-entry allocation.
pub const HealthStatus = struct {
    name: []const u8,
    up: bool,
};

/// Maximum number of health checks with a watchdog thread parked on a hung
/// check. A check that never returns keeps one thread for its lifetime. Without
/// this cap, each refresh cycle would spawn another thread for the same check.
const MAX_HEALTH_PROBES: usize = 64;

/// Watchdog state for one health check on its own thread. Allocated per probe
/// from `container.allocator` and freed only after `done` flips true, so the
/// detached thread can always write to it. The check identity is copied by
/// value because it points into `container.healthChecks`, whose backing array
/// can reallocate on append while this probe runs.
pub const ProbeBox = struct {
    c: *container,
    name: []const u8,
    check: *const fn (*container) anyerror!void,
    up: bool = false,
    /// Release store on completion. Readers poll with acquire semantics.
    done: std.atomic.Value(bool) = .init(false),

    fn run(bx: *ProbeBox) void {
        // The check reports its own outcome; any error means DOWN. Same
        // semantics as `runHealthCheck`, off the request path.
        bx.up = if (bx.check(bx.c)) true else |_| false;
        bx.done.store(true, .release);
    }
};

/// Runs one health check and returns true only on success.
///
/// SQL probe: for Postgres, acquires and releases a pooled connection. It
/// fails if the pool is exhausted or the server is unreachable. SQLite and
/// DuckDB are in-process, so load success implies health; DuckGres reuses the
/// Postgres pool. ClickHouse probe sends a plain `SELECT 1` over HTTP. Redis
/// probe does a PING round-trip.
///
/// Runs synchronously on the caller's thread with no timeout. Prefer snapshot
/// mode (`startHealthRefresher` / `HEALTH_SNAPSHOT_REFRESH_MS`), which runs
/// checks off the request path. Then a hung dependency stalls only the
/// refresher while `GET /.well-known/health` serves the last known state.
pub fn runHealthCheck(self: *container, hc: *HealthCheck) bool {
    return if (hc.check(self)) true else |_| false;
}

/// Appends a check under the snapshot guard. The background refresher copies
/// the check list each cycle, so it must not race an append that reallocates
/// the backing array (dangling slice or torn `HealthCheck` values).
pub fn addHealthCheckEntry(self: *container, name: []const u8, check: *const fn (*container) anyerror!void) !void {
    // Lock failure means a corrupted mutex (see `publishHealthSnapshot`).
    // Registration proceeds rather than dropping the check.
    self.health_snapshot_mu.lockUncancelable(self.io);
    defer self.health_snapshot_mu.unlock(self.io);
    try self.healthChecks.append(.{ .name = name, .check = check });
}

/// Frees the previous snapshot, if any, and publishes `results`. The caller
/// must allocate `results` from `self.allocator`; this call takes ownership and
/// the next publish frees it. Stamps the monotonic clock for freshness checks.
fn publishHealthSnapshot(self: *container, results: []HealthStatus, now: std.Io.Timestamp) void {
    // `std.Io.Mutex.lock` fails only on a corrupted mutex. Proceeding
    // unlocked keeps the health endpoint answering, as in cronz.
    self.health_snapshot_mu.lockUncancelable(self.io);
    defer self.health_snapshot_mu.unlock(self.io);
    if (self.health_snapshot) |old| {
        self.allocator.free(old);
    }
    self.health_snapshot = results;
    self.health_snapshot_at = now;
}

/// Releases watchdog boxes whose threads have finished. Freeing is safe
/// because a box only finishes after its writes complete and `done` is
/// store-released. Slots live in `health_probe_slots`, guarded by
/// `health_snapshot_mu`; callers hold it. `pub` for `container_test.zig`.
pub fn reapDoneProbes(self: *container) void {
    for (&self.health_probe_slots) |*slot| {
        const bx = slot.* orelse continue;
        if (!bx.done.load(.acquire)) continue;
        slot.* = null;
        self.allocator.destroy(bx);
    }
}

/// Synchronously runs every registered check on the current thread and
/// publishes the results. Called by the probe handler as a fallback when no
/// fresh refresher snapshot exists (before the first cycle, refresher disabled,
/// or snapshot stale), so a cold probe reports real state.
pub fn runAndPublishHealthChecks(self: *container) void {
    // Copy the check list under the guard, then release it before the checks
    // run. `publishHealthSnapshot` re-locks this mutex, and checks take backend
    // locks that must not nest inside it.
    self.health_snapshot_mu.lock(self.io) catch return;
    const checks = self.allocator.alloc(HealthCheck, self.healthChecks.items.len) catch {
        self.health_snapshot_mu.unlock(self.io);
        return;
    };
    @memcpy(checks, self.healthChecks.items);
    self.health_snapshot_mu.unlock(self.io);
    defer self.allocator.free(checks);

    // `publishHealthSnapshot` takes ownership; the next publish frees this slice.
    const results = self.allocator.alloc(HealthStatus, checks.len) catch return;
    for (checks, 0..) |*hc, i| {
        results[i] = .{ .name = hc.name, .up = self.runHealthCheck(hc) };
    }
    self.publishHealthSnapshot(results, utils.nowMonotonic());
}

/// One snapshot refresh on the refresher thread. Reaps finished probes, spawns
/// one detached watchdog per check up to `MAX_HEALTH_PROBES`, and skips checks
/// that still have a thread running. Waits up to `deadline_ms` for started
/// checks, then publishes every decided result. A hung check keeps its thread
/// and stays `DOWN` until it completes; the refresh loop always advances.
pub fn refreshHealthSnapshot(self: *container, deadline_ms: u64) void {
    self.health_snapshot_mu.lock(self.io) catch return;
    self.reapDoneProbes();

    var spawned: usize = 0;
    for (self.healthChecks.items) |*hc| {
        // A check whose thread is still parked on a hung dependency keeps its
        // last published state. Never spawn a second thread for it.
        var in_flight = false;
        for (self.health_probe_slots) |slot| {
            if (slot != null and std.mem.eql(u8, slot.?.name, hc.name)) {
                in_flight = true;
                break;
            }
        }
        if (in_flight) continue;
        if (spawned >= MAX_HEALTH_PROBES) break; // slot cap; the snapshot stays authoritative

        const bx = self.allocator.create(ProbeBox) catch continue;
        bx.* = .{ .c = self, .name = hc.name, .check = hc.check };

        // Claim an empty slot under the same guard that protects the pollers.
        var placed = false;
        for (&self.health_probe_slots) |*slot| {
            if (slot.* == null) {
                slot.* = bx;
                placed = true;
                break;
            }
        }
        if (!placed) {
            self.allocator.destroy(bx);
            continue;
        }

        const thread = std.Thread.spawn(.{}, ProbeBox.run, .{bx}) catch {
            // Spawn failure is transient (thread or table pressure). Release
            // the slot so the next cycle can retry instead of pinning a fake
            // in-flight entry until process exit.
            for (&self.health_probe_slots) |*slot| {
                if (slot.* == bx) {
                    slot.* = null;
                }
            }
            self.allocator.destroy(bx);
            if (spawned == 0) {
                self.log.err("health refresher could not spawn a watchdog thread");
            }
            continue;
        };
        spawned += 1;
        thread.detach();
    }
    self.health_snapshot_mu.unlock(self.io);
    if (spawned == 0) {
        // Nothing new to wait for; republish the current state to refresh the
        // freshness stamp.
        self.republishCurrentState();
        return;
    }

    // Poll until every spawned probe completes or the deadline passes. The
    // deadline bounds snapshot staleness; probes that miss it stay DOWN.
    const deadline = utils.nowMonotonic();
    while (utils.ageMs(deadline) < deadline_ms) {
        // Sleep-forever is harmless: the next iteration re-checks the deadline,
        // matching the scheduler's sleep-until pattern in crontz.
        std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(25), .awake) catch {};
        var remaining = false;
        // Broken-mutex tolerance as above; polling is read-only bookkeeping.
        self.health_snapshot_mu.lockUncancelable(self.io);
        for (self.health_probe_slots) |slot| {
            if (slot != null and !slot.?.done.load(.acquire)) {
                remaining = true;
                break;
            }
        }
        self.health_snapshot_mu.unlock(self.io);
        if (!remaining) break;
    }

    // Build the next snapshot under the guard so probe results and previous
    // rows are read together. Do NOT reap first: finished boxes hold the `up`
    // values to publish.
    self.health_snapshot_mu.lock(self.io) catch return;

    // Publish one row per registered check: the probe result for finished
    // watchdogs, else the previous snapshot value, else DOWN.
    const results = self.allocator.alloc(HealthStatus, self.healthChecks.items.len) catch {
        self.health_snapshot_mu.unlock(self.io);
        return;
    };
    for (self.healthChecks.items, 0..) |*hc, i| {
        var up = false;
        var found = false;
        for (self.health_probe_slots) |slot| {
            const bx = slot orelse continue;
            if (std.mem.eql(u8, bx.name, hc.name) and bx.done.load(.acquire)) {
                up = bx.up;
                found = true;
                break;
            }
        }
        if (!found) {
            if (self.health_snapshot) |prev| {
                for (prev) |row| {
                    if (std.mem.eql(u8, row.name, hc.name)) {
                        up = row.up;
                        break;
                    }
                }
            }
        }
        results[i] = .{ .name = hc.name, .up = up };
    }
    // Drop the guard before publishing. `publishHealthSnapshot` takes the same
    // non-recursive mutex, so holding it across the call would deadlock the
    // refresher on the first cycle that spawns a probe.
    self.health_snapshot_mu.unlock(self.io);
    self.publishHealthSnapshot(results, utils.nowMonotonic());

    // Release finished watchdog boxes now that their results are published.
    self.health_snapshot_mu.lock(self.io) catch return;
    self.reapDoneProbes();
    self.health_snapshot_mu.unlock(self.io);
}

/// Re-stamps the published snapshot as just refreshed when a cycle scheduled no
/// new probes. Existing checks keep their values.
fn republishCurrentState(self: *container) void {
    // Broken-mutex tolerance as in `publishHealthSnapshot`; the re-stamp is
    // bookkeeping.
    self.health_snapshot_mu.lock(self.io) catch return;
    defer self.health_snapshot_mu.unlock(self.io);
    // An empty check list still needs a valid "no components" snapshot so the
    // probe has something fresh to serve.
    if (self.health_snapshot == null) {
        const results = self.allocator.alloc(HealthStatus, 0) catch return;
        self.health_snapshot = results;
    }
    self.health_snapshot_at = utils.nowMonotonic();
}

/// True when snapshot mode is on (`health_refresh_ms > 0`) and the published
/// snapshot is fresh enough to serve. The freshness budget is two missed
/// cycles (at least 2s), so a dead refresher degrades to inline probing
/// instead of freezing a stale status on the wire.
pub fn healthSnapshotFresh(self: *container, interval_ms: u64) bool {
    if (interval_ms == 0) return false;
    self.health_snapshot_mu.lock(self.io) catch return false;
    defer self.health_snapshot_mu.unlock(self.io);
    if (self.health_snapshot == null) return false;
    const budget = @max(3 * interval_ms, 2_000);
    return utils.ageMs(self.health_snapshot_at) <= budget;
}

/// Runs one refresh cycle immediately, then loops every `health_refresh_ms`.
/// Spawned detached; the OS reaps the thread at process exit.
fn refresherLoop(self: *container) void {
    const interval_ms = @max(self.health_refresh_ms, 1);

    while (!self.health_refresh_stop.load(.acquire)) {
        const deadline_ms = @max(interval_ms * 2, 10_000);
        self.refreshHealthSnapshot(deadline_ms);
        // Sleep in small steps so the stop flag is honored promptly. A failed
        // sleep only ends early; the loop re-checks the stop flag.
        var slept: u64 = 0;
        while (slept < interval_ms and !self.health_refresh_stop.load(.acquire)) {
            const step: u64 = if (interval_ms - slept < 100) interval_ms - slept else 100;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(@intCast(step)), .awake) catch {};
            slept += step;
        }
    }
}

/// Starts the background health refresher and keeps its joinable thread handle.
/// Spawn failure logs and leaves the endpoint on inline probing (correct, but
/// not hung-check-proof). The handle lets `stopHealthRefresher` join the thread
/// before the container is freed; detaching would let the loop read freed
/// container memory during shutdown.
pub fn startHealthRefresher(self: *container) void {
    if (self.health_refresh_ms == 0) return;
    const thread = std.Thread.spawn(.{}, refresherLoop, .{self}) catch {
        self.log.err("health refresher thread failed to start; falling back to inline probing");
        return;
    };
    self.refresherThread = thread;
}

/// Stops the refresher loop and joins its thread. Safe to call once; it is a
/// no-op when the thread never started. Must run while the container is alive
/// so the thread stops reading its fields before they are freed.
pub fn stopHealthRefresher(self: *container) void {
    self.health_refresh_stop.store(true, .release);
    if (self.refresherThread) |thread| {
        thread.join();
        self.refresherThread = null;
    }
}

/// A user-registered static-file mount: URL `prefix` maps to on-disk `dir`.
pub const StaticMount = struct {
    prefix: []const u8,
    dir: []const u8,
};

/// Returns the mount whose `prefix` matches `path` at a `/` boundary, plus the
/// remaining path to resolve under `dir`. Returns `null` on no match. Pure, so
/// it is safe to unit test without a live request.
pub fn staticResolve(mounts: []const StaticMount, path: []const u8) ?struct { mount: StaticMount, rel: []const u8 } {
    for (mounts) |m| {
        if (path.len >= m.prefix.len and std.mem.startsWith(u8, path, m.prefix)) {
            const after = path[m.prefix.len..];
            if (after.len == 0 or after[0] == '/') {
                return .{ .mount = m, .rel = after };
            }
        }
    }
    return null;
}

appName: []const u8 = undefined,
appVersion: []const u8 = undefined,
/// Set once `App.run()` finishes wiring and the HTTP server is listening.
/// Surfaced by `GET /.well-known/startup`, so k8s can use a dedicated startup
/// probe with a longer timeout than the readiness probe.
started: std.atomic.Value(bool) = .init(false),
allocator: std.mem.Allocator,

/// Process-wide I/O reactor (one per process in Zig 0.16 `std.Io`). Injected
/// at `App` creation and reachable from any subsystem holding a `*container`
/// (datasources, cron, pub/sub, context). `utils.io` mirrors it for stateless
/// helpers with no container in scope.
io: std.Io = undefined,

/// Optional pre-allocated bootstrap arena (Tier A). Falls back to `allocator`
/// when null. Set by `App.new` from `ZERO_FRAMEWORK_MEM_SIZE` and used for
/// framework-internal bootstrap wiring (maps, auth keys, startup log buffers)
/// not tied to a request lifecycle.
bootstrap_allocator: ?std.mem.Allocator = null,
/// Resolved bootstrap allocator (`bootstrap_allocator` orelse `allocator`).
bootstrap: std.mem.Allocator = undefined,

log: *root.logger = undefined,
config: *root.config = undefined,
metricz: *root.metricz = undefined,
/// OpenTelemetry provider (inert unless an OTLP exporter is set). Set by App.initBase.
otel: *root.otel.Provider = undefined,
/// Transactional-outbox configuration (null until App.addOutbox is called).
outbox_options: ?root.outbox.Options = null,
authProvider: *root.AuthProvider = undefined,
/// True once `httpServer` wired `authProvider`. The field is a raw pointer
/// because Context stores it by value; this flag tells `destroy` whether the
/// pointer is valid to free.
has_auth_provider: bool = false,

/// Optional role-based access control registry, wired into the rbac middleware.
rbac: ?*root.rbac.RBAC = null,

redis: ?rediz.Client = null,
rdz: ?*root.rdz = null,
SQL: ?*root.SQL = null,
MySQL: ?*root.MySQL = null,
SQLite: ?*root.SQLite = null,
datasource: root.Datasource = undefined,

// In-process OLAP SQL engine (DuckDB). Linked via libs/libduckdb.so.
DuckDB: ?*root.DuckDB = null,

// Wired (network) DuckDB client. Speaks the Postgres wire protocol to a
// DuckDB PG-wire front-end (e.g. duckgres / PostDuck); no duckdb C library
// is linked. Selected via DB_DIALECT=duckgres and exposed on ctx.SQL.
DuckGres: ?*root.DuckGres = null,

// Columnar OLAP SQL engine (ClickHouse) over HTTP. No native driver or C library.
ClickHouse: ?*root.ClickHouse = null,

// Specialized datastores (time-series and search).
Timeseries: ?*root.Timeseries = null,
Search: ?*root.Search = null,

// NoSQL datasource (document and wide-column).
NoSQL: ?*root.NoSQL = null,
nosql_backend: ?root.nosqlInterface.Backend = null,

// Graph datasource (Dgraph over its HTTP query and mutate API).
Graph: ?*root.Graph = null,
services: ?std.StringHashMap(*zeroClient) = null,
// Outbound websocket clients (App.addWebsocketClient). Tracked so container
// teardown joins each background thread and frees the client.
wsClients: ?std.StringHashMap(*root.wsclient.Client) = null,
kvStores: std.StringHashMap(*root.KVStore) = undefined,
defaultKV: ?*root.KVStore = null,
fileStores: std.StringHashMap(*root.FileStore) = undefined,
defaultFileStore: ?*root.FileStore = null,
// Named SQL datasources (registered via App.addSQL) and named pub/sub
// backends (registered via App.addPubSub). The single wired datasource and
// pub/sub backend is also available under the "default" key.
sqlStores: std.StringHashMap(root.Datasource) = undefined,
pubSubBackends: std.StringHashMap(*root.PubSub) = undefined,
mqtt: ?*root.MQTT = null,
Kafka: ?*root.kafka = null,
Nats: ?*root.nats = null,
Redis: ?*root.redisPubSub = null,
Sqs: ?*root.sqs = null,
Gcp: ?*root.gcpPubSub = null,
pubSub: ?*root.PubSub = null,

// User-registered static-file mounts (served by the staticDirectory catch-all).
staticMounts: std.array_list.Managed(StaticMount) = undefined,

// GraphQL resolver roots (set by App.graphql; read by the dispatch handler).
graphql_query: ?*const anyopaque = null,
graphql_mutation: ?*const anyopaque = null,

// User-registered health checks surfaced by GET /.well-known/health.
healthChecks: std.array_list.Managed(HealthCheck) = undefined,

// The background refresher (`startHealthRefresher`) runs registered checks off
// the request path every `health_refresh_ms` and publishes the results here. A
// hung check stalls only the refresher while the probe answers from the last
// known state. `0` disables the refresher and restores synchronous probing.
health_snapshot_mu: std.Io.Mutex = .init,
health_snapshot: ?[]HealthStatus = null,
health_snapshot_at: std.Io.Timestamp = undefined,
health_refresh_ms: u64 = 0,
/// Watchdog boxes; each slot holds one while its check thread runs. Guarded by
/// `health_snapshot_mu` and capped at MAX_HEALTH_PROBES.
health_probe_slots: [MAX_HEALTH_PROBES]?*ProbeBox = @splat(null),
health_refresh_stop: std.atomic.Value(bool) = .init(false),
// Handle of the refresher thread started by `startHealthRefresher`. `null`
// until started (or when HEALTH_SNAPSHOT_REFRESH_MS=0). Shutdown must `join`
// it before the container is freed: the thread reads `health_refresh_stop`
// and other container fields, so detaching would be a use-after-free.
refresherThread: ?std.Thread = null,

pub fn create(self: Self) anyerror!*container {
    const c = try self.allocator.create(container);
    errdefer self.allocator.destroy(c);

    c.* = .{
        .allocator = self.allocator,
        .log = self.log,
        .config = self.config,
        .io = self.io,
        .bootstrap = if (self.bootstrap_allocator) |b| b else self.allocator,
    };

    c.appName = c.config.getOrDefault(constants.APP_NAME, "zero");
    c.appVersion = c.config.getOrDefault(constants.APP_VERSION, "dev");

    // 0 disables the background refresher and keeps health probing synchronous.
    const refresh_raw = c.config.getOrDefault("HEALTH_SNAPSHOT_REFRESH_MS", "5000");
    c.health_refresh_ms = std.fmt.parseInt(u64, refresh_raw, 10) catch blk: {
        // utils.combine returns a subslice of a fixed 256-byte buffer and is
        // intentionally not freed (one-shot startup log line).
        const msg = utils.combine(
            c.allocator,
            "invalid HEALTH_SNAPSHOT_REFRESH_MS '{s}', using default 5000",
            .{refresh_raw},
        ) catch break :blk 5000;
        c.log.err(msg);
        break :blk 5000;
    };

    c.services = std.StringHashMap(*zeroClient).init(c.bootstrap);
    c.wsClients = std.StringHashMap(*root.wsclient.Client).init(c.bootstrap);

    c.kvStores = std.StringHashMap(*root.KVStore).init(c.bootstrap);

    c.fileStores = std.StringHashMap(*root.FileStore).init(c.bootstrap);

    c.sqlStores = std.StringHashMap(root.Datasource).init(c.bootstrap);
    c.pubSubBackends = std.StringHashMap(*root.PubSub).init(c.bootstrap);

    c.healthChecks = std.array_list.Managed(container.HealthCheck).init(c.bootstrap);

    c.staticMounts = std.array_list.Managed(container.StaticMount).init(c.bootstrap);

    // Startup is fail-fast: a configured backend that fails to connect returns
    // its error through the `try` calls below, so the process exits non-zero
    // instead of calling std.process.exit mid-startup.
    try load_metricz.loadMetricz(c);

    try sql.loadSQL(c);
    if (c.SQL != null or c.MySQL != null or c.SQLite != null or
        c.DuckDB != null or c.ClickHouse != null or c.DuckGres != null)
    {
        // A failed registration would silently remove the default datasource
        // from named lookup; fail startup instead of serving a broken app.
        try c.sqlStores.put("default", c.datasource);
    }

    try load_redis.loadRedis(c);

    // The local backend is auto-registered from FILE_STORE_ROOT.
    try filestore.loadFileStore(c);

    try sql.loadSQLite(c);

    try sql.loadDuckDB(c);

    // DuckGres (wired DuckDB over the Postgres wire protocol) shares the DB_*
    // connection configuration and is enabled by DB_DIALECT=duckgres.

    try sql.loadClickhouse(c);

    try timeseries.loadTimeseries(c);

    try timeseries.loadTimeseriesOpenTSDB(c);

    try search.loadSearch(c);

    try nosql.loadNoSQL(c);

    try nosql.loadNoSQLArango(c);

    try nosql.loadGraph(c);

    try pubsub.loadPubSub(c);
    if (c.pubSub != null) {
        try c.pubSubBackends.put("default", c.pubSub.?);
    }

    c.log.info("container is created");

    return c;
}

pub fn destroy(self: *Self) void {
    const allocator = self.allocator;

    // Metric registry: frees every built-in vec (and its duped label strings)
    // plus the custom metric list. `App.run` has already stopped and joined
    // the metrics server thread, so no concurrent access is possible.
    self.metricz.deinit(allocator);

    // File stores: the type-erased wrapper and its backend impl use the general
    // allocator. The `fileStores` map lives in the bootstrap arena and is freed
    // by `App.deinit`.
    var fs_it = self.fileStores.iterator();
    while (fs_it.next()) |entry| {
        entry.value_ptr.*.deinit(allocator);
    }

    // KV stores use the same ownership model as file stores.
    var kv_it = self.kvStores.iterator();
    while (kv_it.next()) |entry| {
        entry.value_ptr.*.deinit(allocator);
    }

    if (self.services) |*svcs| {
        var svc_it = svcs.iterator();
        while (svc_it.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
    }

    // Outbound websocket clients: stop (join) each background thread and free
    // the client plus its datasource-wired Context. Runs before config/log
    // teardown because the client threads reference the container while alive.
    if (self.wsClients) |*cls| {
        var cl_it = cls.iterator();
        while (cl_it.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
    }

    // Pub/sub clients: signal stop, join background threads, and free the
    // structures. The unified PubSub wrapper is heap-allocated in loadPubSub
    // and freed here. Runs before config/log teardown because client destroy
    // paths log through `container.log`.
    if (comptime build_options.kafka) {
        if (self.Kafka) |k| {
            k.destroy();
            allocator.destroy(k);
        }
    }
    if (self.mqtt) |m| {
        m.destroy();
        allocator.destroy(m);
    }
    if (self.Nats) |n| {
        n.destroy();
        allocator.destroy(n);
    }
    if (self.Redis) |r| {
        r.destroy();
        allocator.destroy(r);
    }
    if (self.pubSub) |ps| {
        allocator.destroy(ps);
    }
    // SQS and GCP consumer threads must be joined and their state freed before
    // the allocator is torn down. They are heap-allocated in loadSqsPubSub and
    // loadGcpPubSub and owned here.
    if (self.Sqs) |s| {
        s.deinit();
        self.Sqs = null;
    }
    if (self.Gcp) |g| {
        g.deinit();
        self.Gcp = null;
    }
    self.Kafka = null;
    self.mqtt = null;
    self.Nats = null;
    self.Redis = null;
    self.pubSub = null;

    // Auth provider keys and the provider struct are heap-owned once wired.
    // Free them before the allocator is torn down; the bootstrap-backed Basic
    // and API-key maps only need their map deinitialized.
    if (self.has_auth_provider) {
        self.authProvider.deinit(allocator);
        self.has_auth_provider = false;
    }

    // Config and logger only wrap borrowed pointers (the env map and io), so
    // freeing the structs is sufficient.
    self.config.deinit();
    self.log.deinit();

    // Shared SQL datasource: closes the pg connection pool, then frees the struct.
    if (self.SQL) |s| {
        s.deinit();
        allocator.destroy(s);
    }

    // MySQL datasource: closes pooled connections and frees the struct. `deinit`
    // frees the struct itself, so no separate `allocator.destroy` is needed.
    if (self.MySQL) |m| {
        m.deinit();
    }

    // SQLite datasource: closes pooled connections and frees the struct. `deinit`
    // frees it.
    if (comptime build_options.sqlite) {
        if (self.SQLite) |sqlite| {
            sqlite.deinit();
        }
    }

    // DuckDB OLAP engine: closes the C database and connection and frees the
    // struct allocated by `create` / `addDuckDB`.
    if (comptime build_options.duckdb) {
        if (self.DuckDB) |db| {
            db.deinit(allocator);
        }
    }

    // DuckGres client: closes the pgz pool, then frees the struct allocated by
    // `loadDuckGres` / `DuckGres.create`.
    if (self.DuckGres) |db| {
        db.deinit();
        allocator.destroy(db);
    }

    // ClickHouse OLAP engine: frees the HTTP client and the struct.
    if (self.ClickHouse) |ch| {
        ch.deinit(allocator);
    }

    // Time-series backend (InfluxDB, Couchbase or mock): frees the client and handle.
    if (self.Timeseries) |ts| {
        ts.deinit(allocator);
    }

    // NoSQL backend (Cassandra, Couchbase or mock): frees the type-erased
    // handle and the backend impl it wraps (connection and duped config strings).
    if (self.NoSQL) |n| {
        n.deinit(allocator);
    }

    // Search backend (Solr or mock): frees the type-erased handle and the
    // backend impl it wraps (HTTP client and duped url/collection strings).
    if (self.Search) |s| {
        s.deinit(allocator);
    }

    // Graph backend (Dgraph or mock): frees the type-erased handle and the
    // backend impl it wraps (HTTP client and duped url/key strings).
    if (self.Graph) |g| {
        g.deinit(allocator);
    }

    // Redis datasource: closes the connection and frees the wrapper struct.
    if (self.rdz) |rdz| {
        rdz.close();
        allocator.destroy(rdz);
    }

    // The last published health snapshot is the only buffer
    // `publishHealthSnapshot` never frees (it frees only the previous one), so
    // release it here or DebugAllocator reports a leak at process exit.
    if (self.health_snapshot) |snap| {
        allocator.free(snap);
        self.health_snapshot = null;
    }

    allocator.destroy(self);
}

pub fn natsPullWaitMs(self: *Self) u32 {
    return @intCast(self.config.getAsInt("NATS_MAX_PULL_WAIT") catch constants.DEFAULT_NATS_MAX_PULL_WAIT_MS);
}

pub fn registerZeroClient(self: *Self, service: *zeroClient) !void {
    try self.services.?.put(service.name, service);
}

pub fn registerWsClient(self: *Self, name: []const u8, client: *root.wsclient.Client) !void {
    try self.wsClients.?.put(name, client);
}

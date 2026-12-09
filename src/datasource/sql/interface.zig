const std = @import("std");
const root = @import("../../zero.zig");
const build_options = @import("build_options");

const SQLite = root.SQLite;
const SQL = root.SQL;
const service = root.circuit_breaker;
const utils = root.utils;

/// Supported database dialects. Resolved at runtime from `DB_DIALECT` so the
/// same `Interface` handle works for any configured backend without the caller
/// knowing which one is active. Add new dialects here (e.g. mysql) and a case
/// in the dialect switch as backends are implemented.
pub const Dialect = enum {
    sqlite,
    postgres,
    /// In-process OLAP SQL engine (DuckDB). Reuses this relational interface;
    /// backed by `src/datasource/sql/duckdb.zig` (links `libs/libduckdb.so`).
    duckdb,
    /// Columnar OLAP SQL engine (ClickHouse) over HTTP. Reuses this relational
    /// interface; backed by `src/datasource/sql/clickhouse.zig` (HTTP via `zul`,
    /// no native driver). Transactions/lastInsertRowID are no-ops (eventually
    /// consistent).
    clickhouse,
    /// Wired (network) DuckDB over the Postgres wire protocol (PG-wire front-end
    /// such as duckgres / PostDuck). Reuses this relational interface; backed by
    /// `src/datasource/sql/duckgres.zig` (the pure-Zig `pgz` client, no duckdb C lib).
    duckgres,
    /// MySQL / MariaDB (pure-Zig text-protocol client; see `mysql.zig`).
    mysql,
    /// Test-only dialect backed by `MockBackend`. Lets the `Interface` dispatch
    /// be exercised without loading a real database driver (keeps the
    /// coverage/unit-test build free of the native `libsqlite3` dependency that
    /// aborts under kcov's ptrace, which otherwise blanks the whole report).
    mock,
    /// No SQL backend is configured. `ctx.SQL` still exists so a handler can be
    /// written against one shape, but every call returns `error.SQLNotConfigured`
    /// instead of reading an undefined backend pointer.
    none,
};

/// Native-free backend used by tests to verify `Interface` dispatch. It records
/// the calls made through the type-erased `Interface` so tests can assert that
/// dispatch reached the right method, without touching a real database.
pub const MockBackend = struct {
    query_row_calls: u32 = 0,
    query_rows_calls: u32 = 0,
    query_row_context_calls: u32 = 0,
    query_rows_context_calls: u32 = 0,
    select_slice_calls: u32 = 0,
    exec_calls: u32 = 0,
    last_id: i64 = 1,
    affected: usize = 1,
    /// Counters for the three transaction calls, so tests can assert that the
    /// `Interface` dispatched (or deliberately skipped) a transaction operation.
    begin_calls: u32 = 0,
    commit_calls: u32 = 0,
    rollback_calls: u32 = 0,

    pub fn queryRow(self: *MockBackend, _: *root.Context, comptime Type: type, comptime _: []const u8, _: anytype) !?Type {
        self.query_row_calls += 1;
        return null;
    }

    pub fn queryRows(self: *MockBackend, ctx: *root.Context, comptime Type: type, comptime _: []const u8, _: anytype) ![]Type {
        self.query_rows_calls += 1;
        return try ctx.allocator.alloc(Type, 0);
    }

    pub fn queryRowContext(self: *MockBackend, _: *root.Context, comptime Type: type, comptime _: []const u8, _: anytype) !?Type {
        self.query_row_context_calls += 1;
        return null;
    }

    pub fn queryRowsContext(self: *MockBackend, ctx: *root.Context, comptime Type: type, comptime _: []const u8, _: anytype) ![]Type {
        self.query_rows_context_calls += 1;
        return try ctx.allocator.alloc(Type, 0);
    }

    pub fn selectSlice(self: *MockBackend, ctx: *root.Context, comptime Type: type, list: *std.array_list.Managed(Type), comptime stmt: []const u8, args: anytype) !i64 {
        const rows = try self.queryRowsContext(ctx, Type, stmt, args);
        for (rows) |r| {
            try list.append(r);
        }
        self.select_slice_calls += 1;
        return @intCast(list.items.len);
    }

    pub fn execWithContext(self: *MockBackend, _: *root.Context, comptime _: []const u8, _: anytype) !i64 {
        self.exec_calls += 1;
        return self.last_id;
    }

    pub fn lastInsertRowID(self: *MockBackend) i64 {
        return self.last_id;
    }

    pub fn rowsAffected(self: *MockBackend) usize {
        return self.affected;
    }

    pub fn begin(self: *MockBackend) !void {
        self.begin_calls += 1;
    }

    pub fn commit(self: *MockBackend) !void {
        self.commit_calls += 1;
    }

    pub fn rollback(self: *MockBackend) void {
        self.rollback_calls += 1;
    }
};

/// Unified, type-erased datasource interface.
/// Usage (mirrors `ctx.SQL`):
///   const user = try ctx.SQL.queryRow(User, "SELECT...", .{});
///   const rows = try ctx.SQL.queryRows(User, alloc, "SELECT...", .{});
///   try ctx.SQL.selectSlice(User, &list, "SELECT...", .{});
pub const Interface = struct {
    ptr: *anyopaque,
    dialect: Dialect,
    /// Optional circuit breaker guarding all backend calls. When `null`, calls
    /// pass straight through (no trip/fail-fast). Enable via `SQL_CIRCUIT_BREAKER_ENABLE`.
    breaker: ?service.CircuitBreaker = null,
    /// Optional metrics registry. When `null`, no datasource metrics are emitted.
    /// Wired from `container.metricz` via `wireDatasource` / `Context.init`.
    metricz: ?*root.metricz = null,
    /// Set once this handle opened a transaction with `begin`, and cleared when
    /// `commit` or `rollback` closes it. Each request holds its own copy of the
    /// handle, so the flag says "this request owns the open transaction".
    tx_open: bool = false,

    /// Build a handle for an app that configured no SQL backend. The dialect is
    /// `.none`, which every method checks before it touches `ptr`, so the
    /// undefined pointer is never dereferenced.
    pub fn unconfigured() Interface {
        return .{ .ptr = undefined, .dialect = .none };
    }

    /// Build an interface handle from a concrete backend pointer.
    pub fn init(ptr: anytype, dialect: Dialect, breaker: ?service.CircuitBreaker, metricz: ?*root.metricz) Interface {
        return .{
            .ptr = @ptrCast(@alignCast(ptr)),
            .dialect = dialect,
            .breaker = breaker,
            .metricz = metricz,
        };
    }

    fn backendName(d: Dialect) []const u8 {
        return switch (d) {
            .sqlite => "sqlite",
            .postgres => "postgres",
            .duckdb => "duckdb",
            .clickhouse => "clickhouse",
            .duckgres => "duckgres",
            .mysql => "mysql",
            .mock => "mock",
            .none => "none",
        };
    }

    /// Backends whose transaction state lives on one object that every request
    /// shares: DuckDB runs on a single connection, and DuckGres keeps its
    /// `transaction_conn` on the shared backend. There the backend cannot tell
    /// which request an open transaction belongs to, so only the handle that
    /// opened it may roll it back.
    fn sharesTransactionState(d: Dialect) bool {
        return switch (d) {
            .duckdb, .duckgres => true,
            else => false,
        };
    }

    fn dsError(self: *Interface, op: []const u8) void {
        if (self.metricz) |mz| {
            mz.datasourceError(.{ .backend = backendName(self.dialect), .name = "", .operation = op, .status = 0 }) catch {};
        }
    }

    fn dsOk(self: *Interface, op: []const u8, start: std.Io.Timestamp) void {
        if (self.metricz) |mz| {
            mz.datasourceResponse(.{ .backend = backendName(self.dialect), .name = "", .operation = op, .status = 200 }, utils.elapsedMs(start)) catch {};
        }
    }

    /// Single typed row. `null` when the query matches no rows.
    pub fn queryRow(self: *Interface, ctx: *root.Context, comptime Type: type, comptime stmt: []const u8, args: anytype) !?Type {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).queryRow(
                ctx,
                Type,
                stmt,
                args,
            ) else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).queryRow(
                ctx,
                Type,
                stmt,
                args,
            ),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).queryRow(
                ctx,
                Type,
                stmt,
                args,
            ),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).queryRow(
                ctx,
                Type,
                stmt,
                args,
            ) else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).queryRow(
                ctx,
                Type,
                stmt,
                args,
            ),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).queryRow(
                ctx,
                Type,
                stmt,
                args,
            ),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).queryRow(
                ctx,
                Type,
                stmt,
                args,
            ),
            .none => return error.SQLNotConfigured,
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("queryRow");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("queryRow", start);
        return r;
    }

    /// Multiple typed rows, owned by the connection allocator.
    pub fn queryRows(self: *Interface, ctx: *root.Context, comptime Type: type, comptime stmt: []const u8, args: anytype) ![]Type {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).queryRows(
                ctx,
                Type,
                stmt,
                args,
            ) else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).queryRows(
                ctx,
                Type,
                stmt,
                args,
            ),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).queryRows(
                ctx,
                Type,
                stmt,
                args,
            ),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).queryRows(
                ctx,
                Type,
                stmt,
                args,
            ) else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).queryRows(
                ctx,
                Type,
                stmt,
                args,
            ),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).queryRows(
                ctx,
                Type,
                stmt,
                args,
            ),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).queryRows(
                ctx,
                Type,
                stmt,
                args,
            ),
            .none => return error.SQLNotConfigured,
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("queryRows");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("queryRows", start);
        return r;
    }

    /// Single typed row with a request context (tracing / metrics).
    pub fn queryRowContext(self: *Interface, ctx: *root.Context, comptime Type: type, comptime stmt: []const u8, args: anytype) !?Type {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).queryRowContext(
                ctx,
                Type,
                stmt,
                args,
            ) else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).queryRowContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).queryRowContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).queryRowContext(
                ctx,
                Type,
                stmt,
                args,
            ) else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).queryRowContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).queryRowContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).queryRowContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .none => return error.SQLNotConfigured,
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("queryRowContext");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("queryRowContext", start);
        return r;
    }

    /// Multiple typed rows with a request context.
    pub fn queryRowsContext(self: *Interface, ctx: *root.Context, comptime Type: type, comptime stmt: []const u8, args: anytype) ![]Type {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).queryRowsContext(
                ctx,
                Type,
                stmt,
                args,
            ) else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).queryRowsContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).queryRowsContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).queryRowsContext(
                ctx,
                Type,
                stmt,
                args,
            ) else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).queryRowsContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).queryRowsContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).queryRowsContext(
                ctx,
                Type,
                stmt,
                args,
            ),
            .none => return error.SQLNotConfigured,
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("queryRowsContext");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("queryRowsContext", start);
        return r;
    }

    /// Append typed rows into `list`. Returns the number of rows appended.
    pub fn selectSlice(self: *Interface, ctx: *root.Context, comptime Type: type, list: *std.array_list.Managed(Type), comptime stmt: []const u8, args: anytype) !i64 {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).selectSlice(
                ctx,
                Type,
                list,
                stmt,
                args,
            ) else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).selectSlice(
                ctx,
                Type,
                list,
                stmt,
                args,
            ),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).selectSlice(
                ctx,
                Type,
                list,
                stmt,
                args,
            ),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).selectSlice(
                ctx,
                Type,
                list,
                stmt,
                args,
            ) else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).selectSlice(
                ctx,
                Type,
                list,
                stmt,
                args,
            ),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).selectSlice(
                ctx,
                Type,
                list,
                stmt,
                args,
            ),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).selectSlice(
                ctx,
                Type,
                list,
                stmt,
                args,
            ),
            .none => return error.SQLNotConfigured,
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("selectSlice");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("selectSlice", start);
        return r;
    }

    /// Execute a write statement (INSERT/UPDATE/DELETE). Returns the last insert id.
    pub fn exec(self: *Interface, ctx: *root.Context, comptime stmt: []const u8, args: anytype) !i64 {
        if (self.breaker) |*b| {
            b.before() catch return error.CircuitOpen;
        }
        const start = utils.nowMonotonic();
        const r = switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).execWithContext(
                ctx,
                stmt,
                args,
            ) else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).execWithContext(
                ctx,
                stmt,
                args,
            ),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).execWithContext(
                ctx,
                stmt,
                args,
            ),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).execWithContext(
                ctx,
                stmt,
                args,
            ) else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).execWithContext(
                ctx,
                stmt,
                args,
            ),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).execWithContext(
                ctx,
                stmt,
                args,
            ),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).execWithContext(
                ctx,
                stmt,
                args,
            ),
            .none => return error.SQLNotConfigured,
        } catch |e| {
            if (self.breaker) |*b| {
                b.recordFailure();
            }
            self.dsError("exec");
            return e;
        };
        if (self.breaker) |*b| {
            b.recordSuccess();
        }
        self.dsOk("exec", start);
        return r;
    }

    /// Last inserted row id (after an INSERT).
    /// Panics on an unconfigured handle (`Dialect.none`): this accessor cannot
    /// return an error, and a preceding `exec` on the same handle already failed
    /// with `error.SQLNotConfigured`, so reaching here means reading the result
    /// of a statement that never ran.
    pub fn lastInsertRowID(self: Interface) i64 {
        return switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).lastInsertRowID() else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).lastInsertRowID(),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).lastInsertRowID(),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).lastInsertRowID() else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).lastInsertRowID(),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).lastInsertRowID(),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).lastInsertRowID(),
            .none => @panic("zero: lastInsertRowID() called on ctx.SQL but no SQL backend is configured"),
        };
    }

    /// Number of rows affected by the last write statement. Panics on an
    /// unconfigured handle for the same reason as `lastInsertRowID`.
    pub fn rowsAffected(self: Interface) usize {
        return switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).rowsAffected() else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).rowsAffected(),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).rowsAffected(),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).rowsAffected() else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).rowsAffected(),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).rowsAffected(),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).rowsAffected(),
            .none => @panic("zero: rowsAffected() called on ctx.SQL but no SQL backend is configured"),
        };
    }

    /// Begin a transaction on the underlying backend. On success this handle is
    /// marked as the owner of the transaction.
    pub fn begin(self: *Interface) !void {
        switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) try @as(*SQLite, @ptrCast(@alignCast(self.ptr))).begin() else unreachable,
            .postgres => try @as(*SQL, @ptrCast(@alignCast(self.ptr))).begin(),
            .mock => try @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).begin(),
            .duckdb => if (comptime build_options.duckdb) try @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).begin() else unreachable,
            .clickhouse => try @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).begin(),
            .mysql => try @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).begin(),
            .duckgres => try @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).begin(),
            .none => return error.SQLNotConfigured,
        }
        self.tx_open = true;
    }

    /// Commit the transaction this handle opened.
    pub fn commit(self: *Interface) !void {
        switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) try @as(*SQLite, @ptrCast(@alignCast(self.ptr))).commit() else unreachable,
            .postgres => try @as(*SQL, @ptrCast(@alignCast(self.ptr))).commit(),
            .mock => try @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).commit(),
            .duckdb => if (comptime build_options.duckdb) try @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).commit() else unreachable,
            .clickhouse => try @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).commit(),
            .mysql => try @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).commit(),
            .duckgres => try @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).commit(),
            .none => return error.SQLNotConfigured,
        }
        self.tx_open = false;
    }

    /// Roll back the open transaction (best-effort). Called by request teardown,
    /// so a handler error can't leave a transaction open.
    pub fn rollback(self: *Interface) void {
        if (sharesTransactionState(self.dialect)) {
            // Another request may own the open transaction. Roll back only when
            // this handle opened it; `begin` fails for everyone else meanwhile.
            if (self.tx_open) {
                self.rollbackBackend();
            }
            return;
        }
        // The per-request sessions (Postgres, MySQL, SQLite) track their own
        // transaction, so their backend rollback is a no-op when none is open
        // and safe to call unconditionally.
        self.rollbackBackend();
    }

    fn rollbackBackend(self: *Interface) void {
        switch (self.dialect) {
            .sqlite => if (comptime build_options.sqlite) @as(*SQLite, @ptrCast(@alignCast(self.ptr))).rollback() else unreachable,
            .postgres => @as(*SQL, @ptrCast(@alignCast(self.ptr))).rollback(),
            .mock => @as(*MockBackend, @ptrCast(@alignCast(self.ptr))).rollback(),
            .duckdb => if (comptime build_options.duckdb) @as(*root.DuckDB, @ptrCast(@alignCast(self.ptr))).rollback() else unreachable,
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).rollback(),
            .mysql => @as(*root.MySQL, @ptrCast(@alignCast(self.ptr))).rollback(),
            .duckgres => @as(*root.DuckGres, @ptrCast(@alignCast(self.ptr))).rollback(),
            // `begin` already failed on this handle, so there is nothing to roll
            // back and no error to report from a void function.
            .none => {},
        }
        self.tx_open = false;
    }

    /// `query` alias — single typed row.
    pub fn query(self: *Interface, ctx: *root.Context, comptime Type: type, comptime stmt: []const u8, args: anytype) !?Type {
        return self.queryRow(ctx, Type, stmt, args);
    }

    /// `select` alias — single typed row.
    pub fn select(self: *Interface, ctx: *root.Context, comptime Type: type, comptime stmt: []const u8, args: anytype) !?Type {
        return self.queryRow(ctx, Type, stmt, args);
    }

    /// Return the last upstream failure recorded by the backend, if any. Call
    /// right after catching a `ClickHouseQueryFailed` error to read status/message
    /// (ClickHouse is the zul-http relational backend). All other backends
    /// (Postgres, SQLite, DuckDB, mock) return `null` — their error handling is
    /// untouched. The backend owns the `message` buffer (freed on the next call /
    /// `deinit`); the caller must read it, not free it.
    pub fn lastError(self: Interface) ?root.Error.DataSourceError {
        return switch (self.dialect) {
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).lastError(),
            else => null,
        };
    }
};

// test "datasource interface dispatches through the type-erased handle" {
//     var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
//     defer arena.deinit();
//     const allocator = arena.allocator();

//     // Native-free backend: exercises the dispatch without loading a real
//     // database driver (which aborts under kcov's ptrace and blanks coverage).
//     var mock: MockBackend =.{};
//     const ds = Interface.init(&mock,.mock);

//     var ctx_storage: root.Context = undefined;
//     ctx_storage.allocator = allocator;
//     const ctx = &ctx_storage;

//     // exec -> execWithContext
//     _ = try ds.exec(ctx, "INSERT INTO person (age) VALUES (?)", .{@as(i64, 42)});
//     try std.testing.expectEqual(@as(u32, 1), mock.exec_calls);
//     try std.testing.expectEqual(@as(i64, 1), ds.lastInsertRowID());

//     const Person = struct { id: i64, age: i64 };

//     // queryRow -> MockBackend.queryRow
//     const one = try ds.queryRow(ctx, Person, "SELECT id, age FROM person WHERE id = ?", .{@as(i64, 1)});
//     try std.testing.expectEqual(@as(u32, 1), mock.query_row_calls);
//     try std.testing.expect(one == null);

//     // select alias of queryRow.
//     _ = try ds.select(ctx, Person, "SELECT id, age FROM person WHERE id = ?", .{@as(i64, 1)});
//     try std.testing.expectEqual(@as(u32, 2), mock.query_row_calls);

//     // query alias of queryRow.
//     _ = try ds.query(ctx, Person, "SELECT id, age FROM person WHERE id = ?", .{@as(i64, 1)});
//     try std.testing.expectEqual(@as(u32, 3), mock.query_row_calls);

//     // queryRows -> MockBackend.queryRows (owned, freeable slice).
//     const rows = try ds.queryRows(ctx, Person, "SELECT id, age FROM person ORDER BY id", .{});
//     defer allocator.free(rows);
//     try std.testing.expectEqual(@as(u32, 1), mock.query_rows_calls);
//     try std.testing.expectEqual(@as(usize, 0), rows.len);

//     // selectSlice -> MockBackend.selectSlice.
//     var list = std.array_list.Managed(Person).init(allocator);
//     defer list.deinit();
//     const n = try ds.selectSlice(ctx, Person, &list, "SELECT id, age FROM person ORDER BY id", .{});
//     try std.testing.expectEqual(@as(u32, 1), mock.select_slice_calls);
//     try std.testing.expectEqual(@as(i64, 0), n);

//     // second exec -> rowsAffected.
//     _ = try ds.exec(ctx, "DELETE FROM person WHERE id = ?", .{@as(i64, 1)});
//     try std.testing.expectEqual(@as(u32, 2), mock.exec_calls);
//     try std.testing.expectEqual(@as(usize, 1), ds.rowsAffected());
// }

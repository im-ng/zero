const std = @import("std");
const root = @import("../../zero.zig");
const build_options = @import("build_options");

const SQLite = root.SQLite;
const SQL = root.SQL;
const service = root.circuit_breaker;
const utils = root.utils;

/// Supported database dialects. The runtime resolves `DB_DIALECT`, so one
/// `Interface` handle can reach any configured backend. Callers do not need
/// to know which backend is active. Add new dialects here and add a matching
/// switch case when the backend is implemented.
pub const Dialect = enum {
    sqlite,
    postgres,
    /// In-process DuckDB OLAP SQL engine. This dialect reuses the relational
    /// interface and uses `src/datasource/sql/duckdb.zig` (links `libs/libduckdb.so`).
    duckdb,
    /// ClickHouse columnar OLAP SQL engine over HTTP. This dialect reuses the
    /// relational interface and uses `src/datasource/sql/clickhouse.zig` (HTTP
    /// through `zul`, no native driver). Transactions and `lastInsertRowID` are
    /// no-ops because ClickHouse is eventually consistent.
    clickhouse,
    /// Network DuckDB over the Postgres wire protocol. The front end can be
    /// duckgres or PostDuck. This dialect reuses the relational interface and
    /// uses `src/datasource/sql/duckgres.zig` (pure-Zig `pgz` client, no DuckDB
    /// C library).
    duckgres,
    /// MySQL and MariaDB through the pure-Zig text protocol client in `mysql.zig`.
    mysql,
    /// Test-only dialect backed by `MockBackend`. It lets tests exercise
    /// `Interface` dispatch without a real database driver. This keeps the
    /// coverage build free of native `libsqlite3`, which aborts under kcov's
    /// ptrace and blanks the report.
    mock,
    /// No SQL backend is configured. `ctx.SQL` still exists, so a handler can use
    /// one shape. Every call returns `error.SQLNotConfigured` and never reads the
    /// undefined backend pointer.
    none,
};

/// Native-free backend for tests of `Interface` dispatch. It records calls
/// made through the type-erased handle, so tests can assert that dispatch
/// reached the correct method without a real database.
pub const MockBackend = struct {
    query_row_calls: u32 = 0,
    query_rows_calls: u32 = 0,
    query_row_context_calls: u32 = 0,
    query_rows_context_calls: u32 = 0,
    select_slice_calls: u32 = 0,
    exec_calls: u32 = 0,
    last_id: i64 = 1,
    affected: usize = 1,
    /// Counters for the three transaction calls. Tests use them to assert that
    /// `Interface` dispatched the call or deliberately skipped it.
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

/// Unified, type-erased SQL datasource interface.
/// Usage (same as `ctx.SQL`):
///   const user = try ctx.SQL.queryRow(User, "SELECT...", .{});
///   const rows = try ctx.SQL.queryRows(User, alloc, "SELECT...", .{});
///   try ctx.SQL.selectSlice(User, &list, "SELECT...", .{});
pub const Interface = struct {
    ptr: *anyopaque,
    dialect: Dialect,
    /// Optional circuit breaker for all backend calls. When `null`, calls pass
    /// through without tripping or fail-fast. Set `SQL_CIRCUIT_BREAKER_ENABLE` to
    /// enable it.
    breaker: ?service.CircuitBreaker = null,
    /// Optional metrics registry. When `null`, the handle emits no datasource
    /// metrics. `wireDatasource` and `Context.init` fill it from `container.metricz`.
    metricz: ?*root.metricz = null,
    /// Set when this handle opens a transaction with `begin`. Cleared when
    /// `commit` or `rollback` closes it. Each request has its own copy of the
    /// handle, so the flag means this request owns the open transaction.
    tx_open: bool = false,

    /// Build a handle when the app configured no SQL backend. The dialect is
    /// `.none`. Every method checks the dialect before it touches `ptr`, so the
    /// undefined pointer is never dereferenced.
    pub fn unconfigured() Interface {
        return .{ .ptr = undefined, .dialect = .none };
    }

    /// Build a handle from a concrete backend pointer and its dialect.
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

    /// Return true when transaction state lives on one object shared by all
    /// requests. DuckDB uses one connection, and DuckGres keeps `transaction_conn`
    /// on the shared backend. These backends cannot tell which request owns the
    /// open transaction, so only the handle that opened it may roll it back.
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

    /// Return one typed row, or `null` when the query matches no rows.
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

    /// Return all typed rows in a caller-owned slice.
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

    /// Return one typed row and pass the request context for tracing and metrics.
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

    /// Return all typed rows and pass the request context for tracing and metrics.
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

    /// Append typed rows to `list` and return the number of rows appended.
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

    /// Execute a write statement (INSERT, UPDATE, or DELETE). Return the last
    /// insert ID.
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

    /// Return the last inserted row ID after an INSERT. It panics on an
    /// unconfigured handle (`Dialect.none`) because it cannot return an error.
    /// A preceding `exec` on that handle already failed with
    /// `error.SQLNotConfigured`.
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

    /// Return the number of rows affected by the last write statement. It panics
    /// on an unconfigured handle for the same reason as `lastInsertRowID`.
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

    /// Begin a transaction on the backend. On success, this handle becomes the
    /// transaction owner.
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

    /// Commit the transaction that this handle opened.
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

    /// Roll back the open transaction on a best-effort basis. Request teardown
    /// calls this, so a handler error cannot leave a transaction open.
    pub fn rollback(self: *Interface) void {
        if (sharesTransactionState(self.dialect)) {
            // Another request can own the open transaction. Roll back only if this
            // handle opened it. `begin` fails for other handles in the meantime.
            if (self.tx_open) {
                self.rollbackBackend();
            }
            return;
        }
        // Per-request sessions (Postgres, MySQL, SQLite) track their own
        // transaction. Their backend rollback is a no-op when no transaction is
        // open, so an unconditional call is safe.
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
            // `begin` already failed on this handle. There is nothing to roll back,
            // and this void function cannot report an error.
            .none => {},
        }
        self.tx_open = false;
    }

    /// Alias of `queryRow` that returns one typed row.
    pub fn query(self: *Interface, ctx: *root.Context, comptime Type: type, comptime stmt: []const u8, args: anytype) !?Type {
        return self.queryRow(ctx, Type, stmt, args);
    }

    /// Alias of `queryRow` that returns one typed row.
    pub fn select(self: *Interface, ctx: *root.Context, comptime Type: type, comptime stmt: []const u8, args: anytype) !?Type {
        return self.queryRow(ctx, Type, stmt, args);
    }

    /// Return the last upstream failure that the backend recorded, or `null`.
    /// Call it right after catching `ClickHouseQueryFailed` to read the status and
    /// message. Only ClickHouse implements this; all other backends return `null`.
    /// The backend owns the `message` buffer and frees it on the next call or
    /// `deinit`, so the caller must read it and must not free it.
    pub fn lastError(self: Interface) ?root.Error.DataSourceError {
        return switch (self.dialect) {
            .clickhouse => @as(*root.ClickHouse, @ptrCast(@alignCast(self.ptr))).lastError(),
            else => null,
        };
    }
};

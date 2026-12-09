const std = @import("std");
const root = @import("zero.zig");

// API freeze gate for 0.5.5.
//
// `docs/PUBLIC_API.md` says the public surface is frozen and later breaks need
// a deprecation window. A document cannot enforce that, so this test pins the
// public names of the types every app touches. To add, rename or remove a
// public name, update the matching list in the same change. The test fails
// until you do, which turns an accidental rename into a deliberate decision.

const frozen_context_methods = [_][]const u8{
    "any",
    "bind",
    "bindProto",
    "cleanup",
    "cliParam",
    "debug",
    "deinit",
    "deleteFileFromStore",
    "endSpan",
    "err",
    "fatal",
    "file",
    "getAuthClaims",
    "getAuthKey",
    "getCorrelationID",
    "getFile",
    "getFileFromStore",
    "getFileStore",
    "getKVStore",
    "getPubSub",
    "getPubSubAvailability",
    "getPublisher",
    "getSQL",
    "getService",
    "getSubscriber",
    "getUsername",
    "graphql",
    "info",
    "init",
    "initCli",
    "json",
    "logger",
    "param",
    "print",
    "println",
    "protobuf",
    "redirect",
    "redirectWith",
    "saveFileToStore",
    "span",
    "startChildSpan",
    "trace",
    "warn",
    "xml",
};

const frozen_context_fields = [_][]const u8{
    "KV",
    "MQ",
    "NATS",
    "NoSQL",
    "PubSub",
    "SQL",
    "Search",
    "Timeseries",
    "FileStore",
    "Graph",
    "KF",
    "action",
    "allocator",
    "baggage",
    "container",
    "io",
    "message",
    "otel_span",
    "params",
    "provider",
    "request",
    "response",
    "wsClient",
    "wsMessage",
};

const frozen_app_names = [_][]const u8{
    "CliHandler",
    "SubCommandOpts",
    "addClickhouse",
    "addCouchbase",
    "addCronJob",
    "addDuckDB",
    "addFileStore",
    "addHealthCheck",
    "addHttpService",
    "addKVStore",
    "addKafkaSubscription",
    "addMigration",
    "addNatsSubscription",
    "addNoSQL",
    "addOAuthKeyRefresher",
    "addOutbox",
    "addPubSub",
    "addPubSubSubscription",
    "addRedisSubscription",
    "addRestHandlers",
    "addSQL",
    "addSearch",
    "addStaticFiles",
    "addSubscription",
    "addTimeseries",
    "addWebsocket",
    "addWebsocketClient",
    "deinit",
    "delete",
    "destroy",
    "get",
    "graphql",
    "health",
    "indexCss",
    "indexHtml",
    "live",
    "logLevelName",
    "metric",
    "new",
    "newCmd",
    "oauthRedirect",
    "oauthRedirectJs",
    "onStartup",
    "parseLogLevel",
    "patch",
    "post",
    "prepareHttpServer",
    "printCliHelp",
    "put",
    "query",
    "rbacFromEnv",
    "rbacFromJson",
    "rbacFromJsonFile",
    "run",
    "runCmd",
    "runMigrations",
    "setLogLevel",
    "shutdownApp",
    "startRemoteLogLevel",
    "startup",
    "subCommand",
    "swaggerInitializerJs",
    "swaggerUIBundle",
    "swaggerUIBundlerPreset",
    "swaggerUICss",
    "swaggerUIJs",
};

fn nameBefore(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Sort a comptime list of names, so a frozen list can be written in any order.
fn sorted(comptime names: anytype) [names.len][]const u8 {
    comptime {
        // Sorting ~100 names needs more than the default comptime budget.
        @setEvalBranchQuota(100_000);
        var out: [names.len][]const u8 = undefined;
        for (names, 0..) |name, i| {
            out[i] = name;
        }
        std.mem.sort([]const u8, &out, {}, nameBefore);
        return out;
    }
}

/// Print the current public names in the shape of a frozen list, so a failed
/// run shows exactly what to paste after an intended change.
fn reportNames(comptime label: []const u8, names: []const []const u8) void {
    std.debug.print("{s}: the public names are now\n", .{label});
    for (names) |name| {
        std.debug.print("    \"{s}\",\n", .{name});
    }
}

fn expectFrozen(comptime label: []const u8, comptime want: anytype, comptime got: anytype) !void {
    const want_sorted = comptime sorted(want);
    const got_sorted = comptime sorted(got);
    var same = want_sorted.len == got_sorted.len;
    // Index by the shorter length so a missing or extra name is a test failure,
    // not a compile error on a two-list `for`.
    for (0..@min(want_sorted.len, got_sorted.len)) |i| {
        if (!std.mem.eql(u8, want_sorted[i], got_sorted[i])) {
            same = false;
            break;
        }
    }
    if (!same) {
        reportNames(label, &got_sorted);
        return error.TestUnexpectedResult;
    }
}

test "api freeze: Context keeps its public methods and fields" {
    try expectFrozen("Context methods", &frozen_context_methods, std.meta.declarations(root.Context));
    try expectFrozen(
        "Context fields",
        &frozen_context_fields,
        @typeInfo(root.Context).@"struct".field_names,
    );

    // How a handle behaves when its backend is absent is part of the contract.
    // `SQL` and `PubSub` stay plain values that fail with a `…NotConfigured`
    // error; the raw pub/sub clients are `null`.
    comptime {
        std.debug.assert(@typeInfo(@FieldType(root.Context, "SQL")) == .@"struct");
        std.debug.assert(@typeInfo(@FieldType(root.Context, "PubSub")) == .@"struct");
        std.debug.assert(@typeInfo(@FieldType(root.Context, "MQ")) == .optional);
        std.debug.assert(@typeInfo(@FieldType(root.Context, "KF")) == .optional);
        std.debug.assert(@typeInfo(@FieldType(root.Context, "NATS")) == .optional);
    }
}

test "api freeze: App keeps its public names" {
    try expectFrozen("App names", &frozen_app_names, std.meta.declarations(root.App));
}

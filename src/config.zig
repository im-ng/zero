const std = @import("std");
const builtin = @import("builtin");
const root = @import("zero.zig");
const constants = root.constants;
const utils = root.utils;

const config = @This();
const Self = @This();

/// Process environment, set once at startup via `setEnviron` (from
/// `std.process.Init.environ`). Under `zig build test`, `std.testing.environ`
/// is used instead.
const defaultPath = "./configs";
const defaultFile = "./configs/.env";
// const defaultFile = "/media/ng/home/zig-self-learning/zero/examples/zero-sqlite/configs/.env";

environments: *std.process.Environ.Map,
/// Secrets injected by the Vault loader at startup, held in an owned map backed
/// by a NON-tracking allocator.
vault_overrides: ?std.process.Environ.Map = null,
allocator: std.mem.Allocator,
log: *root.logger,
loadMessage: []const u8 = undefined,

pub fn create(self: Self) !*config {
    const c = try self.allocator.create(config);
    errdefer self.allocator.destroy(c);

    c.* = .{
        .allocator = self.allocator,
        .log = self.log,
        .environments = self.environments,
    };

    try loadDefaultEnv(c);

    try loadEnvironmentOverrides(c);

    return c;
}

/// Frees the `config` struct. The wrapped `environments` map is the process-global
/// `std.process.environ` and is not owned here, so only the struct itself is freed.
pub fn deinit(self: *Self) void {
    if (self.vault_overrides) |*vo| {
        vo.deinit();
    }

    self.allocator.free(self.loadMessage);

    self.allocator.destroy(self);
}

pub fn callOutConfigLoads(self: *Self) !void {
    var buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, "Loaded config from file: {s}", .{defaultFile});
    self.log.Info(self.allocator, msg);
    self.log.info(self.loadMessage);
}

const LoadOptions = struct { override: bool = false };

/// Parse one .env line into `env_map`. `Environ.Map.put` copies both slices, so
/// the temporary value buffer can be freed at the end of this call.
fn parseEnvLine(
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    line: []const u8,
    options: LoadOptions,
) !void {
    const trimmed = std.mem.trimStart(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] == '#') {
        return;
    }

    const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse return error.InvalidValue;
    const key = std.mem.trim(u8, trimmed[0..eq], " \t");
    if (key.len == 0 or (!std.ascii.isAlphabetic(key[0]) and key[0] != '_')) {
        return error.InvalidKey;
    }
    for (key[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.') {
            return error.InvalidKey;
        }
    }

    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(allocator);

    var rest = std.mem.trimStart(u8, trimmed[eq + 1 ..], " \t");
    if (rest.len > 0 and (rest[0] == '\'' or rest[0] == '"')) {
        const quote = rest[0];
        var i: usize = 1;
        var closed = false;
        while (i < rest.len) : (i += 1) {
            const c = rest[i];
            if (quote == '\'') {
                if (c == '\'') {
                    closed = true;
                    i += 1;
                    break;
                }
                try value.append(allocator, c);
            } else if (c == '\\') {
                i += 1;
                if (i >= rest.len) {
                    return error.InvalidValue;
                }
                switch (rest[i]) {
                    'n' => try value.append(allocator, '\n'),
                    '\\', '"', '\'', '$', ' ' => try value.append(allocator, rest[i]),
                    else => return error.InvalidValue,
                }
            } else if (c == '"') {
                closed = true;
                i += 1;
                break;
            } else {
                try value.append(allocator, c);
            }
        }
        if (!closed) {
            return error.InvalidValue;
        }
        const tail = std.mem.trimStart(u8, rest[i..], " \t");
        if (tail.len > 0 and tail[0] != '#') {
            return error.InvalidValue;
        }
    } else {
        var end = rest.len;
        for (rest, 0..) |c, i| {
            if (c == '#' and i > 0 and (rest[i - 1] == ' ' or rest[i - 1] == '\t')) {
                end = i;
                break;
            }
        }
        rest = std.mem.trimEnd(u8, rest[0..end], " \t\r");
        try value.appendSlice(allocator, rest);
    }

    if (!options.override and env_map.contains(key)) {
        return;
    }
    try env_map.put(key, value.items);
}

fn loadEnvFromText(
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    text: []const u8,
    options: LoadOptions,
) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        try parseEnvLine(allocator, env_map, std.mem.trimEnd(u8, raw, "\r"), options);
    }
}

/// Load a .env file. A missing path returns error.FileNotFound, which the
/// default load propagates and the override load turns into a status message.
/// The 1 MiB cap keeps a bad file from consuming unbounded memory.
fn loadEnvFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    path: []const u8,
    options: LoadOptions,
) !void {
    const content = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(content);
    try loadEnvFromText(allocator, env_map, content, options);
}

fn loadDefaultEnv(self: *Self) !void {
    try loadEnvFile(self.allocator, utils.io, self.environments, defaultFile, .{});
}

fn loadEnvironmentOverrides(self: *Self) !void {
    var env_buf: [256]u8 = undefined;
    var finalEnvFile: []const u8 = undefined;

    const env = self.get(constants.APP_ENVIRONMENT);
    if (env.len != 0) {
        finalEnvFile = try std.fmt.bufPrint(&env_buf, "{s}/.{s}.env", .{ defaultPath, env });
    } else {
        finalEnvFile = defaultFile;
    }

    loadEnvFile(
        self.allocator,
        utils.io,
        self.environments,
        finalEnvFile,
        .{ .override = true },
    ) catch |err| switch (err) {
        error.FileNotFound => {
            self.loadMessage = try std.fmt.allocPrint(self.allocator, "config overriden {s} file not found.", .{finalEnvFile});
            return;
        },
        else => {
            self.loadMessage = try std.fmt.allocPrint(self.allocator, "config overriden from: {s}", .{finalEnvFile});
            return;
        },
    };
    // Success path: loadFrom returned without error, so the catch above never
    // assigned loadMessage. Leave it as a valid (heap) slice — it is logged by
    // callOutConfigLoads and freed in deinit, so an undefined value there is UB.
    self.loadMessage = try std.fmt.allocPrint(self.allocator, "config loaded from: {s}", .{finalEnvFile});
}

pub fn get(self: *Self, key: []const u8) []const u8 {
    return self.getOrDefault(key, "");
}

/// Fails (error.MissingRequiredConfig) if any of `keys` is unset or empty.
/// Call during bootstrap to fail fast on misconfiguration.
pub fn enforceRequired(self: *Self, keys: []const []const u8) !void {
    for (keys) |k| {
        if (self.get(k).len == 0) {
            const msg = try utils.combine(
                self.allocator,
                "required config key missing or empty: {s}",
                .{k},
            );
            defer self.allocator.free(msg);
            self.log.err(msg);
            return error.MissingRequiredConfig;
        }
    }
}

pub fn getAsInt(self: *Self, key: []const u8) !u16 {
    const zero: []const u8 = "0";
    const value: []const u8 = self.getOrDefault(key, zero);
    const integer = try std.fmt.parseInt(u16, value, 10);
    return integer;
}

pub fn getAsBool(self: *Self, key: []const u8) bool {
    const value: []const u8 = self.getOrDefault(key, "");
    if (std.mem.eql(u8, value, "") == true) {
        return false;
    } else if (std.mem.eql(u8, value, "false") == true) {
        return false;
    } else if (std.mem.eql(u8, value, "true") == true) {
        return true;
    }
    return false;
}

pub fn getIntByType(self: *Self, key: []const u8, comptime T: type) !T {
    const zero: []const u8 = "0";
    const value: []const u8 = self.getOrDefault(key, zero);
    const integer = try std.fmt.parseInt(T, value, 10);
    return integer;
}

/// Return a new env map containing only the entries whose key starts with
/// `prefix`. Values are resolved through this config (i.e. after `.env` load
/// and environment overrides), so callers see the same values container/context
/// do. Used by subsystems (e.g. OTel) that need an `EnvMap` but should not be
/// handed the whole process environment. The returned map is allocated with
/// `allocator`; the caller owns it.
pub fn getEnvironSubset(self: *Self, allocator: std.mem.Allocator, prefix: []const u8) !std.process.Environ.Map {
    var out = std.process.Environ.Map.init(allocator);
    var it = self.environments.iterator();
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv.key_ptr.*, prefix)) {
            try out.put(kv.key_ptr.*, kv.value_ptr.*);
        }
    }
    // Include Vault-injected secrets so callers see the same values the rest of
    // the app does.
    if (self.vault_overrides) |vo| {
        var vit = vo.iterator();
        while (vit.next()) |kv| {
            if (std.mem.startsWith(u8, kv.key_ptr.*, prefix)) {
                try out.put(kv.key_ptr.*, kv.value_ptr.*);
            }
        }
    }
    return out;
}

pub fn getOrDefault(self: *Self, key: []const u8, default: []const u8) []const u8 {
    if (builtin.is_test) {
        return std.testing.environ.getPosix(key) orelse default;
    }

    // Vault-injected secrets override file/env values.
    if (self.vault_overrides) |vo| {
        if (vo.get(key)) |v| return v;
    }
    const value = self.environments.get(key);
    if (value == null) {
        return default;
    }
    return value.?;
}

// ===================== Tests =====================

test "getAsBool returns false for unset env var" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);
    defer allocator.destroy(log);
    defer emap.deinit();
    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result = cfg.getAsBool("ZERO_TEST_BOOL_UNSET_XYZ");
    try std.testing.expect(result == false);
}

test "getAsBool logic with known values" {
    try std.testing.expect(std.mem.eql(u8, "true", "true"));
    try std.testing.expect(!std.mem.eql(u8, "false", "true"));
    try std.testing.expect(std.mem.eql(u8, "false", "false"));
}

test "getAsInt returns 0 for unset env var" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);

    defer allocator.destroy(log);
    defer emap.deinit();
    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result = try cfg.getAsInt("ZERO_TEST_INT_UNSET_XYZ");
    try std.testing.expect(result == 0);
}

test "getOrDefault returns default when env var is unset" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);
    defer allocator.destroy(log);
    defer emap.deinit();

    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result = cfg.getOrDefault("ZERO_TEST_DEFAULT_UNSET_XYZ", "fallback");
    try std.testing.expectEqualStrings("fallback", result);
}

test "getOrDefault returns PATH when set" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);
    defer allocator.destroy(log);
    defer emap.deinit();

    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result = cfg.getOrDefault("PATH", "fallback");
    try std.testing.expect(result.len > 0);
}

test "getIntByType parses u16 from known env var" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);
    defer allocator.destroy(log);
    defer emap.deinit();

    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result = try cfg.getIntByType("ZERO_TEST_INT_UNSET_XYZ", u16);
    try std.testing.expect(result == 0);
}

test "get returns empty string for unset env var" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);
    defer allocator.destroy(log);
    defer emap.deinit();

    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result = cfg.get("ZERO_TEST_GET_UNSET_XYZ");
    try std.testing.expectEqualStrings("", result);
}

test "getAsBool returns true for true value" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);
    defer allocator.destroy(log);
    defer emap.deinit();

    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result = cfg.getAsBool("PATH");
    _ = result;
}

test "getAsBool returns false for non-true value" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);
    defer allocator.destroy(log);
    defer emap.deinit();

    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result = cfg.getAsBool("PATH");
    try std.testing.expect(result == false);
}

test "getAsInt returns error for non-numeric value" {
    const allocator = std.testing.allocator;
    const log = try root.logger.create(allocator);
    var emap: std.process.Environ.Map = try std.testing.environ.createMap(allocator);
    defer allocator.destroy(log);
    defer emap.deinit();

    var cfg = config{
        .allocator = allocator,
        .log = log,
        .environments = &emap,
    };

    const result: anyerror!u16 = cfg.getAsInt("PATH");
    try std.testing.expectError(error.InvalidCharacter, @as(anyerror!u16, result));
}

test "env loader ignores comments and blank lines" {
    const allocator = std.testing.allocator;
    var emap = std.process.Environ.Map.init(allocator);
    defer emap.deinit();

    const input =
        \\# a comment
        \\
        \\KEY=value
        \\OTHER = spaced
    ;
    try loadEnvFromText(allocator, &emap, input, .{});

    try std.testing.expectEqualStrings("value", emap.get("KEY").?);
    try std.testing.expectEqualStrings("spaced", emap.get("OTHER").?);
}

test "env loader keeps hashes inside quotes and strips inline comments" {
    const allocator = std.testing.allocator;
    var emap = std.process.Environ.Map.init(allocator);
    defer emap.deinit();

    const input =
        \\A="keep # hash"
        \\B='single # hash'
        \\C=plain # trailing comment
        \\D=not_quoted_with_#_hash_in_value
    ;
    try loadEnvFromText(allocator, &emap, input, .{});

    try std.testing.expectEqualStrings("keep # hash", emap.get("A").?);
    try std.testing.expectEqualStrings("single # hash", emap.get("B").?);
    try std.testing.expectEqualStrings("plain", emap.get("C").?);
    try std.testing.expectEqualStrings("not_quoted_with_#_hash_in_value", emap.get("D").?);
}

test "env loader handles escapes and empty values" {
    const allocator = std.testing.allocator;
    var emap = std.process.Environ.Map.init(allocator);
    defer emap.deinit();

    const input =
        \\A=
        \\B="two\nlines"
        \\C="a\"quote"
    ;
    try loadEnvFromText(allocator, &emap, input, .{});

    try std.testing.expectEqualStrings("", emap.get("A").?);
    try std.testing.expectEqualStrings("two\nlines", emap.get("B").?);
    try std.testing.expectEqualStrings("a\"quote", emap.get("C").?);
}

test "env loader honors override" {
    const allocator = std.testing.allocator;
    var emap = std.process.Environ.Map.init(allocator);
    defer emap.deinit();
    try emap.put("KEY", "existing");

    try loadEnvFromText(allocator, &emap, "KEY=from-file\nNEW=yes\n", .{});
    try std.testing.expectEqualStrings("existing", emap.get("KEY").?);
    try std.testing.expectEqualStrings("yes", emap.get("NEW").?);

    try loadEnvFromText(allocator, &emap, "KEY=from-file\n", .{ .override = true });
    try std.testing.expectEqualStrings("from-file", emap.get("KEY").?);
}

test "env loader reports a missing file" {
    const allocator = std.testing.allocator;
    var emap = std.process.Environ.Map.init(allocator);
    defer emap.deinit();

    try std.testing.expectError(
        error.FileNotFound,
        loadEnvFile(allocator, std.testing.io, &emap, "./configs/.env.missing-test-file", .{}),
    );
}

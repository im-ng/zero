const std = @import("std");
const builtin = @import("builtin");
const utils = @This();
const Self = @This();

const root = @import("zero.zig");
const dateTime = root.zdt.Datetime;

/// Global I/O reactor. `setIo` sets it once at startup. Code that needs the
/// clock or file descriptors under Zig 0.16 `std.Io` uses it.
pub var io: std.Io = if (builtin.is_test) std.testing.io else undefined;

pub fn setIo(i: std.Io) void {
    io = i;
}

pub fn nowMonotonic() std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake);
}

pub fn nowReal() std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .real);
}

pub fn elapsedNanos(start: std.Io.Timestamp) i96 {
    return std.Io.Timestamp.durationTo(start, nowMonotonic()).nanoseconds;
}

pub fn elapsedMs(start: std.Io.Timestamp) f32 {
    return @floatFromInt(@as(u64, @intCast(@divFloor(elapsedNanos(start), 1_000_000))));
}

/// Return the age of a monotonic timestamp in whole milliseconds. Clamp to 0
/// when the timestamp is in the future or at the current time, so freshness
/// comparisons never see a negative age.
pub fn ageMs(t: std.Io.Timestamp) u64 {
    const nanos = std.Io.Timestamp.durationTo(t, nowMonotonic()).nanoseconds;
    if (nanos <= 0) return 0;
    return @intCast(@divFloor(nanos, 1_000_000));
}

/// Return elapsed time in seconds as a float with nanosecond precision. HTTP
/// and service latency histograms use seconds. `elapsedMs` truncates to integer
/// milliseconds, which turns sub-millisecond requests into 0. That collapses
/// `_sum` to 0 and puts every observation in the first bucket.
pub fn elapsedSeconds(start: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(elapsedNanos(start))) / 1_000_000_000.0;
}

// Return an exact-sized, caller-owned slice. Callers must call `allocator.free`
// on it unless the allocator is an arena that frees at scope exit. The previous
// implementation used a fixed 256-byte buffer and returned a subslice. That
// result could not be freed safely (size mismatch causes undefined behavior)
// and could not exceed 256 bytes. `allocPrint` returns an exact slice with no
// such limit.
pub fn combine(allocator: std.mem.Allocator, comptime format: []const u8, value: anytype) ![]const u8 {
    return try std.fmt.allocPrint(allocator, format, value);
}

pub fn toString(allocator: std.mem.Allocator, comptime format: []const u8, value: []const u8) ![]const u8 {
    return try std.fmt.allocPrint(allocator, format, .{value});
}

pub fn toStringFromInt(allocator: std.mem.Allocator, comptime format: []const u8, value: i64) ![]const u8 {
    return try std.fmt.allocPrint(allocator, format, .{value});
}

var log_tz: ?root.zdt.Timezone = null;

/// Set the timezone for log timestamps from `ZERO_LOG_TIMEZONE`. `"utc"` selects
/// UTC, `"local"` or an empty value selects the system zone (`/etc/localtime`),
/// and any other value is an IANA name resolved from the embedded tz database.
/// A resolution failure is ignored and falls back to the system local zone at
/// first use.
pub fn setLogTimezone(name: []const u8) void {
    if (name.len == 0 or std.mem.eql(u8, name, "local")) {
        log_tz = root.zdt.Timezone.tzLocal(utils.io, null) catch null;
        return;
    }
    if (std.mem.eql(u8, name, "utc")) {
        log_tz = root.zdt.Timezone.UTC;
        return;
    }
    log_tz = root.zdt.Timezone.fromTzdata(utils.io, name, null) catch null;
}

/// Return the timezone for log timestamps. Resolve the system local zone
/// lazily on first use, and fall back to UTC if it is unavailable.
fn logTimezone() *const root.zdt.Timezone {
    if (log_tz == null) {
        log_tz = root.zdt.Timezone.tzLocal(utils.io, null) catch null;
    }
    if (log_tz) |*tz| return tz;
    return &root.zdt.Timezone.UTC;
}

pub fn timestampz(allocator: std.mem.Allocator) ![]const u8 {
    const now = dateTime.now(utils.io, .{ .tz = logTimezone() }) catch dateTime.nowUTC(utils.io);
    return try std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}:{d:0>2}", .{ now.hour, now.minute, now.second });
}

/// Like `timestampz`, but format into a caller-provided buffer with no heap
/// allocation. The logger uses this so each log line performs zero allocations
/// on the request and allocator path.
pub fn timestampzBuf(buf: []u8) []const u8 {
    const now = dateTime.now(utils.io, .{ .tz = logTimezone() }) catch dateTime.nowUTC(utils.io);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ now.hour, now.minute, now.second }) catch "";
}

pub fn sqlTimestampz(allocator: std.mem.Allocator) ![]const u8 {
    const now = dateTime.nowUTC(utils.io);
    const yr = @as(u64, @intCast(now.year));

    // Example format: `2000-01-01T07:24:22`.
    return try std.fmt.allocPrint(
        allocator,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}",
        .{ yr, now.month, now.day, now.hour, now.minute, now.second },
    );
}

pub fn DTtimestampz(allocator: std.mem.Allocator, timestamp: ?i64) ![]const u8 {
    const timestampns = @as(i128, @intCast(timestamp.?));
    const now = try dateTime.fromUnix(timestampns, .microsecond, null);
    const yr = @as(u64, @intCast(now.year));

    // Example format: `2021-01-01T07:24:22`.
    return try std.fmt.allocPrint(
        allocator,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}",
        .{ yr, now.month, now.day, now.hour, now.minute, now.second },
    );
}

pub fn toCString(allocator: std.mem.Allocator, value: []const u8) [*c]const u8 {
    var buffer: []u8 = undefined;
    buffer = allocator.alloc(u8, value.len) catch unreachable;
    buffer = std.fmt.bufPrint(buffer, "{s}", .{value}) catch unreachable;
    return @constCast(buffer.ptr);
}

test "combine produces correct output" {
    const allocator = std.heap.page_allocator;
    const result = try combine(allocator, "hello {s}", .{"world"});
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello world", result[0..11]);
}

test "combine formats integer" {
    const allocator = std.heap.page_allocator;
    const result = try combine(allocator, "count: {d}", .{42});
    defer allocator.free(result);
    try std.testing.expectEqualStrings("count: 42", result[0..9]);
}

test "toString wraps string in format" {
    const allocator = std.heap.page_allocator;
    const result = try toString(allocator, "item: {s}", "test");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("item: test", result[0..10]);
}

test "toStringFromInt formats integer" {
    const allocator = std.heap.page_allocator;
    const result = try toStringFromInt(allocator, "val: {d}", 99);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("val: 99", result[0..7]);
}

test "timestampz returns HH:MM:SS format" {
    const allocator = std.heap.page_allocator;
    const result = try timestampz(allocator);
    try std.testing.expect(result.len == 8);
    try std.testing.expect(result[2] == ':');
    try std.testing.expect(result[5] == ':');
}

test "sqlTimestampz returns ISO-like format" {
    const allocator = std.heap.page_allocator;
    const result = try sqlTimestampz(allocator);
    try std.testing.expect(result.len == 19);
    try std.testing.expect(result[4] == '-');
    try std.testing.expect(result[7] == '-');
    try std.testing.expect(result[10] == 'T');
    try std.testing.expect(result[13] == ':');
    try std.testing.expect(result[16] == ':');
}

test "toCString returns null-terminated pointer" {
    const allocator = std.heap.page_allocator;
    const result: [*c]const u8 = toCString(allocator, "hello");
    try std.testing.expectEqualStrings("hello", std.mem.sliceTo(result, 0));
}

test "toCString handles empty string" {
    const allocator = std.heap.page_allocator;
    const result: [*c]const u8 = toCString(allocator, "x");
    try std.testing.expectEqualStrings("x", std.mem.sliceTo(result, 0));
}

test "combine handles empty format" {
    const allocator = std.heap.page_allocator;
    const result = try combine(allocator, "{s}", .{""});
    try std.testing.expectEqualStrings("", result[0..0]);
}

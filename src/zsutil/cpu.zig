const std = @import("std");
const root = @import("../zero.zig");
const utils = root.utils;
const Context = root.Context;

/// Path to the CPU information file.
const cpu_file = "/proc/cpuinfo";

/// Path to the CPU usage statistics file.
const stat_file = "/proc/stat";

/// Delay in nanoseconds between CPU usage samples.
const update_interval = 100 * std.time.ns_per_ms;

/// CPU information.
pub const CpuInfo = struct {
    /// CPU vendor ID.
    vendor_id: []const u8 = "",
    /// CPU family.
    cpu_family: []const u8 = "",
    /// CPU model.
    model: []const u8 = "",
    /// CPU model name.
    model_name: []const u8 = "",
    /// CPU microcode.
    microcode: []const u8 = "",
    /// CPU cache size.
    cache_size: []const u8 = "",
    /// Number of CPU cores.
    cpu_cores: []const u8 = "",
    cpu_speed: []const u8 = "",
};

/// Returns CPU information from `root.sysinfo.gather`.
/// Delegates to `zf.gather`, so this works on macOS (sysctl) and Linux
/// (/proc/cpuinfo) instead of reading /proc directly.
pub fn info(ctx: *Context) !CpuInfo {
    var sys = root.sysinfo.gather.gather(ctx.allocator, utils.io);
    defer sys.deinit();

    const a = ctx.allocator;
    var cpuinfo = CpuInfo{};
    cpuinfo.vendor_id = dupeOrEmpty(a, sys.cpu_vendor);
    cpuinfo.cpu_family = dupeOrEmpty(a, sys.cpu_family);
    cpuinfo.model = dupeOrEmpty(a, sys.cpu_model);
    cpuinfo.model_name = dupeOrEmpty(a, sys.cpu_model_name);
    cpuinfo.microcode = dupeOrEmpty(a, sys.microcode);
    cpuinfo.cache_size = dupeOrEmpty(a, sys.l1_cache);

    if (sys.cpu_cores) |c| {
        var buf: [32]u8 = undefined;
        cpuinfo.cpu_cores = try a.dupe(u8, try std.fmt.bufPrint(&buf, "{d}", .{c}));
    }
    if (sys.cpu_speed) |s| {
        var buf: [32]u8 = undefined;
        cpuinfo.cpu_speed = try a.dupe(u8, try std.fmt.bufPrint(&buf, "{d:.2}", .{s}));
    }

    return cpuinfo;
}

/// Duplicates `value` into `allocator`, or returns an empty slice when `value` is null.
fn dupeOrEmpty(allocator: std.mem.Allocator, value: ?[]const u8) []const u8 {
    if (value) |v| return allocator.dupe(u8, v) catch "";
    return "";
}

/// Sets `value` when `line` starts with `section`. Parses the text after `:` by field type.
fn setValue(allocator: std.mem.Allocator, comptime T: type, value: *T, line: []const u8, section: []const u8) !void {
    if (std.mem.startsWith(u8, line, section)) {
        const index = std.mem.indexOf(u8, line, ":").? + 2;
        value.* = switch (T) {
            u8, u16, u32 => try std.fmt.parseInt(T, line[index..], 10),
            f16, f32 => try std.fmt.parseFloat(T, line[index..]),
            else => try std.mem.Allocator.dupe(allocator, u8, line[index..]),
        };
    }
}

/// Returns CPU usage percentage over `update_interval` nanoseconds.
/// Takes two samples and compares them.
pub fn percentageUsed() !f32 {
    const prev_stats = try usage();
    std.Io.sleep(utils.io, std.Io.Duration.fromNanoseconds(update_interval), .awake) catch {};
    const curr_stats = try usage();
    return calculateCpuUsage(prev_stats, curr_stats);
}

/// Reads aggregate CPU usage from `/proc/stat`.
/// Returns `error.CpuUsageInvalidData` when the `cpu` line is absent.
pub fn usage() !CpuUsage {
    const file = try std.Io.Dir.openFileAbsolute(utils.io, stat_file, .{});
    defer file.close(utils.io);

    var buffer: [256]u8 = undefined;
    const bytes_read = try file.readPositionalAll(utils.io, &buffer, 0);
    const data = buffer[0..bytes_read];

    var lines = std.mem.splitSequence(u8, data, "\n");
    if (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "cpu")) {
            var parts = std.mem.splitSequence(u8, line[getFirstNumber(line)..], " ");
            return .{
                .user = try std.fmt.parseInt(u64, parts.next().?, 10),
                .nice = try std.fmt.parseInt(u64, parts.next().?, 10),
                .system = try std.fmt.parseInt(u64, parts.next().?, 10),
                .idle = try std.fmt.parseInt(u64, parts.next().?, 10),
                .iowait = try std.fmt.parseInt(u64, parts.next().?, 10),
            };
        }
    }
    return error.CpuUsageInvalidData;
}

/// Returns the index of the first digit in `str`.
/// Falls back to 4 for the `cpu ` prefix.
fn getFirstNumber(str: []const u8) usize {
    for (str, 0..) |char, i| {
        if (std.ascii.isDigit(char)) {
            return i;
        }
    }
    return 4;
}

/// CPU usage statistics.
const CpuUsage = struct {
    /// Time spent in user mode.
    user: u64,
    /// Time spent in user mode with low priority (nice).
    nice: u64,
    /// Time spent in system mode.
    system: u64,
    /// Time spent in the idle task.
    idle: u64,
    /// Time spent waiting for I/O to complete.
    iowait: u64,

    fn getTotal(self: CpuUsage) u64 {
        return self.user + self.nice + self.system + self.idle + self.iowait;
    }
};

/// Returns the CPU usage percentage between `prev` and `curr`.
fn calculateCpuUsage(prev: CpuUsage, curr: CpuUsage) f32 {
    const prev_idle = prev.idle;
    const curr_idle = curr.idle;

    const prev_total: u64 = prev.getTotal();
    const curr_total: u64 = curr.getTotal();

    const total_diff = curr_total - prev_total;
    const idle_diff = curr_idle - prev_idle;
    const res: f32 = (1.0 - (@as(f32, @floatFromInt(idle_diff)) / @as(f32, @floatFromInt(total_diff)))) * 100.0;
    return res;
}

test "getFirstNumber finds first digit" {
    try std.testing.expectEqual(@as(usize, 5), getFirstNumber("cpu  1234 5678"));
    try std.testing.expectEqual(@as(usize, 3), getFirstNumber("cpu1234 5678"));
    try std.testing.expectEqual(@as(usize, 4), getFirstNumber("cpu  "));
    try std.testing.expectEqual(@as(usize, 0), getFirstNumber("1234"));
}

test "calculateCpuUsage computes percentage" {
    const prev = CpuUsage{ .user = 100, .nice = 10, .system = 50, .idle = 200, .iowait = 20 };
    const curr = CpuUsage{ .user = 200, .nice = 15, .system = 80, .idle = 300, .iowait = 25 };
    const result = calculateCpuUsage(prev, curr);
    try std.testing.expect(result > 0);
    try std.testing.expect(result <= 100.0);
}

test "CpuUsage getTotal sums all fields" {
    const c = CpuUsage{ .user = 100, .nice = 10, .system = 50, .idle = 200, .iowait = 20 };
    try std.testing.expectEqual(@as(u64, 380), c.getTotal());
}

test "setValue parses string field" {
    const allocator = std.testing.allocator;
    var val: []const u8 = "";
    try setValue(allocator, []const u8, &val, "vendor_id\t: GenuineIntel", "vendor_id");
    try std.testing.expectEqualStrings("GenuineIntel", val);
    allocator.free(val);
}

test "setValue parses numeric field" {
    var val: u32 = 0;
    try setValue(std.testing.allocator, u32, &val, "cpu cores\t: 8", "cpu cores");
    try std.testing.expectEqual(@as(u32, 8), val);
}

test "setValue ignores non-matching line" {
    var val: []const u8 = "original";
    try setValue(std.testing.allocator, []const u8, &val, "model name\t: Intel", "vendor_id");
    try std.testing.expectEqualStrings("original", val);
}

const std = @import("std");
const testing = std.testing;
const root = @import("../zero.zig");
const utils = root.utils;

/// Reads process statistics from the `/proc/process-id/status` file `path` and
/// returns a `ProcessStatus` with the parsed values.
pub fn usage(allocator: std.mem.Allocator, path: []const u8) !ProcessStatus {
    const file = try std.Io.Dir.openFileAbsolute(utils.io, path, .{});
    defer file.close(utils.io);

    var buffer: [1024]u8 = undefined;
    const bytes_read = try file.readPositionalAll(utils.io, &buffer, 0);

    const contents = buffer[0..bytes_read];

    var lines = std.mem.splitSequence(u8, contents, "\n");
    var info = ProcessStatus{};
    while (lines.next()) |line| {
        try setValue(allocator, &info.vmHWM, line, "VmHWM:");
        try setValue(allocator, &info.vmRSS, line, "VmRSS:");
        try setValue(allocator, &info.rssAnon, line, "RssAnon:");
        try setValue(allocator, &info.rssFile, line, "RssFile:");
        try setValue(allocator, &info.threads, line, "Threads:");
    }

    return info;
}

/// Parses the value for field `section` from `line` and stores it in `value`.
fn setValue(allocator: std.mem.Allocator, value: *u64, line: []const u8, section: []const u8) !void {
    if (std.mem.startsWith(u8, line, section)) {
        const v = std.mem.trim(u8, line[section.len..], " kB");

        var builder = std.array_list.Managed(u8).init(allocator);
        defer builder.deinit();

        for (v) |char| {
            if (char == '\t') {
                continue;
            } else {
                try builder.append(char);
            }
        }
        const trimmed = try builder.toOwnedSlice();
        defer allocator.free(trimmed);

        _ = std.mem.replace(u8, trimmed, " ", "", trimmed);

        value.* = try std.fmt.parseInt(u64, trimmed, 10);
    }
}

/// Current process status information.
pub const ProcessStatus = struct {
    threads: u64 = 0,
    rssAnon: u64 = 0,
    rssFile: u64 = 0,
    vmHWM: u64 = 0,
    vmRSS: u64 = 0,
};

test "setValue parses VmHWM line" {
    const allocator = std.testing.allocator;
    var val: u64 = 0;
    try setValue(allocator, &val, "VmHWM:    12345 kB", "VmHWM:");
    try std.testing.expect(val == 12345);
}

test "setValue parses Threads line" {
    const allocator = std.testing.allocator;
    var val: u64 = 0;
    try setValue(allocator, &val, "Threads:\t4", "Threads:");
    try std.testing.expect(val == 4);
}

test "setValue ignores non-matching line" {
    const allocator = std.testing.allocator;
    var val: u64 = 99;
    try setValue(allocator, &val, "VmRSS:     5000 kB", "VmHWM:");
    try std.testing.expect(val == 99);
}

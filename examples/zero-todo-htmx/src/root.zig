//! By convention, root.zig is the root source file of a library.
const std = @import("std");

pub fn bufferedPrint() !void {
    // Stdout carries the actual output of the application. For example, a gzip
    // implementation must send only compressed bytes to stdout, not debug
    // messages.
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    try stdout.print("Run `zig build test` to run the tests.\n", .{});

    try stdout.flush(); // Flush before exit.
}

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

test "basic add functionality" {
    try std.testing.expect(add(3, 7) == 10);
}

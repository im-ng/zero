const std = @import("std");
const constants = @import("constants.zig");
const generator = @import("migration/generator.zig");

pub fn run(args: std.process.Args, io: std.Io) !void {
    var it = std.process.Args.Iterator.init(args);

    // Skip argv[0], the program name.
    _ = it.next();

    const cmd = it.next() orelse {
        printHelp(io);
        return;
    };

    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        printHelp(io);
        return;
    }

    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-v")) {
        std.debug.print("zero {s}\n", .{constants.FRAMEWORK_VERSION});
        return;
    }

    if (std.mem.eql(u8, cmd, "migrator")) {
        const sub = it.next() orelse {
            printHelp(io);
            return;
        };
        if (!std.mem.eql(u8, sub, "add")) {
            printHelp(io);
            return;
        }

        var name: ?[]const u8 = null;
        while (it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--name")) {
                name = it.next() orelse {
                    std.debug.print("error: --name requires a value\n", .{});
                    return error.MissingNameValue;
                };
            } else if (std.mem.startsWith(u8, arg, "--name=")) {
                name = arg["--name=".len..];
            } else {
                std.debug.print("error: unknown flag '{s}'\n", .{arg});
                return error.UnknownFlag;
            }
        }

        if (name == null) {
            std.debug.print("error: migrator add requires --name <name>\n", .{});
            return error.MissingName;
        }

        generator.add(std.heap.page_allocator, name.?, io) catch |err| switch (err) {
            error.MigrationAlreadyExists => return,
            else => return err,
        };
        return;
    }

    std.debug.print("error: unknown command '{s}'\n", .{cmd});
    printHelp(io);
}

fn printHelp(io: std.Io) void {
    const out = std.Io.File.stdout();
    out.writeStreamingAll(io,
        \\zero - the zero framework CLI
        \\
        \\Usage:
        \\  zero --help
        \\  zero --version
        \\  zero migrator add --name <name>
        \\
        \\Commands:
        \\  migrator add --name <name>   Scaffold a new migration in src/migrations/
        \\
        \\Options:
        \\  -v, --version                Print the zero server version
        \\
    ) catch {};
}

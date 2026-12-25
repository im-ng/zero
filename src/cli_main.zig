//! Entry point for the prebuilt `zero` CLI (the migrator).
//!
//! The release binary needs no framework datasources. This root module imports
//! only the CLI and the migration generator. With this small graph, the binary
//! compiles for the pinned target and links only libc.
const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !void {
    return cli.run(init.minimal.args, init.io);
}

//! Entry point for the prebuilt `zero` CLI (the migrator).
//!
//! The release binary needs none of the framework's datasources, so this root
//! module imports only the CLI and the migration generator. Keeping the graph
//! this small means the shipped binary compiles from the pinned target query
//! alone and links nothing beyond libc.
const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !void {
    return cli.run(init.minimal.args, init.io);
}

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const kafka = b.option(bool, "kafka", "Enable Kafka/RDKafka pub-sub support (default on)") orelse true;
    const duckdb = b.option(bool, "duckdb", "Enable DuckDB in-process OLAP support (default on)") orelse true;
    const sqlite = b.option(bool, "sqlite", "Enable SQLite in-process SQL support (default on)") orelse true;

    const zero = b.dependency("zero", .{ .kafka = kafka, .duckdb = duckdb, .sqlite = sqlite });
    // `protobuf` is needed only at build time for the codegen step below. At
    // compile time the generated structs reach the codec through `zero.protobuf`
    // (the `zero` framework re-exports it), so the example never imports the
    // bare `protobuf` module directly in its source.
    const protobuf = b.dependency("protobuf", .{});
    const protobuf_mod = @import("protobuf");

    const exe = b.addExecutable(.{
        .name = "proto",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    exe.root_module.addImport("zero", zero.module("zero"));

    // Generate Zig structs from the.proto definitions under `proto/`. Run
    // `zig build gen-proto` whenever the.proto changes. The first run downloads
    // Google's protoc (cached in the zig global cache); pass a local binary via
    // `.protoc = b.path("protoc")` to build fully offline.
    const gen_proto = b.step("gen-proto", "Generate Zig structs from .proto definitions");
    const protoc_step = protobuf_mod.RunProtocStep.create(protobuf.builder, target, .{
        .destination_directory = b.path("src/proto"),
        .source_files = &.{
            b.path("proto/crud.proto"),
        },
        .include_directories = &.{
            b.path("."),
        },
    });
    gen_proto.dependOn(protoc_step.step);

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("proto", "Run the protobuf-over-http example server");
    run_step.dependOn(&run_cmd.step);
}

const std = @import("std");
const common = @import("build_common.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const features = common.Features.init(b);
    // Resolve every dependency once. build/common.zig owns the wiring so a new
    // module (or optional backend) is added in one place, not five.
    const deps = common.Deps.init(b, target, optimize, features);

    const zero_module = b.addModule("zero", .{
        .root_source_file = b.path("src/zero.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    common.wire(zero_module, deps, features, target);

    // Test, integration, validation and bench modules share the exact same
    // dependency set; only their root source file differs.
    const roots = [_][]const u8{
        "src/tests.zig",
        "src/tests_integration.zig",
        "src/tests_validation.zig",
        "src/bench/main.zig",
    };
    var modules: [roots.len]*std.Build.Module = undefined;
    for (roots, 0..) |root, i| {
        const module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        common.wire(module, deps, features, target);
        module.addImport("zero", zero_module);
        modules[i] = module;
    }

    // Zig 0.16 Debug emits DWARFv5 with one DW_AT_rnglists_base per CU; kcov
    // silently drops every CU after the first (kcov issue #496), blanking the
    // coverage report. use_llvm emits a single merged DWARFv4 CU instead.
    const unit_tests = b.addTest(.{
        .root_module = modules[0],
        .use_llvm = true,
    });

    // Integration tests drive real native drivers, so they are excluded from
    // the kcov-traced unit build and run via their own step.
    const integration_tests = b.addTest(.{ .root_module = modules[1] });
    const run_integration = b.addRunArtifact(integration_tests);
    const integration_step = b.step("test-integration", "Run integration tests (real database)");
    integration_step.dependOn(&run_integration.step);

    // Memory-validation harness: allocations under Context released per
    // request / cron tick / pubsub message. Also excluded from kcov.
    const validation_tests = b.addTest(.{ .root_module = modules[2] });
    const run_validation = b.addRunArtifact(validation_tests);
    const validation_step = b.step("test-validation", "Validate Context memory management (HTTP/cron/pubsub)");
    validation_step.dependOn(&run_validation.step);

    // HTTP load/benchmark harness: starts the real zero App and drives it with
    // zul.http.Client. Run ./zig-out/bin/bench directly, not `zig build run`.
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = modules[3] });
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    const bench_step = b.step("bench", "Build the HTTP load/benchmark harness");
    bench_step.dependOn(&install_bench.step);

    const test_step = b.step("test", "Run tests");
    const coverage = b.option(bool, "coverage", "enable code coverage using kcov") orelse false;
    if (coverage) {
        const mkdir_kcov = b.addSystemCommand(&.{ "mkdir", "-p", "zig-out/kcov" });
        const run_kcov = b.addSystemCommand(&.{
            "kcov",
            "--clean",
            "--include-path=src/",
            "zig-out/kcov",
        });
        run_kcov.addArtifactArg(unit_tests);
        run_kcov.step.dependOn(&mkdir_kcov.step);
        test_step.dependOn(&unit_tests.step);
        test_step.dependOn(&run_kcov.step);
    } else {
        const run_exe_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_exe_tests.step);
    }

    // The shipped `zero` binary is the migrator CLI only. It has its own root
    // module so the release build links nothing beyond libc — no datasources,
    // no OpenSSL, no Kafka.
    const cli_module = b.createModule(.{
        .root_source_file = b.path("src/cli_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const binary = b.addExecutable(.{ .name = "zero", .root_module = cli_module });
    const install_zero = b.addInstallArtifact(binary, .{});
    const zero_step = b.step("zero", "Build the zero CLI (./zig-out/bin/zero)");
    zero_step.dependOn(&install_zero.step);

    // `zig build` (the default step) also produces the zero CLI.
    b.getInstallStep().dependOn(&install_zero.step);

    // Protobuf code generation. The first run downloads protoc; pass a local
    // binary with `.protoc = b.path("protoc")` to build fully offline.
    const protobuf_mod = @import("protobuf");
    const gen_proto = b.step("gen-proto", "Generate Zig structs from .proto definitions");
    const protoc_step = protobuf_mod.RunProtocStep.create(deps.protobuf_dep.builder, target, .{
        .destination_directory = b.path("src/proto"),
        .source_files = &.{
            b.path("proto/example.proto"),
        },
        .include_directories = &.{
            b.path("."),
        },
    });
    gen_proto.dependOn(protoc_step.step);
}

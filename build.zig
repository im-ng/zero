const std = @import("std");
const common = @import("build_common.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const features = common.Features.init(b);
    // Resolve dependency wiring once. `build_common.zig` owns it, so a new
    // module or backend changes one file.
    const deps = common.Deps.init(b, target, optimize, features);

    const zero_module = b.addModule("zero", .{
        .root_source_file = b.path("src/zero.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    common.wire(zero_module, deps, features, target);

    // The test, integration, validation and bench modules use the same
    // dependencies. Only the root source file differs.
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

    // kcov drops DWARFv5 compile units after the first one (kcov issue #496).
    // LLVM emits one merged DWARFv4 unit instead.
    const unit_tests = b.addTest(.{
        .root_module = modules[0],
        .use_llvm = true,
    });

    // Integration tests use native drivers. They run outside the kcov unit
    // build.
    const integration_tests = b.addTest(.{ .root_module = modules[1] });
    const run_integration = b.addRunArtifact(integration_tests);
    const integration_step = b.step("test-integration", "Run integration tests (real database)");
    integration_step.dependOn(&run_integration.step);

    // Validation checks that request, cron and pubsub allocations are freed.
    // It runs outside kcov.
    const validation_tests = b.addTest(.{ .root_module = modules[2] });
    const run_validation = b.addRunArtifact(validation_tests);
    const validation_step = b.step("test-validation", "Validate Context memory management (HTTP/cron/pubsub)");
    validation_step.dependOn(&run_validation.step);

    // Bench builds the real App and drives it with `zul.http.Client`. Run
    // `./zig-out/bin/bench` directly.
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

    // The `zero` binary contains only the migrator CLI. Its root module keeps
    // the release binary on libc, without datasources, OpenSSL or Kafka.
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

    // The default `zig build` step also builds the zero CLI.
    b.getInstallStep().dependOn(&install_zero.step);

    // The first protobuf run downloads `protoc`. Pass
    // `.protoc = b.path("protoc")` to build offline.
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

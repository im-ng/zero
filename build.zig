const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Feature flags: keep a subsystem out of the build when its native library
    // (librdkafka / libduckdb) is unavailable. Both default to on so the build
    // is unchanged unless explicitly disabled.
    const kafka_enabled = b.option(bool, "kafka", "Build with Apache Kafka (librdkafka) support") orelse true;
    const duckdb_enabled = b.option(bool, "duckdb", "Build with DuckDB (in-process OLAP SQL) support") orelse true;

    // macOS Homebrew installs rdkafka into a versioned Cellar directory. Resolve
    // it at configure time instead of hardcoding a version; on non-macOS (or when
    // the Cellar is absent) we rely on pkg-config via linkSystemLibrary below.
    const rdkafka_prefix: ?[]const u8 = blk: {
        if (!kafka_enabled or builtin.os.tag != .macos) break :blk null;
        var dir = std.Io.Dir.openDirAbsolute(b.graph.io, "/usr/local/Cellar/librdkafka", .{ .iterate = true }) catch break :blk null;
        defer dir.close(b.graph.io);
        var it = std.Io.Dir.iterate(dir);
        while (it.next(b.graph.io) catch break :blk null) |entry| {
            if (entry.kind == .directory) {
                break :blk std.fmt.allocPrint(b.allocator, "/usr/local/Cellar/librdkafka/{s}", .{entry.name}) catch break :blk null;
            }
        }
        break :blk null;
    };
    const rdkafka_include: ?[]const u8 = if (rdkafka_prefix) |p| std.fmt.allocPrint(b.allocator, "{s}/include", .{p}) catch null else null;
    const rdkafka_lib: ?[]const u8 = if (rdkafka_prefix) |p| std.fmt.allocPrint(b.allocator, "{s}/lib", .{p}) catch null else null;

    const build_options = b.addOptions();
    build_options.addOption(bool, "kafka", kafka_enabled);
    build_options.addOption(bool, "duckdb", duckdb_enabled);
    const build_options_mod = build_options.createModule();

    const module = b.addModule("zero", .{
        .root_source_file = b.path("src/zero.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("build_options", build_options_mod);

    // OpenTelemetry SDK (alpha). The `sdk` module links libc itself; we also set
    // link_libc on the zero module so every consumer artifact links libc too.
    // opentelemetry declares a preferred optimize mode, so its build accepts
    // a `-Drelease` bool rather than `-Doptimize`; map our mode onto it
    // (non-Debug builds land on the dependency's preferred ReleaseSafe).
    const opentelemetry = b.dependency("opentelemetry", .{
        .target = target,
        .release = optimize != .debug,
    });
    module.addImport("opentelemetry-sdk", opentelemetry.module("sdk"));

    // Cross-platform system-info (zf) powers the zsutil cpu/host/memory wrappers
    const zf = b.dependency("zf", .{ .target = target, .optimize = optimize });
    module.addImport("zf", zf.module("zf"));

    // protobuf` is re-exported by `zero` (the generated `*.pb.zig` structs do
    // `@import("zero").protobuf`). It must be wired into the module so the
    // `zero-proto` (and any protobuf) example compiles.
    // protobuf is also instantiated inside the opentelemetry dependency with
    // default args; passing different args here creates a second instance of
    // the same package, and 0.17 rejects one file in two modules. Until the
    // vendored opentelemetry forwards its target, protobuf must stay native.
    // It is not linked into the release CLI, so release artifacts stay
    // portable regardless.
    const protobuf = b.dependency("protobuf", .{});
    module.addImport("protobuf", protobuf.module("protobuf"));

    const pgz = if (builtin.os.tag == .macos)
        b.dependency("pg", .{
            .target = target,
            .optimize = optimize,
            .openssl = true,
            .openssl_include_path = std.Build.LazyPath{ .cwd_relative = "/opt/homebrew/Cellar/openssl@4/4.1.0/include" },
            .openssl_lib_path = std.Build.LazyPath{ .cwd_relative = "/opt/homebrew/Cellar/openssl@4/4.1.0/lib" },
            .openssl_lib_name = "ssl",
        })
    else
        b.dependency("pg", .{ .target = target, .optimize = optimize, .openssl = true });

    module.addImport("pg", pgz.module("pg"));

    const httpz = b.dependency("httpz", .{ .target = target, .optimize = optimize });
    module.addImport("httpz", httpz.module("httpz"));

    const env = b.dependency("dotenv", .{ .target = target, .optimize = optimize });
    module.addImport("dotenv", env.module("dotenv"));

    const zul = b.dependency("zul", .{ .target = target, .optimize = optimize });
    module.addImport("zul", zul.module("zul"));

    const rediz = b.dependency("okredis", .{ .target = target, .optimize = optimize });
    module.addImport("rediz", rediz.module("okredis"));

    const zdt = b.dependency("zdt", .{ .target = target, .optimize = optimize });
    module.addImport("zdt", zdt.module("zdt"));

    const regexp = b.dependency("regexp", .{ .target = target, .optimize = optimize });
    module.addImport("regexp", regexp.module("regex"));

    const mqttz = b.dependency("mqttz", .{ .target = target, .optimize = optimize });
    module.addImport("mqttz", mqttz.module("mqttz"));

    const jwt = b.dependency("zig_jwt", .{ .target = target, .optimize = optimize });
    module.addImport("jwt", jwt.module("zig-jwt"));

    const sqlite = b.dependency("sqlite", .{ .target = target, .optimize = optimize });
    module.addImport("sqlite", sqlite.module("sqlite"));

    const nats = b.dependency("nats", .{ .target = target, .optimize = optimize });
    module.addImport("nats", nats.module("nats"));

    const graphql = b.dependency("graphql", .{ .target = target, .optimize = optimize });
    module.addImport("graphql", graphql.module("graphql"));

    if (kafka_enabled) {
        if (rdkafka_include) |p| module.addIncludePath(.{ .cwd_relative = p });
        if (rdkafka_lib) |p| module.addLibraryPath(.{ .cwd_relative = p });
        module.linkSystemLibrary("rdkafka", .{ .weak = true });
    }

    if (builtin.os.tag == .macos) {
        module.addLibraryPath(.{ .cwd_relative = "/usr/local/lib" });
        module.addRPath(.{ .cwd_relative = "/usr/local/lib" });
    } else {
        // A cross-target link does not search system dirs automatically. Add
        // Debian/Ubuntu's multiarch library directory for libssl/libcrypto.
        const multiarch_lib: ?[]const u8 = switch (target.result.cpu.arch) {
            .x86_64 => "/usr/lib/x86_64-linux-gnu",
            .aarch64 => "/usr/lib/aarch64-linux-gnu",
            .arm => "/usr/lib/arm-linux-gnueabihf",
            else => null,
        };
        if (multiarch_lib) |p| {
            module.addLibraryPath(.{ .cwd_relative = p });
        }
    }
    if (duckdb_enabled) {
        module.linkSystemLibrary("duckdb", .{ .weak = true });
    }

    // System OpenSSL-backed TLS for the MongoDB/Cassandra datasources.
    const openssl_translator = @import("translate_c").Translator;
    // Build-tool dependency: the translate-c executable runs on the HOST
    // during the build, so it stays native even for cross-target compiles.
    // The generated OpenSSL module itself gets `options.target` below.
    const openssl_dep = b.dependency("translate_c", .{});
    const openssl_mod = blk: {
        var t = openssl_translator.init(openssl_dep, .{
            .c_source_file = b.path("src/tls/openssl.h"),
            .target = target,
            .optimize = optimize,
            // Exposes openssl/ssl.h to translate-c via pkg-config on Linux.
            .link_system_libs = &.{.{
                .name = "ssl",
                .options = .{ .use_pkg_config = .yes },
            }},
        });
        if (builtin.os.tag == .macos) {
            t.addIncludePath(.{ .cwd_relative = "/usr/local/opt/openssl@3/include" });
        } else {
            // Debian/Ubuntu split opensslconf.h into a multiarch directory that
            // translate-c does not search by default. Add both paths.
            t.addIncludePath(.{ .cwd_relative = "/usr/include" });
            const multiarch: ?[]const u8 = switch (target.result.cpu.arch) {
                .x86_64 => "x86_64-linux-gnu",
                .aarch64 => "aarch64-linux-gnu",
                .arm => "arm-linux-gnueabihf",
                else => null,
            };
            if (multiarch) |m| {
                const p = std.fmt.allocPrint(
                    b.allocator,
                    "/usr/include/{s}",
                    .{m},
                ) catch "/usr/include";
                t.addIncludePath(.{ .cwd_relative = p });
            }
        }
        break :blk t.mod;
    };
    module.addImport("openssl", openssl_mod);
    module.linkSystemLibrary("ssl", .{});
    module.linkSystemLibrary("crypto", .{});
    if (builtin.os.tag == .macos) {
        module.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/Cellar/openssl@4/4.1.0/lib" });
    }

    // 0.17 dropped `@cImport`, so the librdkafka bindings are generated with
    // the vendored translate-c Translator just like the OpenSSL ones above.
    var rdkafka_mod: ?*std.Build.Module = null;
    if (kafka_enabled) {
        rdkafka_mod = blk: {
            var t = openssl_translator.init(openssl_dep, .{
                .name = "rdkafka",
                .c_source_file = b.path("src/cimport/rdkafka.h"),
                .target = target,
                .optimize = optimize,
            });
            if (rdkafka_include) |p| t.addIncludePath(.{ .cwd_relative = p });
            break :blk t.mod;
        };
        module.addImport("cimport", rdkafka_mod.?);
    }

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_module.addImport("pg", pgz.module("pg"));
    test_module.addImport("httpz", httpz.module("httpz"));
    test_module.addImport("dotenv", env.module("dotenv"));
    test_module.addImport("zul", zul.module("zul"));
    test_module.addImport("rediz", rediz.module("okredis"));
    test_module.addImport("zdt", zdt.module("zdt"));
    test_module.addImport("regexp", regexp.module("regex"));
    test_module.addImport("mqttz", mqttz.module("mqttz"));
    test_module.addImport("jwt", jwt.module("zig-jwt"));
    test_module.addImport("sqlite", sqlite.module("sqlite"));
    test_module.addImport("nats", nats.module("nats"));
    test_module.addImport("protobuf", protobuf.module("protobuf"));
    test_module.addImport("graphql", graphql.module("graphql"));
    test_module.addImport("opentelemetry-sdk", opentelemetry.module("sdk"));
    test_module.addImport("zf", zf.module("zf"));
    test_module.addImport("zero", module);
    test_module.addImport("build_options", build_options_mod);

    if (kafka_enabled) {
        if (rdkafka_include) |p| test_module.addIncludePath(.{ .cwd_relative = p });
        if (rdkafka_lib) |p| test_module.addLibraryPath(.{ .cwd_relative = p });
        test_module.linkSystemLibrary("rdkafka", .{ .weak = true });
        test_module.addImport("cimport", rdkafka_mod.?);
    }

    test_module.addLibraryPath(.{ .cwd_relative = "/usr/local/lib" });
    test_module.addRPath(.{ .cwd_relative = "/usr/local/lib" });
    if (duckdb_enabled) {
        test_module.linkSystemLibrary("duckdb", .{ .weak = true });
    }

    test_module.addImport("openssl", openssl_mod);
    test_module.linkSystemLibrary("ssl", .{});
    test_module.linkSystemLibrary("crypto", .{});
    if (builtin.os.tag == .macos) {
        test_module.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/Cellar/openssl@4/4.1.0/lib" });
    }

    const unit_tests = b.addTest(.{
        .root_module = test_module,
        // Zig 0.16 Debug emits DWARFv5 with one `DW_AT_rnglists_base` per CU;
        // kcov silently drops every CU after the first (kcov issue #496), which
        // blanks the whole `src/` report. use_llvm emits a single merged DWARFv4
        // CU that kcov can attribute.
        .use_llvm = true,
    });

    // Integration tests require a real database driver (native lib) and must not
    // be traced by kcov, which aborts on driver initialization. They run via a
    // separate step that performs no coverage instrumentation.
    const integration_module = b.createModule(.{
        .root_source_file = b.path("src/tests_integration.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    integration_module.addImport("pg", pgz.module("pg"));
    integration_module.addImport("httpz", httpz.module("httpz"));
    integration_module.addImport("dotenv", env.module("dotenv"));
    integration_module.addImport("zul", zul.module("zul"));
    integration_module.addImport("rediz", rediz.module("okredis"));
    integration_module.addImport("zdt", zdt.module("zdt"));
    integration_module.addImport("regexp", regexp.module("regex"));
    integration_module.addImport("mqttz", mqttz.module("mqttz"));
    integration_module.addImport("jwt", jwt.module("zig-jwt"));
    integration_module.addImport("sqlite", sqlite.module("sqlite"));
    integration_module.addImport("nats", nats.module("nats"));
    integration_module.addImport("protobuf", protobuf.module("protobuf"));
    integration_module.addImport("graphql", graphql.module("graphql"));
    integration_module.addImport("opentelemetry-sdk", opentelemetry.module("sdk"));
    integration_module.addImport("zf", zf.module("zf"));
    integration_module.addImport("zero", module);
    integration_module.addImport("build_options", build_options_mod);

    if (kafka_enabled) {
        if (rdkafka_include) |p| integration_module.addIncludePath(.{ .cwd_relative = p });
        if (rdkafka_lib) |p| integration_module.addLibraryPath(.{ .cwd_relative = p });
        integration_module.linkSystemLibrary("rdkafka", .{ .weak = true });
        integration_module.addImport("cimport", rdkafka_mod.?);
    }

    integration_module.addLibraryPath(.{ .cwd_relative = "/usr/local/lib" });
    integration_module.addRPath(.{ .cwd_relative = "/usr/local/lib" });
    if (duckdb_enabled) {
        integration_module.linkSystemLibrary("duckdb", .{ .weak = true });
    }

    integration_module.addImport("openssl", openssl_mod);
    integration_module.linkSystemLibrary("ssl", .{});
    integration_module.linkSystemLibrary("crypto", .{});
    if (builtin.os.tag == .macos) {
        integration_module.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/Cellar/openssl@4/4.1.0/lib" });
    }

    const integration_tests = b.addTest(.{
        .root_module = integration_module,
    });
    const run_integration = b.addRunArtifact(integration_tests);
    const integration_step = b.step("test-integration", "Run integration tests (real database)");
    integration_step.dependOn(&run_integration.step);

    // Memory-validation harness: proves allocations under zero.Context are
    // released per request / cron tick / pubsub message. Uses a counting
    // allocator; excluded from kcov (no coverage instrumentation) like the
    // integration tests.
    const validation_module = b.createModule(.{
        .root_source_file = b.path("src/tests_validation.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    validation_module.addImport("pg", pgz.module("pg"));
    validation_module.addImport("httpz", httpz.module("httpz"));
    validation_module.addImport("dotenv", env.module("dotenv"));
    validation_module.addImport("zul", zul.module("zul"));
    validation_module.addImport("rediz", rediz.module("okredis"));
    validation_module.addImport("zdt", zdt.module("zdt"));
    validation_module.addImport("regexp", regexp.module("regex"));
    validation_module.addImport("mqttz", mqttz.module("mqttz"));
    validation_module.addImport("jwt", jwt.module("zig-jwt"));
    validation_module.addImport("sqlite", sqlite.module("sqlite"));
    validation_module.addImport("nats", nats.module("nats"));
    validation_module.addImport("protobuf", protobuf.module("protobuf"));
    validation_module.addImport("graphql", graphql.module("graphql"));
    validation_module.addImport("opentelemetry-sdk", opentelemetry.module("sdk"));
    validation_module.addImport("zf", zf.module("zf"));
    validation_module.addImport("zero", module);
    validation_module.addImport("build_options", build_options_mod);

    if (kafka_enabled) {
        if (rdkafka_include) |p| validation_module.addIncludePath(.{ .cwd_relative = p });
        if (rdkafka_lib) |p| validation_module.addLibraryPath(.{ .cwd_relative = p });
        validation_module.linkSystemLibrary("rdkafka", .{ .weak = true });
    }

    validation_module.addLibraryPath(.{ .cwd_relative = "/usr/local/lib" });
    validation_module.addRPath(.{ .cwd_relative = "/usr/local/lib" });
    if (duckdb_enabled) {
        validation_module.linkSystemLibrary("duckdb", .{ .weak = true });
    }

    const validation_tests = b.addTest(.{
        .root_module = validation_module,
    });
    const run_validation = b.addRunArtifact(validation_tests);
    const validation_step = b.step("test-validation", "Validate Context memory management (HTTP/cron/pubsub)");
    validation_step.dependOn(&run_validation.step);

    // HTTP load/benchmark harness: starts the real zero App (framework-only,
    // no DB/Redis) and drives it with the in-repo zul.http.Client across a
    // concurrency ramp, reporting req/s + latency percentiles. Run the built
    // binary directly (./zig-out/bin/bench) not via `zig build run` to
    // avoid the --listen=- stdout protocol.
    const bench_module = b.createModule(.{
        .root_source_file = b.path("src/bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_module.addImport("pg", pgz.module("pg"));
    bench_module.addImport("httpz", httpz.module("httpz"));
    bench_module.addImport("dotenv", env.module("dotenv"));
    bench_module.addImport("zul", zul.module("zul"));
    bench_module.addImport("rediz", rediz.module("okredis"));
    bench_module.addImport("zdt", zdt.module("zdt"));
    bench_module.addImport("regexp", regexp.module("regex"));
    bench_module.addImport("mqttz", mqttz.module("mqttz"));
    bench_module.addImport("jwt", jwt.module("zig-jwt"));
    bench_module.addImport("sqlite", sqlite.module("sqlite"));
    bench_module.addImport("nats", nats.module("nats"));
    bench_module.addImport("graphql", graphql.module("graphql"));
    bench_module.addImport("opentelemetry-sdk", opentelemetry.module("sdk"));
    bench_module.addImport("zf", zf.module("zf"));
    bench_module.addImport("zero", module);
    bench_module.addImport("build_options", build_options_mod);

    if (kafka_enabled) {
        if (rdkafka_include) |p| bench_module.addIncludePath(.{ .cwd_relative = p });
        if (rdkafka_lib) |p| bench_module.addLibraryPath(.{ .cwd_relative = p });
        bench_module.linkSystemLibrary("rdkafka", .{ .weak = true });
        bench_module.addImport("cimport", rdkafka_mod.?);
    }

    bench_module.addLibraryPath(.{ .cwd_relative = "/usr/local/lib" });
    bench_module.addRPath(.{ .cwd_relative = "/usr/local/lib" });
    if (duckdb_enabled) {
        bench_module.linkSystemLibrary("duckdb", .{ .weak = true });
    }

    const bench_exe = b.addExecutable(.{
        .name = "bench",
        .root_module = bench_module,
    });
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

    // The shipped `zero` binary is the migrator CLI only. It gets its own root
    // module so the release build compiles from the pinned target query alone
    // and links nothing beyond libc — no datasources, no OpenSSL, no Kafka.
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

    // Protobuf code generation. `zig build gen-proto` compiles.proto files in
    // `proto/` into Zig structs under `src/proto/`. The first run downloads
    // Google's protoc (lazy dep in the protobuf package); pass a local binary
    // via `.protoc = b.path("protoc")` to build fully offline.
    const protobuf_mod = @import("protobuf");
    const gen_proto = b.step("gen-proto", "Generate Zig structs from .proto definitions");
    const protoc_step = protobuf_mod.RunProtocStep.create(protobuf.builder, target, .{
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

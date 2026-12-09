const std = @import("std");
const builtin = @import("builtin");

const Translator = @import("translate_c").Translator;

/// Build-time feature flags. All default to on so existing builds are unchanged.
pub const Features = struct {
    kafka: bool,
    duckdb: bool,
    sqlite: bool,

    pub fn init(b: *std.Build) Features {
        return .{
            .kafka = b.option(bool, "kafka", "Build with Apache Kafka (librdkafka) support") orelse true,
            .duckdb = b.option(bool, "duckdb", "Build with DuckDB (in-process OLAP SQL) support") orelse true,
            .sqlite = b.option(bool, "sqlite", "Build with SQLite (in-process SQL) support") orelse true,
        };
    }
};

/// Every dependency module and native-library path, resolved once per build.
/// The main zero module and the test/validation/bench modules all wire from
/// this single set, so adding a dependency only touches this file.
pub const Deps = struct {
    build_options: *std.Build.Module,
    pg: *std.Build.Module,
    httpz: *std.Build.Module,
    zul: *std.Build.Module,
    rediz: *std.Build.Module,
    zdt: *std.Build.Module,
    cronz: *std.Build.Module,
    mqttz: *std.Build.Module,
    jwt: *std.Build.Module,
    sqlite: ?*std.Build.Module,
    nats: *std.Build.Module,
    graphql: *std.Build.Module,
    opentelemetry: *std.Build.Module,
    zf: *std.Build.Module,
    protobuf: *std.Build.Module,
    protobuf_dep: *std.Build.Dependency,
    openssl: *std.Build.Module,
    cimport: ?*std.Build.Module,
    rdkafka_include: ?[]const u8,
    rdkafka_lib: ?[]const u8,

    pub fn init(
        b: *std.Build,
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.Optimize,
        features: Features,
    ) Deps {
        const build_options = b.addOptions();
        build_options.addOption(bool, "kafka", features.kafka);
        build_options.addOption(bool, "duckdb", features.duckdb);
        build_options.addOption(bool, "sqlite", features.sqlite);

        // OpenTelemetry declares a preferred optimize mode, so its build takes
        // `-Drelease` instead of `-Doptimize`. Non-Debug maps to ReleaseSafe.
        const opentelemetry = b.dependency("opentelemetry", .{
            .target = target,
            .release = optimize != .debug,
        });

        // protobuf is also instantiated inside opentelemetry with default args;
        // passing different args here would create a second instance of the same
        // package, which 0.17 rejects. Keep this one native.
        const protobuf = b.dependency("protobuf", .{});
        const zf = b.dependency("zf", .{ .target = target, .optimize = optimize });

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

        const httpz = b.dependency("httpz", .{ .target = target, .optimize = optimize });
        const zul = b.dependency("zul", .{ .target = target, .optimize = optimize });
        const rediz = b.dependency("okredis", .{ .target = target, .optimize = optimize });
        const zdt = b.dependency("zdt", .{ .target = target, .optimize = optimize });
        const cronz = b.dependency("cronz", .{ .target = target, .optimize = optimize });
        const mqttz = b.dependency("mqttz", .{ .target = target, .optimize = optimize });
        const jwt = b.dependency("zig_jwt", .{ .target = target, .optimize = optimize });
        const nats = b.dependency("nats", .{ .target = target, .optimize = optimize });
        const graphql = b.dependency("graphql", .{ .target = target, .optimize = optimize });

        var sqlite_mod: ?*std.Build.Module = null;
        if (features.sqlite) {
            const sqlite = b.dependency("sqlite", .{ .target = target, .optimize = optimize });
            sqlite_mod = sqlite.module("sqlite");
        }

        // System OpenSSL-backed TLS for the MongoDB/Cassandra datasources.
        // translate-c runs on the host; the generated module gets the target.
        const openssl_dep = b.dependency("translate_c", .{});
        const openssl_mod = blk: {
            var t = Translator.init(openssl_dep, .{
                .c_source_file = b.path("src/tls/openssl.h"),
                .target = target,
                .optimize = optimize,
                .link_system_libs = &.{.{
                    .name = "ssl",
                    .options = .{ .use_pkg_config = .yes },
                }},
            });
            if (builtin.os.tag == .macos) {
                t.addIncludePath(.{ .cwd_relative = "/usr/local/opt/openssl@3/include" });
            } else {
                // Debian/Ubuntu split opensslconf.h into a multiarch directory
                // that translate-c does not search by default.
                t.addIncludePath(.{ .cwd_relative = "/usr/include" });
                if (multiarch_name(target)) |m| {
                    const p = std.fmt.allocPrint(b.allocator, "/usr/include/{s}", .{m}) catch "/usr/include";
                    t.addIncludePath(.{ .cwd_relative = p });
                }
            }
            break :blk t.mod;
        };

        // 0.17 dropped @cImport; generate the librdkafka bindings the same way.
        const paths = rdkafkaPaths(b, features);
        var cimport_mod: ?*std.Build.Module = null;
        if (features.kafka) {
            cimport_mod = blk: {
                var t = Translator.init(openssl_dep, .{
                    .name = "rdkafka",
                    .c_source_file = b.path("src/cimport/rdkafka.h"),
                    .target = target,
                    .optimize = optimize,
                });
                if (paths.include) |p| t.addIncludePath(.{ .cwd_relative = p });
                break :blk t.mod;
            };
        }

        return .{
            .build_options = build_options.createModule(),
            .pg = pgz.module("pg"),
            .httpz = httpz.module("httpz"),
            .zul = zul.module("zul"),
            .rediz = rediz.module("okredis"),
            .zdt = zdt.module("zdt"),
            .cronz = cronz.module("cronz"),
            .mqttz = mqttz.module("mqttz"),
            .jwt = jwt.module("zig-jwt"),
            .sqlite = sqlite_mod,
            .nats = nats.module("nats"),
            .graphql = graphql.module("graphql"),
            .opentelemetry = opentelemetry.module("sdk"),
            .zf = zf.module("zf"),
            .protobuf = protobuf.module("protobuf"),
            .protobuf_dep = protobuf,
            .openssl = openssl_mod,
            .cimport = cimport_mod,
            .rdkafka_include = paths.include,
            .rdkafka_lib = paths.lib,
        };
    }
};

/// Apply the full, normalized import and native-library wiring to a module.
pub fn wire(
    module: *std.Build.Module,
    deps: Deps,
    features: Features,
    target: std.Build.ResolvedTarget,
) void {
    module.addImport("pg", deps.pg);
    module.addImport("httpz", deps.httpz);
    module.addImport("zul", deps.zul);
    module.addImport("rediz", deps.rediz);
    module.addImport("zdt", deps.zdt);
    module.addImport("cronz", deps.cronz);
    module.addImport("mqttz", deps.mqttz);
    module.addImport("jwt", deps.jwt);
    if (deps.sqlite) |sqlite| {
        module.addImport("sqlite", sqlite);
    }
    module.addImport("nats", deps.nats);
    module.addImport("protobuf", deps.protobuf);
    module.addImport("graphql", deps.graphql);
    module.addImport("opentelemetry-sdk", deps.opentelemetry);
    module.addImport("zf", deps.zf);
    module.addImport("build_options", deps.build_options);
    module.addImport("openssl", deps.openssl);

    if (features.kafka) {
        if (deps.rdkafka_include) |p| module.addIncludePath(.{ .cwd_relative = p });
        if (deps.rdkafka_lib) |p| module.addLibraryPath(.{ .cwd_relative = p });
        module.linkSystemLibrary("rdkafka", .{ .weak = true });
        module.addImport("cimport", deps.cimport.?);
    }

    // /usr/local/lib is where Homebrew installs native libs on macOS, and where
    // locally built libs often live on Linux. The multiarch directory carries
    // libssl/libcrypto on Debian/Ubuntu.
    module.addLibraryPath(.{ .cwd_relative = "/usr/local/lib" });
    module.addRPath(.{ .cwd_relative = "/usr/local/lib" });
    if (builtin.os.tag != .macos) {
        if (multiarch_dir(target)) |p| {
            module.addLibraryPath(.{ .cwd_relative = p });
        }
    }

    if (features.duckdb) {
        module.linkSystemLibrary("duckdb", .{ .weak = true });
    }

    module.linkSystemLibrary("ssl", .{});
    module.linkSystemLibrary("crypto", .{});
    if (builtin.os.tag == .macos) {
        module.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/Cellar/openssl@4/4.1.0/lib" });
    }
}

fn multiarch_name(target: std.Build.ResolvedTarget) ?[]const u8 {
    return switch (target.result.cpu.arch) {
        .x86_64 => "x86_64-linux-gnu",
        .aarch64 => "aarch64-linux-gnu",
        .arm => "arm-linux-gnueabihf",
        else => null,
    };
}

fn multiarch_dir(target: std.Build.ResolvedTarget) ?[]const u8 {
    return switch (target.result.cpu.arch) {
        .x86_64 => "/usr/lib/x86_64-linux-gnu",
        .aarch64 => "/usr/lib/aarch64-linux-gnu",
        .arm => "/usr/lib/arm-linux-gnueabihf",
        else => null,
    };
}

fn rdkafkaPaths(b: *std.Build, features: Features) struct { include: ?[]const u8, lib: ?[]const u8 } {
    if (!features.kafka or builtin.os.tag != .macos) {
        return .{ .include = null, .lib = null };
    }

    // Homebrew installs rdkafka into a versioned Cellar directory. Resolve it
    // at configure time instead of hardcoding a version.
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, "/usr/local/Cellar/librdkafka", .{ .iterate = true }) catch {
        return .{ .include = null, .lib = null };
    };
    defer dir.close(b.graph.io);

    var it = std.Io.Dir.iterate(dir);
    while (true) {
        const entry = (it.next(b.graph.io) catch return .{ .include = null, .lib = null }) orelse break;
        if (entry.kind == .directory) {
            const prefix = std.fmt.allocPrint(b.allocator, "/usr/local/Cellar/librdkafka/{s}", .{entry.name}) catch {
                return .{ .include = null, .lib = null };
            };
            return .{
                .include = std.fmt.allocPrint(b.allocator, "{s}/include", .{prefix}) catch null,
                .lib = std.fmt.allocPrint(b.allocator, "{s}/lib", .{prefix}) catch null,
            };
        }
    }
    return .{ .include = null, .lib = null };
}

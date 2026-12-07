const std = @import("std");
const Translator = @import("translate_c").Translator;

/// Build the `maiden` executable. `-Dversion` and `-Dcompile-time` set the strings reported by `version`.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version = b.option([]const u8, "version", "maiden version string") orelse "development";
    const compile_time = b.option([]const u8, "compile-time", "compile timestamp") orelse "";
    const openssl_prefix_opt = b.option([]const u8, "openssl-prefix", "OpenSSL install prefix (include+lib)");

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    options.addOption([]const u8, "compile_time", compile_time);

    const zigtui = b.dependency("zigtui", .{
        .target = target,
        .optimize = optimize,
    });
    const websocket = b.dependency("websocket", .{
        .target = target,
        .optimize = optimize,
    });
    const clap = b.dependency("clap", .{
        .target = target,
        .optimize = optimize,
    });
    const yaml = b.dependency("yaml", .{
        .target = target,
        .optimize = optimize,
    });
    const httpz = b.dependency("httpz", .{
        .target = target,
        .optimize = optimize,
    });
    const tls = b.dependency("tls", .{
        .target = target,
        .optimize = optimize,
    });
    const translate_c = b.dependency("translate_c", .{});

    // Share one websocket module with httpz. httpz otherwise pulls a second
    // websocket package whose identical `build` options collide (zig#31613).
    const websocket_mod = websocket.module("websocket");
    const httpz_mod = httpz.module("httpz");
    httpz_mod.addImport("websocket", websocket_mod);

    const openssl = resolveOpenSsl(b, target, openssl_prefix_opt);

    const openssl_tc: Translator = .init(translate_c, .{
        .name = "openssl",
        .c_source_file = b.path("src/tls/openssl_shim.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (openssl.include) |inc| {
        openssl_tc.addIncludePath(inc);
    }

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "build_options", .module = options.createModule() },
            .{ .name = "zigtui", .module = zigtui.module("zigtui") },
            .{ .name = "websocket", .module = websocket_mod },
            .{ .name = "clap", .module = clap.module("clap") },
            .{ .name = "yaml", .module = yaml.module("yaml") },
            .{ .name = "httpz", .module = httpz_mod },
            .{ .name = "tls", .module = tls.module("tls") },
            .{ .name = "openssl", .module = openssl_tc.mod },
        },
    });
    root_mod.addCSourceFile(.{
        .file = b.path("src/common/volume_stats.c"),
        .flags = &.{},
    });
    if (openssl.lib) |lib| {
        // Prefer the explicit prefix over host pkg-config (e.g. Homebrew openssl@4).
        root_mod.addLibraryPath(lib);
        root_mod.linkSystemLibrary("crypto", .{ .use_pkg_config = .no });
    } else {
        root_mod.linkSystemLibrary("crypto", .{});
    }

    const exe = b.addExecutable(.{
        .name = "maiden",
        .root_module = root_mod,
        // Match norns packaging: dynamically link glibc (and system libc on other hosts).
        .linkage = .dynamic,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run maiden");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = root_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
}

const OpenSslPaths = struct {
    include: ?std.Build.LazyPath,
    lib: ?std.Build.LazyPath,
};

fn resolveOpenSsl(b: *std.Build, target: std.Build.ResolvedTarget, prefix_opt: ?[]const u8) OpenSslPaths {
    if (prefix_opt) |prefix| {
        return prefixPaths(b, prefix);
    }

    const result = target.result;
    if (result.os.tag == .macos) {
        const candidates = [_][]const u8{
            "/opt/homebrew/opt/openssl@3",
            "/usr/local/opt/openssl@3",
        };
        for (candidates) |prefix| {
            if (dirExists(b, prefix)) return prefixPaths(b, prefix);
        }
        @panic("OpenSSL not found; install openssl@3 or pass -Dopenssl-prefix=");
    }

    if (result.os.tag == .linux and !target.query.isNative()) {
        const vendor = vendorPrefixFor(result.cpu.arch) orelse {
            @panic("cross OpenSSL: pass -Dopenssl-prefix= (unsupported arch for vendor tree)");
        };
        if (dirExists(b, vendor)) {
            return prefixPaths(b, vendor);
        }
        std.debug.panic(
            "cross OpenSSL prefix missing at {s}; run backend/scripts/fetch-arm-openssl.sh or pass -Dopenssl-prefix=",
            .{vendor},
        );
    }

    // Native Linux: system include/lib search paths.
    return .{ .include = null, .lib = null };
}

fn vendorPrefixFor(arch: std.Target.Cpu.Arch) ?[]const u8 {
    return switch (arch) {
        .arm => "vendor/openssl/armhf-bullseye",
        .aarch64 => "vendor/openssl/aarch64-trixie",
        else => null,
    };
}

fn prefixPaths(b: *std.Build, prefix: []const u8) OpenSslPaths {
    if (std.fs.path.isAbsolute(prefix)) {
        return .{
            .include = b.graph.cwdRelativePath(b.fmt("{s}/include", .{prefix})),
            .lib = b.graph.cwdRelativePath(b.fmt("{s}/lib", .{prefix})),
        };
    }
    return .{
        .include = b.path(b.fmt("{s}/include", .{prefix})),
        .lib = b.path(b.fmt("{s}/lib", .{prefix})),
    };
}

fn dirExists(b: *std.Build, path: []const u8) bool {
    const io = b.graph.io;
    if (std.fs.path.isAbsolute(path)) {
        var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
        dir.close(io);
        return true;
    }
    var dir = b.root.openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

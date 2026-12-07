const std = @import("std");
const posix = std.posix;
const tls_lib = @import("tls");
const fsx = @import("../common/fsx.zig");

const log = std.log.scoped(.tls);

const ca_key_name = "ca.key";
const ca_crt_name = "ca.crt";
const leaf_key_name = "leaf.key";
const leaf_crt_name = "leaf.crt";
const leaf_fp_name = "leaf.sha256";
const hostname_name = "hostname";

/// Embedded openssl(1) helper. Override at runtime with `MAIDEN_ENSURE_TLS`.
const embedded_script = @embedFile("ensure-tls.sh");

/// Collected TLS material for the device.
pub const Material = struct {
    allocator: std.mem.Allocator,
    dir: []u8,
    hostname: []u8,
    ca_crt_path: []u8,
    ca_key_path: []u8,
    leaf_crt_path: []u8,
    leaf_key_path: []u8,
    /// Leaf certificate + key, ready for `tls.serverFromStream`.
    auth: tls_lib.config.CertKeyPair,

    pub fn deinit(self: *Material) void {
        self.auth.deinit(self.allocator);
        self.allocator.free(self.dir);
        self.allocator.free(self.hostname);
        self.allocator.free(self.ca_crt_path);
        self.allocator.free(self.ca_key_path);
        self.allocator.free(self.leaf_crt_path);
        self.allocator.free(self.leaf_key_path);
        self.* = undefined;
    }
};

/// Resolve the TLS material directory. Override with `MAIDEN_TLS_DIR`, else
/// `$XDG_DATA_HOME/maiden/tls`, else `$HOME/.local/share/maiden/tls`.
pub fn defaultDir(allocator: std.mem.Allocator) ![]u8 {
    if (fsx.getenv("MAIDEN_TLS_DIR")) |dir| {
        return try allocator.dupe(u8, dir);
    }
    if (fsx.getenv("XDG_DATA_HOME")) |xdg| {
        return try std.fs.path.join(allocator, &.{ xdg, "maiden", "tls" });
    }
    const home = fsx.getenv("HOME") orelse return error.NoHomeDirectory;
    return try std.fs.path.join(allocator, &.{ home, ".local", "share", "maiden", "tls" });
}

pub fn currentHostname(buf: *[posix.HOST_NAME_MAX]u8) ![]u8 {
    return try posix.gethostname(buf);
}

/// Ensure `dir` holds a device CA and a leaf whose SAN matches this hostname.
/// Shells out to `ensure-tls.sh` (openssl CLI). Creates both on first run;
/// rewrites only the leaf when the stored hostname differs.
/// Caller frees `Material` (including the loaded `auth` pair).
pub fn ensure(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !Material {
    try fsx.makePath(dir);

    const before_leaf = readOptional(allocator, try std.fs.path.join(allocator, &.{ dir, leaf_crt_name }));
    defer if (before_leaf) |p| {
        allocator.free(p.path);
        allocator.free(p.body);
    };

    runEnsureScript(allocator, io, dir) catch |err| {
        // Script failed: keep prior leaf if we still have one on disk.
        const leaf_crt = try std.fs.path.join(allocator, &.{ dir, leaf_crt_name });
        defer allocator.free(leaf_crt);
        const leaf_key = try std.fs.path.join(allocator, &.{ dir, leaf_key_name });
        defer allocator.free(leaf_key);
        if (!(fsx.accessExists(leaf_crt) and fsx.accessExists(leaf_key))) {
            return err;
        }
        log.err("tls: ensure-tls failed ({s}); keeping previous leaf", .{@errorName(err)});
    };

    var host_buf: [posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = try currentHostname(&host_buf);

    const ca_key_path = try std.fs.path.join(allocator, &.{ dir, ca_key_name });
    errdefer allocator.free(ca_key_path);
    const ca_crt_path = try std.fs.path.join(allocator, &.{ dir, ca_crt_name });
    errdefer allocator.free(ca_crt_path);
    const leaf_key_path = try std.fs.path.join(allocator, &.{ dir, leaf_key_name });
    errdefer allocator.free(leaf_key_path);
    const leaf_crt_path = try std.fs.path.join(allocator, &.{ dir, leaf_crt_name });
    errdefer allocator.free(leaf_crt_path);

    if (!(fsx.accessExists(ca_crt_path) and fsx.accessExists(ca_key_path) and
        fsx.accessExists(leaf_crt_path) and fsx.accessExists(leaf_key_path)))
    {
        return error.CertMintFailed;
    }

    if (before_leaf) |prev| {
        if (fsx.readFileAlloc(allocator, leaf_crt_path, 64 * 1024)) |now| {
            defer allocator.free(now);
            if (!std.mem.eql(u8, prev.body, now)) {
                log.info("tls: leaf updated for {s}", .{hostname});
            }
        } else |_| {}
    } else {
        log.info("tls: created material in {s} for {s}", .{ dir, hostname });
    }

    var auth = try tls_lib.config.CertKeyPair.fromFilePathAbsolute(allocator, io, leaf_crt_path, leaf_key_path);
    errdefer auth.deinit(allocator);

    return .{
        .allocator = allocator,
        .dir = try allocator.dupe(u8, dir),
        .hostname = try allocator.dupe(u8, hostname),
        .ca_crt_path = ca_crt_path,
        .ca_key_path = ca_key_path,
        .leaf_crt_path = leaf_crt_path,
        .leaf_key_path = leaf_key_path,
        .auth = auth,
    };
}

const OptionalFile = struct { path: []u8, body: []u8 };

fn readOptional(allocator: std.mem.Allocator, path: []u8) ?OptionalFile {
    defer allocator.free(path);
    const body = fsx.readFileAlloc(allocator, path, 64 * 1024) catch return null;
    const path_dupe = allocator.dupe(u8, path) catch {
        allocator.free(body);
        return null;
    };
    return .{ .path = path_dupe, .body = body };
}

fn runEnsureScript(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    if (fsx.getenv("MAIDEN_ENSURE_TLS")) |override| {
        return runScriptPath(allocator, io, override, dir);
    }

    const script_path = try std.fs.path.join(allocator, &.{ dir, ".ensure-tls.sh" });
    defer allocator.free(script_path);
    defer fsx.deleteFile(script_path) catch {};

    {
        const file = try createFileMode(script_path, .fromMode(0o700));
        defer fsx.closeFile(file);
        try fsx.writeAll(file, embedded_script);
        fsx.syncFile(file);
    }

    try runScriptPath(allocator, io, script_path, dir);
}

fn runScriptPath(allocator: std.mem.Allocator, io: std.Io, script_path: []const u8, dir: []const u8) !void {
    const result = try std.process.run(allocator, io, .{
        .exe = .detect,
        .argv = &.{ "sh", script_path, dir },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.stdout.len > 0) {
        log.debug("ensure-tls stdout: {s}", .{std.mem.trim(u8, result.stdout, " \t\r\n")});
    }
    if (!result.term.success()) {
        const err_text = if (result.stderr.len > 0) result.stderr else result.stdout;
        log.err("tls: ensure-tls.sh failed: {s}", .{std.mem.trim(u8, err_text, " \t\r\n")});
        return error.CertMintFailed;
    }
}

fn createFileMode(path: []const u8, permissions: std.Io.File.Permissions) !std.Io.File {
    const opts: std.Io.Dir.CreateFileOptions = .{ .permissions = permissions };
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.createFileAbsolute(fsx.io, path, opts);
    }
    return std.Io.Dir.cwd().createFile(fsx.io, path, opts);
}

fn writeHostnameFile(allocator: std.mem.Allocator, path: []const u8, hostname: []const u8) !void {
    const body = try std.fmt.allocPrint(allocator, "{s}\n", .{hostname});
    defer allocator.free(body);
    const file = try createFileMode(path, .fromMode(0o644));
    defer fsx.closeFile(file);
    try fsx.writeAll(file, body);
    fsx.syncFile(file);
}

test "ensure mints ca and leaf" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    fsx.setIo(io);
    fsx.setAllocator(allocator);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..n];

    var material = try ensure(allocator, io, dir);
    defer material.deinit();

    try std.testing.expect(fsx.accessExists(material.ca_crt_path));
    try std.testing.expect(fsx.accessExists(material.ca_key_path));
    try std.testing.expect(fsx.accessExists(material.leaf_crt_path));
    try std.testing.expect(fsx.accessExists(material.leaf_key_path));
    const fp_path = try std.fs.path.join(allocator, &.{ dir, leaf_fp_name });
    defer allocator.free(fp_path);
    try std.testing.expect(fsx.accessExists(fp_path));
    const fp = try fsx.readFileAlloc(allocator, fp_path, 256);
    defer allocator.free(fp);
    try std.testing.expect(std.mem.indexOfScalar(u8, fp, ':') != null);

    var material2 = try ensure(allocator, io, dir);
    defer material2.deinit();
}

test "minted leaf verifies with openssl" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    fsx.setIo(io);
    fsx.setAllocator(allocator);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..n];

    var material = try ensure(allocator, io, dir);
    defer material.deinit();

    const result = try std.process.run(allocator, io, .{
        .exe = .detect,
        .argv = &.{
            "openssl",
            "verify",
            "-CAfile",
            material.ca_crt_path,
            material.leaf_crt_path,
        },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expect(result.term.success());
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "OK") != null);
}

test "hostname change regenerates leaf SAN" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    fsx.setIo(io);
    fsx.setAllocator(allocator);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..n];

    var material = try ensure(allocator, io, dir);
    const hostname = try allocator.dupe(u8, material.hostname);
    defer allocator.free(hostname);
    const leaf_crt_path = try allocator.dupe(u8, material.leaf_crt_path);
    defer allocator.free(leaf_crt_path);
    material.deinit();

    const hostname_path = try std.fs.path.join(allocator, &.{ dir, hostname_name });
    defer allocator.free(hostname_path);
    try writeHostnameFile(allocator, hostname_path, "stale-host");

    const leaf_before = try fsx.readFileAlloc(allocator, leaf_crt_path, 64 * 1024);
    defer allocator.free(leaf_before);

    var material2 = try ensure(allocator, io, dir);
    defer material2.deinit();

    const leaf_after = try fsx.readFileAlloc(allocator, leaf_crt_path, 64 * 1024);
    defer allocator.free(leaf_after);
    try std.testing.expect(!std.mem.eql(u8, leaf_before, leaf_after));

    const expected_local = try std.fmt.allocPrint(allocator, "DNS:{s}.local", .{hostname});
    defer allocator.free(expected_local);
    const expected_host = try std.fmt.allocPrint(allocator, "DNS:{s}", .{hostname});
    defer allocator.free(expected_host);

    const text = try std.process.run(allocator, io, .{
        .exe = .detect,
        .argv = &.{ "openssl", "x509", "-in", leaf_crt_path, "-noout", "-text" },
    });
    defer allocator.free(text.stdout);
    defer allocator.free(text.stderr);
    try std.testing.expect(text.term.success());
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, expected_local) != null);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, expected_host) != null);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "DNS:stale-host") == null);
}

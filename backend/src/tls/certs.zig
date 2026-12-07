const std = @import("std");
const posix = std.posix;
const tls_lib = @import("tls");
const fsx = @import("../common/fsx.zig");
const mint = @import("mint.zig");

const log = std.log.scoped(.tls);

const ca_key_name = "ca.key";
const ca_crt_name = "ca.crt";
const leaf_key_name = "leaf.key";
const leaf_crt_name = "leaf.crt";
const leaf_fp_name = "leaf.sha256";
const hostname_name = "hostname";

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
/// Creates both on first run. Rewrites only the leaf when the stored hostname differs.
/// Caller frees `Material` (including the loaded `auth` pair).
pub fn ensure(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !Material {
    try fsx.makePath(dir);

    var host_buf: [posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = try currentHostname(&host_buf);

    const ca_key_path = try std.fs.path.join(allocator, &.{ dir, ca_key_name });
    defer allocator.free(ca_key_path);
    const ca_crt_path = try std.fs.path.join(allocator, &.{ dir, ca_crt_name });
    defer allocator.free(ca_crt_path);
    const leaf_key_path = try std.fs.path.join(allocator, &.{ dir, leaf_key_name });
    defer allocator.free(leaf_key_path);
    const leaf_crt_path = try std.fs.path.join(allocator, &.{ dir, leaf_crt_name });
    defer allocator.free(leaf_crt_path);
    const hostname_path = try std.fs.path.join(allocator, &.{ dir, hostname_name });
    defer allocator.free(hostname_path);

    const have_ca = fsx.accessExists(ca_key_path) and fsx.accessExists(ca_crt_path);
    const have_leaf = fsx.accessExists(leaf_key_path) and fsx.accessExists(leaf_crt_path);
    const stored_host = readHostnameFile(allocator, hostname_path) catch null;
    defer if (stored_host) |h| allocator.free(h);
    const host_changed = if (stored_host) |h| !std.mem.eql(u8, h, hostname) else true;

    if (!have_ca) {
        mintCa(allocator, ca_key_path, ca_crt_path) catch |err| {
            log.err("tls: mint CA: {s} ({s})", .{ @errorName(err), mint.lastError() });
            return err;
        };
        log.info("tls: created device CA in {s}", .{dir});
    }

    if (!have_leaf or host_changed) {
        if (mintLeaf(allocator, hostname, ca_key_path, leaf_key_path, leaf_crt_path)) |_| {
            writeHostnameFile(allocator, hostname_path, hostname) catch |err| {
                log.warn("tls: write hostname file: {s}", .{@errorName(err)});
            };
            if (have_leaf and host_changed) {
                log.info("tls: hostname changed to {s}; regenerated leaf", .{hostname});
            } else {
                log.info("tls: created leaf for {s}", .{hostname});
            }
        } else |err| {
            if (have_leaf) {
                log.err("tls: regenerate leaf failed ({s}); keeping previous leaf", .{@errorName(err)});
            } else {
                log.err("tls: mint leaf: {s} ({s})", .{ @errorName(err), mint.lastError() });
                return err;
            }
        }
    }

    const leaf_fp_path = try std.fs.path.join(allocator, &.{ dir, leaf_fp_name });
    defer allocator.free(leaf_fp_path);
    writeLeafFingerprint(allocator, leaf_crt_path, leaf_fp_path) catch |err| {
        log.warn("tls: write leaf fingerprint: {s} ({s})", .{ @errorName(err), mint.lastError() });
    };

    var auth = try tls_lib.config.CertKeyPair.fromFilePathAbsolute(allocator, io, leaf_crt_path, leaf_key_path);
    errdefer auth.deinit(allocator);

    return .{
        .allocator = allocator,
        .dir = try allocator.dupe(u8, dir),
        .hostname = try allocator.dupe(u8, hostname),
        .ca_crt_path = try allocator.dupe(u8, ca_crt_path),
        .ca_key_path = try allocator.dupe(u8, ca_key_path),
        .leaf_crt_path = try allocator.dupe(u8, leaf_crt_path),
        .leaf_key_path = try allocator.dupe(u8, leaf_key_path),
        .auth = auth,
    };
}

fn mintCa(allocator: std.mem.Allocator, key_path: []const u8, crt_path: []const u8) !void {
    const pair = try mint.generateCa(allocator);
    defer pair.deinit(allocator);
    try writePemFile(key_path, pair.key_pem, .fromMode(0o600));
    try writePemFile(crt_path, pair.cert_pem, .fromMode(0o644));
}

fn mintLeaf(
    allocator: std.mem.Allocator,
    hostname: []const u8,
    ca_key_path: []const u8,
    leaf_key_path: []const u8,
    leaf_crt_path: []const u8,
) !void {
    const ca_pem = try fsx.readFileAlloc(allocator, ca_key_path, 64 * 1024);
    defer allocator.free(ca_pem);

    const sans = try mint.buildSans(allocator, hostname);
    defer allocator.free(sans);

    const pair = try mint.generateLeaf(allocator, ca_pem, hostname, sans);
    defer pair.deinit(allocator);
    try writePemAtomic(allocator, leaf_key_path, pair.key_pem, .fromMode(0o600));
    try writePemAtomic(allocator, leaf_crt_path, pair.cert_pem, .fromMode(0o644));
}

fn readHostnameFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const raw = try fsx.readFileAlloc(allocator, path, 512);
    defer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return try allocator.dupe(u8, trimmed);
}

fn writeHostnameFile(allocator: std.mem.Allocator, path: []const u8, hostname: []const u8) !void {
    const body = try std.fmt.allocPrint(allocator, "{s}\n", .{hostname});
    defer allocator.free(body);
    const file = try createFileMode(path, .fromMode(0o644));
    defer fsx.closeFile(file);
    try fsx.writeAll(file, body);
    fsx.syncFile(file);
}

fn writeLeafFingerprint(allocator: std.mem.Allocator, leaf_crt_path: []const u8, fp_path: []const u8) !void {
    const pem = try fsx.readFileAlloc(allocator, leaf_crt_path, 64 * 1024);
    defer allocator.free(pem);
    const fp = try mint.sha256Fingerprint(allocator, pem);
    defer allocator.free(fp);
    const body = try std.fmt.allocPrint(allocator, "{s}\n", .{fp});
    defer allocator.free(body);
    try writePemAtomic(allocator, fp_path, body, .fromMode(0o644));
}

fn createFileMode(path: []const u8, permissions: std.Io.File.Permissions) !std.Io.File {
    const opts: std.Io.Dir.CreateFileOptions = .{ .permissions = permissions };
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.createFileAbsolute(fsx.io, path, opts);
    }
    return std.Io.Dir.cwd().createFile(fsx.io, path, opts);
}

fn writePemFile(path: []const u8, pem: []const u8, permissions: std.Io.File.Permissions) !void {
    const file = try createFileMode(path, permissions);
    defer fsx.closeFile(file);
    try fsx.writeAll(file, pem);
    fsx.syncFile(file);
}

fn writePemAtomic(allocator: std.mem.Allocator, final_path: []const u8, pem: []const u8, permissions: std.Io.File.Permissions) !void {
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{final_path});
    defer allocator.free(tmp);
    try writePemFile(tmp, pem, permissions);
    fsx.rename(tmp, final_path) catch |err| {
        fsx.deleteFile(tmp) catch {};
        return err;
    };
    fsx.syncParent(final_path);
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

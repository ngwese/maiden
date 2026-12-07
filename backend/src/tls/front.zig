const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const tls_lib = @import("tls");
const fsx = @import("../common/fsx.zig");

const log = std.log.scoped(.tls);

/// Default private backend for decrypted HTTPS (mode 0600). Override with `MAIDEN_HTTPS_SOCK`.
pub const default_sock_path = "/run/norns/maiden-https.sock";

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: Io,
    /// Listening TCP socket for port 443 (systemd `--tls-fd`).
    listen_fd: std.posix.fd_t,
    /// Absolute path of the private unix socket httpz listens on.
    sock_path: []const u8,
    auth: *tls_lib.config.CertKeyPair,
};

const SplicePair = struct {
    io: Io,
    conn: *tls_lib.Connection,
    backend: *Io.net.Stream,
};

/// Resolve the unix socket path for the private HTTPS backend.
/// `MAIDEN_HTTPS_SOCK` wins; else `/run/norns/maiden-https.sock` on Linux;
/// otherwise `$TMPDIR/maiden-https.sock` for local macOS runs.
pub fn resolveSockPath(allocator: std.mem.Allocator) ![]u8 {
    if (fsx.getenv("MAIDEN_HTTPS_SOCK")) |path| {
        return try allocator.dupe(u8, path);
    }
    if (builtin.os.tag == .linux) {
        return try allocator.dupe(u8, default_sock_path);
    }
    const tmp = fsx.getenv("TMPDIR") orelse "/tmp";
    return try std.fs.path.join(allocator, &.{ tmp, "maiden-https.sock" });
}

/// Bind a stream unix socket at `path`, chmod 0600, return the listening fd.
/// Caller owns the fd (pass to httpz as `listen_fd`; do not close until shutdown).
pub fn bindPrivateListener(io: Io, path: []const u8) !std.posix.fd_t {
    if (std.fs.path.dirname(path)) |parent| {
        try fsx.makePath(parent);
    }
    Io.Dir.deleteFileAbsolute(io, path) catch {};

    const addr = try Io.net.UnixAddress.init(path);
    // Keep the listening fd; do not call Server.deinit (that would close it).
    const server = try addr.listen(io, .{});
    const fd = server.socket.handle;

    chmodPath(path, 0o600) catch |err| {
        log.warn("tls: chmod {s}: {s}", .{ path, @errorName(err) });
    };
    return fd;
}

fn chmodPath(path: []const u8, mode: std.posix.mode_t) !void {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    if (std.c.chmod(&buf, mode) != 0) return error.AccessDenied;
}

/// Accept TLS clients on `ctx.listen_fd`, handshake, splice cleartext to `ctx.sock_path`.
/// Runs until canceled or the listen socket fails permanently.
///
/// Connections are `Io.Group.async` tasks on the process Io pool (no OS thread per
/// client), so accept/handshake/splice do not churn threads or jitter the scheduler
/// for audio. Cancel of this loop cancels in-flight connection tasks.
pub fn acceptLoop(ctx: *Context) void {
    const io = ctx.io;
    var group: Io.Group = .init;
    defer group.cancel(io);

    var listener: Io.net.Server = .{
        .socket = .{
            .handle = ctx.listen_fd,
            .address = .{ .ip4 = .unspecified(443) },
        },
        .options = acceptOptions(),
    };

    while (true) {
        const client = listener.accept(io) catch |err| switch (err) {
            error.Canceled => return,
            error.SocketNotListening => return,
            else => {
                log.warn("tls: accept: {s}", .{@errorName(err)});
                continue;
            },
        };
        const job = ctx.allocator.create(ConnJob) catch {
            client.close(io);
            log.warn("tls: out of memory for connection", .{});
            continue;
        };
        job.* = .{
            .allocator = ctx.allocator,
            .io = io,
            .client = client,
            .sock_path = ctx.sock_path,
            .auth = ctx.auth,
        };
        group.async(io, serveConn, .{job});
    }
}

fn acceptOptions() Io.net.Server.AcceptOptions {
    if (Io.net.Server.AcceptOptions == void) return {};
    return .{ .mode = .stream, .protocol = null };
}

const ConnJob = struct {
    allocator: std.mem.Allocator,
    io: Io,
    client: Io.net.Stream,
    sock_path: []const u8,
    auth: *tls_lib.config.CertKeyPair,
};

fn serveConn(job: *ConnJob) Io.Cancelable!void {
    const io = job.io;
    const allocator = job.allocator;
    defer {
        job.client.close(io);
        allocator.destroy(job);
    }

    var in_buf: [tls_lib.input_buffer_len]u8 = undefined;
    var out_buf: [tls_lib.output_buffer_len]u8 = undefined;
    var tcp_r = job.client.reader(io, &in_buf);
    var tcp_w = job.client.writer(io, &out_buf);

    var rng_src: std.Random.IoSource = .{ .io = io };
    var conn = tls_lib.server(&tcp_r.interface, &tcp_w.interface, .{
        .rng = rng_src.interface(),
        .auth = job.auth,
        .now = Io.Clock.real.now(io),
    }) catch |err| {
        log.warn("tls: handshake: {s}", .{@errorName(err)});
        return;
    };
    defer conn.close() catch {};

    const unix_addr = Io.net.UnixAddress.init(job.sock_path) catch |err| {
        log.warn("tls: backend path: {s}", .{@errorName(err)});
        return;
    };
    var backend = unix_addr.connect(io) catch |err| {
        log.warn("tls: backend connect: {s}", .{@errorName(err)});
        return;
    };
    defer backend.close(io);

    try splice(io, &conn, &backend);
}

/// Bidirectional cleartext copy between TLS and the private unix socket.
/// Both directions are Io async tasks so a blocked write does not stall the peer.
fn splice(io: Io, conn: *tls_lib.Connection, backend: *Io.net.Stream) Io.Cancelable!void {
    var group: Io.Group = .init;
    defer group.cancel(io);

    var pair: SplicePair = .{ .io = io, .conn = conn, .backend = backend };
    group.async(io, copyTlsToBackend, .{&pair});
    group.async(io, copyBackendToTls, .{&pair});
    try group.await(io);
}

fn copyTlsToBackend(pair: *SplicePair) Io.Cancelable!void {
    const io = pair.io;
    var plain_buf: [16 * 1024]u8 = undefined;
    var backend_w_buf: [16 * 1024]u8 = undefined;
    var backend_w = pair.backend.writer(io, &backend_w_buf);
    while (true) {
        try io.checkCancel();
        const n = pair.conn.read(&plain_buf) catch return;
        if (n == 0) {
            pair.backend.shutdown(io, .send) catch {};
            return;
        }
        backend_w.interface.writeAll(plain_buf[0..n]) catch return;
        backend_w.interface.flush() catch return;
    }
}

fn copyBackendToTls(pair: *SplicePair) Io.Cancelable!void {
    const io = pair.io;
    var plain_buf: [16 * 1024]u8 = undefined;
    var backend_r_buf: [16 * 1024]u8 = undefined;
    var backend_r = pair.backend.reader(io, &backend_r_buf);
    while (true) {
        try io.checkCancel();
        const n = backend_r.interface.readSliceShort(&plain_buf) catch {
            pair.conn.close() catch {};
            return;
        };
        if (n == 0) {
            pair.conn.close() catch {};
            return;
        }
        pair.conn.writeAll(plain_buf[0..n]) catch return;
    }
}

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

const ForwardPair = struct {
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

/// Create the private cleartext backend that TLS-terminated clients are forwarded onto.
///
/// Binds a stream unix socket at `path`, sets mode 0600 (device-local only), and
/// returns the listening fd. The TLS front (`acceptLoop`) connects here after
/// handshake; httpz serves HTTP on this fd via `listen_fd`. Caller owns the fd
/// and must not close it until shutdown. The temporary `Server` from
/// `UnixAddress.listen` is discarded without `deinit` so the fd stays open.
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

/// Restrict who can connect to the private HTTPS unix socket.
/// Mode 0600 keeps the cleartext backend reachable only by the same uid
/// (maiden / norns services), matching the systemd RuntimeDirectory layout.
fn chmodPath(path: []const u8, mode: std.posix.mode_t) !void {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    if (std.c.chmod(&buf, mode) != 0) return error.AccessDenied;
}

/// True when `fd` still refers to a socket.
///
/// Used before `acceptLoop` starts (and after mint/subprocess work) because the
/// inherited `--tls-fd` can be closed or replaced by fd-table churn; calling
/// accept on a non-socket must be a clean stop, not a Zig Io debug panic.
fn fdIsSocket(fd: std.posix.fd_t) bool {
    var st: std.posix.Stat = undefined;
    if (std.posix.errno(std.posix.system.fstat(fd, &st)) != .SUCCESS) return false;
    return std.posix.S.ISSOCK(st.mode);
}

/// Clear `O_NONBLOCK` on an accepted client fd.
///
/// On Darwin, accepted sockets inherit status flags from the listener. If the
/// listener (or anything else) left `O_NONBLOCK` set, Zig's `Io.net` read path
/// treats `EAGAIN` as a programmer bug and panics. tls.zig expects blocking
/// reads during handshake/forward, so every accepted fd is forced blocking here.
fn clearNonblock(fd: std.posix.fd_t) void {
    const get_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
    if (std.posix.errno(get_rc) != .SUCCESS) return;
    const flags: usize = @intCast(get_rc);
    const o_nonblock: usize = if (@hasDecl(std.c, "O_NONBLOCK"))
        @intCast(std.c.O_NONBLOCK)
    else
        0x4;
    _ = std.posix.system.fcntl(fd, std.posix.F.SETFL, flags & ~o_nonblock);
}

/// Accept TLS clients on `ctx.listen_fd`, handshake, forward cleartext to `ctx.sock_path`.
/// Runs until canceled or the listen socket fails permanently.
///
/// Fd handling:
/// * Uses raw `accept`/`accept4` on the inherited systemd/test fd rather than
///   `Io.net.Server.accept`, because Zig's threaded Io treats `NOTSOCK` as a
///   programmer bug (debug panic) — wrong for a handed-off listen fd that may
///   disappear at shutdown.
/// * Keeps the listen socket blocking; `clearNonblock` is applied to each
///   accepted client (see that helper) so Darwin flag inheritance cannot trip
///   Io.net.
/// * Sets `FD_CLOEXEC` on accepted clients where `accept4` is unavailable
///   (macOS) so ensure-tls / other children never inherit live client sockets.
/// * `ctx.listen_fd < 0` is the shutdown signal: server.zig closes the fd to
///   unblock accept, then joins this thread.
///
/// Connections are `Io.Group.async` tasks on the process Io pool (no OS thread
/// per client), so accept/handshake/forward do not churn threads or jitter the
/// audio scheduler. Cancel of this loop cancels in-flight connection tasks.
pub fn acceptLoop(ctx: *Context) void {
    const io = ctx.io;
    var group: Io.Group = .init;
    defer group.cancel(io);

    if (ctx.listen_fd < 0) {
        log.err("tls: acceptLoop: invalid listen fd", .{});
        return;
    }
    if (!fdIsSocket(ctx.listen_fd)) {
        log.err("tls: acceptLoop: fd {d} is not a socket; stopping TLS listener", .{ctx.listen_fd});
        return;
    }

    while (true) {
        io.checkCancel() catch return;
        if (ctx.listen_fd < 0) return;

        var storage: std.posix.sockaddr.storage = undefined;
        var addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        // Zig 0.17 has no std.posix.accept wrapper; call the libc/syscall layer
        // directly so NOTSOCK is a recoverable log+return, not a debug panic.
        // macOS has no accept4; Linux does. Match Zig std's have_accept4 gate.
        const use_accept4 = builtin.os.tag == .linux;
        const fd: std.posix.fd_t = blk: {
            while (true) {
                if (ctx.listen_fd < 0) return;
                const rc = if (use_accept4)
                    std.posix.system.accept4(ctx.listen_fd, @ptrCast(&storage), &addr_len, std.posix.SOCK.CLOEXEC)
                else
                    std.posix.system.accept(ctx.listen_fd, @ptrCast(&storage), &addr_len);
                switch (std.posix.errno(rc)) {
                    .SUCCESS => break :blk @intCast(rc),
                    .INTR => continue,
                    .AGAIN => {
                        io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch return;
                        continue;
                    },
                    .CONNABORTED => continue,
                    .NOTSOCK, .INVAL, .BADF => |e| {
                        log.err("tls: accept failed ({s}) on fd {d}; stopping TLS listener", .{ @tagName(e), ctx.listen_fd });
                        return;
                    },
                    else => |e| {
                        log.warn("tls: accept: {s}", .{@tagName(e)});
                        io.sleep(Io.Duration.fromMilliseconds(50), .awake) catch return;
                        continue;
                    },
                }
            }
        };
        // accept4 already set CLOEXEC; plain accept on Darwin needs it explicitly.
        if (!use_accept4) fsx.setCloexec(fd);
        clearNonblock(fd);

        const client: Io.net.Stream = .{
            .socket = .{
                .handle = fd,
                .address = .{ .ip4 = .unspecified(0) },
            },
        };
        const conn = ctx.allocator.create(AcceptedConn) catch {
            client.close(io);
            log.warn("tls: out of memory for connection", .{});
            continue;
        };
        conn.* = .{
            .allocator = ctx.allocator,
            .io = io,
            .client = client,
            .sock_path = ctx.sock_path,
            .auth = ctx.auth,
        };
        group.async(io, serveConn, .{conn});
    }
}

const AcceptedConn = struct {
    allocator: std.mem.Allocator,
    io: Io,
    client: Io.net.Stream,
    sock_path: []const u8,
    auth: *tls_lib.config.CertKeyPair,
};

fn serveConn(conn: *AcceptedConn) Io.Cancelable!void {
    const io = conn.io;
    const allocator = conn.allocator;
    defer {
        conn.client.close(io);
        allocator.destroy(conn);
    }

    var in_buf: [tls_lib.input_buffer_len]u8 = undefined;
    var out_buf: [tls_lib.output_buffer_len]u8 = undefined;
    var tcp_r = conn.client.reader(io, &in_buf);
    var tcp_w = conn.client.writer(io, &out_buf);

    var rng_src: std.Random.IoSource = .{ .io = io };
    var tls_conn = tls_lib.server(&tcp_r.interface, &tcp_w.interface, .{
        .rng = rng_src.interface(),
        .auth = conn.auth,
        .now = Io.Clock.real.now(io),
    }) catch |err| {
        log.warn("tls: handshake: {s}", .{@errorName(err)});
        return;
    };
    defer tls_conn.close() catch {};

    const unix_addr = Io.net.UnixAddress.init(conn.sock_path) catch |err| {
        log.warn("tls: backend path: {s}", .{@errorName(err)});
        return;
    };
    var backend = unix_addr.connect(io) catch |err| {
        log.warn("tls: backend connect: {s}", .{@errorName(err)});
        return;
    };
    defer backend.close(io);

    try forward(io, &tls_conn, &backend);
}

/// Bidirectional cleartext copy between TLS and the private unix socket.
/// Both directions are Io async tasks so a blocked write does not stall the peer.
fn forward(io: Io, conn: *tls_lib.Connection, backend: *Io.net.Stream) Io.Cancelable!void {
    var group: Io.Group = .init;
    defer group.cancel(io);

    var pair: ForwardPair = .{ .io = io, .conn = conn, .backend = backend };
    group.async(io, copyConnectionToBackend, .{&pair});
    group.async(io, copyBackendToConnection, .{&pair});
    try group.await(io);
}

fn copyConnectionToBackend(pair: *ForwardPair) Io.Cancelable!void {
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

fn copyBackendToConnection(pair: *ForwardPair) Io.Cancelable!void {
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

const std = @import("std");
const httpz = @import("httpz");
const Io = std.Io;
const log = std.log.scoped(.server);
const config = @import("../common/config.zig");
const catalog = @import("../catalog.zig");
const fsx = @import("../common/fsx.zig");
const tls = @import("../tls.zig");
const respond = @import("respond.zig");
const redirect = @import("redirect.zig");
const static = @import("static.zig");
const handlers = @import("handlers.zig");

pub const Options = struct {
    allocator: std.mem.Allocator,
    io: Io,
    cfg: *config.Config,
    port: u16 = 5000,
    fd: i32 = 0,
    /// Listening socket for HTTPS (systemd fd 4 / port 443). Zero means no TLS listener.
    tls_fd: i32 = 0,
    version: []const u8,
};

/// Shared application state passed to every httpz handler.
pub const App = struct {
    allocator: std.mem.Allocator,
    io: Io,
    cfg: *config.Config,
    version: []const u8,
    cache: catalog.Cache,
    /// Absolute path to `ca.crt` when TLS material is loaded (CA URL handler).
    ca_crt_path: ?[]const u8 = null,

    pub fn deinit(self: *App) void {
        self.cache.deinit();
    }

    /// Refresh the in-memory catalog cache from disk.
    pub fn refreshCache(self: *App) void {
        self.cache.lock(self.io);
        defer self.cache.unlock(self.io);
        _ = self.cache.refresh(self.cfg) catch |err| blk: {
            log.warn("catalog refresh: {s}", .{@errorName(err)});
            break :blk false;
        };
    }

    pub fn notFound(_: *App, _: *httpz.Request, res: *httpz.Response) !void {
        try respond.err(res, .not_found, "not found");
    }

    pub fn uncaughtError(_: *App, req: *httpz.Request, res: *httpz.Response, err: anyerror) void {
        log.err("serve '{s}': {s}", .{ req.url.raw, @errorName(err) });
        // Headers/body already on the wire (e.g. streamFileBody). A second
        // response would hit httpz's assert(written == false) and abort.
        if (res.written) {
            log.err("serve '{s}': response already written, closing connection", .{req.url.raw});
            res.conn.handover = .close;
            return;
        }
        respond.err(res, .internal_server_error, @errorName(err)) catch {
            res.setStatus(.internal_server_error);
            res.header("Cache-Control", "no-store");
            res.content_type = .JSON;
            res.body = "{\"error\":\"internal server error\"}";
        };
    }
};

/// Serve HTTP until the process exits. Listens on `opts.port`, or on `opts.fd` when it is non-zero.
/// With `--tls-fd`, also terminates TLS onto a private unix socket that a second httpz serves.
///
/// TLS termination is handled outside httpz since it does not support TLS at the time this was written.
/// See `tls/front.zig` for the details.
pub fn run(opts: Options) !void {
    const io = opts.io;
    var app = App{
        .allocator = opts.allocator,
        .io = io,
        .cfg = opts.cfg,
        .version = opts.version,
        .cache = .{ .allocator = opts.allocator },
    };
    defer app.deinit();

    // Move listen sockets onto high CLOEXEC fds first, then scrub inherited junk.
    // Scrubbing before adopt can invalidate the listen sockets on Darwin when
    // closing related descriptors in a polluted IDE-inherited fd table.
    const want_tls = opts.tls_fd > 0;
    var http_fd: i32 = opts.fd;
    if (http_fd > 0) http_fd = adoptListenFd(http_fd);
    var tls_fd: i32 = opts.tls_fd;
    if (tls_fd > 0) tls_fd = adoptListenFd(tls_fd);
    // Only scrub after listen sockets have been moved off the low numbers.
    // Closing a polluted IDE fd table while the listen sockets still sit on
    // 3/4 has been observed to invalidate those descriptors on Darwin.
    if ((http_fd <= 0 or http_fd >= 100) and (tls_fd <= 0 or tls_fd >= 100)) {
        scrubInheritedFds(http_fd, tls_fd);
    }
    if (http_fd > 0 and !fdIsSocket(http_fd)) {
        log.err("http listen fd {d} is not a socket after adopt", .{http_fd});
        return error.HttpListenFdInvalid;
    }
    if (tls_fd > 0 and !fdIsSocket(tls_fd)) {
        log.err("tls listen fd {d} is not a socket after adopt; disabling TLS", .{tls_fd});
        tls_fd = 0;
    }

    const http_location = if (http_fd > 0)
        try std.fmt.allocPrint(opts.allocator, "fd {d}", .{http_fd})
    else
        try std.fmt.allocPrint(opts.allocator, "port {d}", .{opts.port});
    defer opts.allocator.free(http_location);

    log.info("maiden: {s}", .{opts.version});
    log.info("  http: {s}", .{http_location});
    log.info("   app: {s}", .{opts.cfg.web_path});
    log.info("  data: {s}", .{opts.cfg.dust_path});
    log.info("   doc: {s}", .{opts.cfg.doc_path});

    app.cache.lock(io);
    _ = app.cache.refresh(app.cfg) catch |err| blk: {
        log.warn("initial catalog load: {s}", .{@errorName(err)});
        break :blk false;
    };
    app.cache.unlock(io);

    var bg = try io.concurrent(backgroundCatalogUpdate, .{&app});
    defer bg.cancel(io);

    // --- Public cleartext HTTP first ---
    // Bring /api up before cold TLS mint so readiness probes (and the device)
    // are not blocked on openssl. When --tls-fd is set, attach redirect now;
    // https:// targets may fail until mint + front finish below.
    var http_server = try buildHttpServer(
        &app,
        cleartextConfig(opts.port, http_fd),
        if (want_tls) .https_redirect else .none,
    );
    defer http_server.deinit();
    const http_thread = try http_server.listenInNewThread();
    defer http_server.stop();

    var tls_material: ?tls.certs.Material = null;
    defer if (tls_material) |*m| m.deinit();

    var https_sock_path: ?[]u8 = null;
    defer if (https_sock_path) |p| {
        Io.Dir.deleteFileAbsolute(io, p) catch {};
        opts.allocator.free(p);
    };
    var https_listen_fd: ?std.posix.fd_t = null;
    defer if (https_listen_fd) |fd| {
        _ = std.c.close(fd);
    };

    var front_ctx: ?tls.front.Context = null;

    if (tls_fd > 0) {
        enableTls(opts, &app, &tls_fd, &tls_material, &https_sock_path, &https_listen_fd, &front_ctx);
    } else {
        log.info("   tls: off", .{});
    }

    // --- Private HTTPS backend (unix) + public TLS front ---
    // Use OS threads (not io.concurrent): httpz.listen joins forever and
    // acceptLoop blocks in accept — either pins a Threaded-Io worker.
    var https_server_storage: ?HttpzServer = null;
    defer if (https_server_storage) |*s| s.deinit();

    var https_thread: ?std.Thread = null;
    defer if (https_thread) |t| {
        if (https_server_storage) |*s| s.stop();
        t.join();
    };

    var front_thread: ?std.Thread = null;
    // Closing the TLS listen fd unblocks acceptLoop so the thread can exit.
    defer if (front_thread) |t| {
        if (front_ctx) |*ctx| {
            _ = std.c.close(ctx.listen_fd);
            ctx.listen_fd = -1;
        }
        t.join();
    };

    const tls_active = front_ctx != null and https_listen_fd != null;
    if (tls_active) {
        // listen_fd is already a bound unix socket. Do not pass `.unix` here:
        // httpz Config.Address.toPosix deletes that path before listen.
        https_server_storage = try buildHttpServer(&app, .{
            .address = .localhost(0),
            .listen_fd = https_listen_fd.?,
            .workers = .{ .count = 1, .max_conn = 64, .min_conn = 8 },
            .thread_pool = .{ .count = 4 },
            .request = .{ .lazy_read_size = 64 * 1024, .max_multiform_count = 0 },
            .timeout = .{ .keepalive = 75 },
        }, .none);
        https_thread = try https_server_storage.?.listenInNewThread();
        front_thread = try std.Thread.spawn(.{}, tls.front.acceptLoop, .{&front_ctx.?});
    }

    // Block until cleartext listen ends (process exit / stop).
    http_thread.join();
}

/// Close stray inherited fds in a bounded range, keeping stdio and the listen
/// sockets we are about to adopt. Caps at 4096 so a huge RLIMIT_NOFILE cannot
/// stall startup.
fn scrubInheritedFds(keep_a: i32, keep_b: i32) void {
    var fd: i32 = 3;
    while (fd < 4096) : (fd += 1) {
        if (fd == keep_a or fd == keep_b) continue;
        _ = std.c.close(fd);
    }
}

/// Dup `fd` to a high CLOEXEC descriptor and close the original so later opens
/// cannot reuse the systemd/test listen number. Falls back to CLOEXEC in place.
fn adoptListenFd(fd: i32) i32 {
    if (!fdIsSocket(fd)) return fd;
    // Prefer >= 100 so low numbers stay free for pipes during ensure-tls.
    const duped = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 100));
    if (duped < 0) {
        const plain = std.c.dup(fd);
        if (plain < 0) {
            fsx.setCloexec(@intCast(fd));
            return fd;
        }
        fsx.setCloexec(@intCast(plain));
        _ = std.c.close(fd);
        return plain;
    }
    _ = std.c.close(fd);
    return duped;
}

const HttpzServer = httpz.Server(*App);

fn cleartextConfig(port: u16, http_fd: i32) httpz.Config {
    var http_config: httpz.Config = .{
        .address = .all(port),
        .workers = .{
            .count = 1,
            .max_conn = 64,
            .min_conn = 8,
        },
        .thread_pool = .{
            .count = 4,
        },
        .request = .{
            .lazy_read_size = 64 * 1024,
            .max_multiform_count = 0,
        },
        .timeout = .{
            .keepalive = 75,
        },
    };
    if (http_fd > 0) {
        http_config.listen_fd = http_fd;
    }
    return http_config;
}

const MiddlewareMode = enum {
    none,
    /// Attach HttpsRedirect for non-loopback cleartext clients.
    https_redirect,
};

/// Build an httpz server with the shared `registerRoutes` table.
/// Used for both the public cleartext listener and the private TLS-backend unix listener.
fn buildHttpServer(app: *App, http_config: httpz.Config, middleware_mode: MiddlewareMode) !HttpzServer {
    var server = try HttpzServer.init(app.io, app.allocator, http_config, app);
    errdefer server.deinit();

    const date_mw = try server.middleware(respond.DateHeader, .{ .io = app.io });
    var mws: []const httpz.Middleware(*App) = &.{date_mw};
    if (middleware_mode == .https_redirect) {
        const identity = try redirect.captureDeviceIdentity(server.arena);
        const redirect_mw = try server.middleware(redirect.HttpsRedirect, .{
            .hostname = identity.hostname,
            .local_ips = identity.local_ips,
        });
        const owned = try server.arena.alloc(httpz.Middleware(*App), 2);
        owned[0] = date_mw;
        owned[1] = redirect_mw;
        mws = owned;
        log.info("  http: redirect non-loopback to https (host {s}.local)", .{identity.hostname});
    }

    const router = try server.router(.{ .middlewares = mws });
    registerRoutes(router);
    return server;
}

/// Mint certs, bind the private unix listener, and fill `front_ctx`. On any
/// failure, closes the 443 fd and leaves cleartext-only service running.
fn enableTls(
    opts: Options,
    app: *App,
    tls_fd: *i32,
    tls_material: *?tls.certs.Material,
    https_sock_path: *?[]u8,
    https_listen_fd: *?std.posix.fd_t,
    front_ctx: *?tls.front.Context,
) void {
    const io = opts.io;
    var material = prepareTls(opts.allocator, io) catch |err| {
        log.err("tls: disabled ({s})", .{@errorName(err)});
        disableTlsFd(tls_fd);
        return;
    };
    // ensure-tls / openssl must not have clobbered the adopted listen fd.
    if (!fdIsSocket(tls_fd.*)) {
        log.err("tls: disabled (listen fd {d} lost during mint)", .{tls_fd.*});
        tls_fd.* = 0;
        material.deinit();
        return;
    }
    tls_material.* = material;
    app.ca_crt_path = material.ca_crt_path;

    const sock_path = tls.front.resolveSockPath(opts.allocator) catch |err| {
        log.err("tls: sock path ({s}); closing 443", .{@errorName(err)});
        disableTlsFd(tls_fd);
        app.ca_crt_path = null;
        tls_material.*.?.deinit();
        tls_material.* = null;
        return;
    };
    https_sock_path.* = sock_path;

    const listen_fd = tls.front.bindPrivateListener(io, sock_path) catch |err| {
        log.err("tls: private listen {s}: {s}; closing 443", .{ sock_path, @errorName(err) });
        disableTlsFd(tls_fd);
        app.ca_crt_path = null;
        tls_material.*.?.deinit();
        tls_material.* = null;
        return;
    };
    https_listen_fd.* = listen_fd;
    fsx.setCloexec(listen_fd);

    front_ctx.* = .{
        .allocator = opts.allocator,
        .io = io,
        .listen_fd = @intCast(tls_fd.*),
        .sock_path = sock_path,
        .auth = &tls_material.*.?.auth,
    };
    log.info("   tls: fd {d} -> {s}", .{ tls_fd.*, sock_path });
}

fn disableTlsFd(tls_fd: *i32) void {
    if (tls_fd.* > 0) {
        _ = std.c.close(@intCast(tls_fd.*));
        tls_fd.* = 0;
    }
}

fn fdIsSocket(fd: i32) bool {
    var typ: c_int = 0;
    var len: std.c.socklen_t = @sizeOf(c_int);
    return std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.TYPE, &typ, &len) == 0;
}

fn prepareTls(allocator: std.mem.Allocator, io: Io) !tls.certs.Material {
    const dir = try tls.certs.defaultDir(allocator);
    defer allocator.free(dir);
    return try tls.certs.ensure(allocator, io, dir);
}

fn backgroundCatalogUpdate(app: *App) void {
    const io = app.io;
    io.sleep(Io.Duration.fromSeconds(15), .awake) catch {};
    var attempts: usize = 5;
    while (attempts > 0) {
        log.debug("attempting to update catalogs", .{});
        catalog.updateConfiguredCatalogs(app.allocator, io, app.cfg) catch |err| {
            log.debug("catalog update error: {s}", .{@errorName(err)});
        };
        app.cache.lock(io);
        const changed = app.cache.refresh(app.cfg) catch false;
        app.cache.unlock(io);
        if (changed) {
            log.debug("catalogs updated", .{});
            break;
        }
        attempts -= 1;
        log.debug("catalog update, no change, sleeping, {d} more attempts", .{attempts});
        io.sleep(Io.Duration.fromSeconds(60), .awake) catch {};
    }
}

fn methodNotAllowed(_: *App, _: *httpz.Request, res: *httpz.Response) !void {
    try respond.err(res, .method_not_allowed, "method not allowed");
}

fn apiVersion(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    try respond.value(res, .ok, .{ .api = "maiden", .version = app.version });
}

fn deviceStats(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    const stats = fsx.volumeStats(app.cfg.dust_path) catch {
        try respond.err(res, .internal_server_error, "failed reading device stats");
        return;
    };
    try respond.value(res, .ok, .{
        .bytes_available = stats.bytes_available,
        .bytes_total = stats.bytes_total,
    });
}

/// GET /.well-known/norns-ca.crt — device CA PEM for browsers that do not trust it yet.
/// Served on cleartext (redirect-exempt) and on the TLS backend.
fn nornsCa(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const path = app.ca_crt_path orelse {
        try respond.notFound(req, res, "not found");
        return;
    };
    const pem = fsx.readFileAlloc(req.arena, path, 64 * 1024) catch {
        try respond.err(res, .internal_server_error, "failed reading ca");
        return;
    };
    res.setStatus(.ok);
    res.header("Content-Type", "application/x-x509-ca-cert");
    res.header("Cache-Control", "no-store");
    res.body = pem;
}

/// Shared route table for both httpz instances (public cleartext and private TLS backend).
fn registerRoutes(router: anytype) void {
    // --- Public + private (shared) ---

    // Device CA (cleartext stays redirect-exempt; also available over TLS)
    router.all(redirect.ca_path, methodNotAllowed, .{});
    router.get(redirect.ca_path, nornsCa, .{});

    // Root redirect
    router.all("/", methodNotAllowed, .{});
    router.get("/", static.redirectRoot, .{});

    // Static app UI — exact /maiden redirects inside the handler
    router.all("/maiden", methodNotAllowed, .{});
    router.all("/maiden/*", methodNotAllowed, .{});
    router.get("/maiden", static.maiden, .{});
    router.get("/maiden/*", static.maiden, .{});

    // Docs
    router.all("/doc", methodNotAllowed, .{});
    router.all("/doc/*", methodNotAllowed, .{});
    router.get("/doc", static.doc, .{});
    router.get("/doc/*", static.doc, .{});

    // API version
    router.all("/api/v1", methodNotAllowed, .{});
    router.get("/api/v1", apiVersion, .{});

    // Device storage stats for the dust volume
    router.all("/api/v1/device", methodNotAllowed, .{});
    router.get("/api/v1/device", deviceStats, .{});

    // Dust — exact /move and /download before the /* wildcard
    router.all("/api/v1/dust/move", methodNotAllowed, .{});
    router.post("/api/v1/dust/move", handlers.dust.move, .{});
    router.all("/api/v1/dust/download", methodNotAllowed, .{});
    router.get("/api/v1/dust/download", handlers.dust.download, .{});

    router.all("/api/v1/dust", methodNotAllowed, .{});
    router.all("/api/v1/dust/*", methodNotAllowed, .{});
    router.get("/api/v1/dust", handlers.dust.get, .{});
    router.get("/api/v1/dust/*", handlers.dust.get, .{});
    router.head("/api/v1/dust", handlers.dust.get, .{});
    router.head("/api/v1/dust/*", handlers.dust.get, .{});
    router.put("/api/v1/dust", handlers.dust.put, .{});
    router.put("/api/v1/dust/*", handlers.dust.put, .{});
    router.patch("/api/v1/dust", handlers.dust.patch, .{});
    router.patch("/api/v1/dust/*", handlers.dust.patch, .{});
    router.delete("/api/v1/dust", handlers.dust.delete, .{});
    router.delete("/api/v1/dust/*", handlers.dust.delete, .{});

    // Units
    router.all("/api/v1/unit/:name", methodNotAllowed, .{});
    router.get("/api/v1/unit/:name", handlers.unit.get, .{});

    // Catalogs list
    router.all("/api/v1/catalogs", methodNotAllowed, .{});
    router.get("/api/v1/catalogs", handlers.catalog.catalogs, .{});

    // Catalog by name
    router.all("/api/v1/catalog/:name", methodNotAllowed, .{});
    router.get("/api/v1/catalog/:name", handlers.catalog.get, .{});
    router.post("/api/v1/catalog/:name", handlers.catalog.create, .{});
    router.delete("/api/v1/catalog/:name", handlers.catalog.remove, .{});

    // Catalog update / install
    router.all("/api/v1/catalog/:name/update", methodNotAllowed, .{});
    router.post("/api/v1/catalog/:name/update", handlers.catalog.update, .{});

    router.all("/api/v1/catalog/:name/install/:project", methodNotAllowed, .{});
    router.post("/api/v1/catalog/:name/install/:project", handlers.catalog.install, .{});

    // Projects
    router.all("/api/v1/projects", methodNotAllowed, .{});
    router.get("/api/v1/projects", handlers.project.list, .{});

    router.all("/api/v1/project/install", methodNotAllowed, .{});
    router.post("/api/v1/project/install", handlers.project.install, .{});

    router.all("/api/v1/project/:name", methodNotAllowed, .{});
    router.get("/api/v1/project/:name", handlers.project.get, .{});
    router.delete("/api/v1/project/:name", handlers.project.delete, .{});
}

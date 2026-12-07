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

    const http_location = if (opts.fd > 0)
        try std.fmt.allocPrint(opts.allocator, "fd {d}", .{opts.fd})
    else
        try std.fmt.allocPrint(opts.allocator, "port {d}", .{opts.port});
    defer opts.allocator.free(http_location);

    log.info("maiden: {s}", .{opts.version});
    log.info("  http: {s}", .{http_location});
    log.info("   app: {s}", .{opts.cfg.web_path});
    log.info("  data: {s}", .{opts.cfg.dust_path});
    log.info("   doc: {s}", .{opts.cfg.doc_path});

    var tls_fd: i32 = opts.tls_fd;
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
        fsx.setCloexec(@intCast(tls_fd));
        enableTls(opts, &app, &tls_fd, &tls_material, &https_sock_path, &https_listen_fd, &front_ctx);
    } else {
        log.info("   tls: off", .{});
    }

    app.cache.lock(io);
    _ = app.cache.refresh(app.cfg) catch |err| blk: {
        log.warn("initial catalog load: {s}", .{@errorName(err)});
        break :blk false;
    };
    app.cache.unlock(io);

    var bg = try io.concurrent(backgroundCatalogUpdate, .{&app});
    defer bg.cancel(io);

    // --- Private HTTPS backend (unix) ---
    // Only reached after tls/front.zig terminates TLS on --tls-fd and splices
    // cleartext here. Same registerRoutes as the public server today (CA serve /
    // auth gating land in later stages and will diverge). Never attaches the
    // cleartext HTTPS-redirect middleware — peers here already spoke TLS.
    // https_server must outlive the concurrent task that calls listen().
    var https_server_storage: ?HttpzServer = null;
    defer if (https_server_storage) |*s| s.deinit();

    var https_fut: ?Io.Future(void) = null;
    defer if (https_fut) |*f| f.cancel(io);
    var front_fut: ?Io.Future(void) = null;
    defer if (front_fut) |*f| f.cancel(io);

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
        https_fut = try io.concurrent(listenHttpz, .{&https_server_storage.?});
        // Public TLS listener (port 443 / --tls-fd): accept + handshake only;
        // HTTP routes are not handled here — bytes go to https_server above.
        front_fut = try io.concurrent(tls.front.acceptLoop, .{&front_ctx.?});
    }

    // --- Public cleartext HTTP server ---
    // Port 80 / --fd / --port. Loopback peers keep cleartext; when TLS is up,
    // non-loopback peers get a 301 to https (see redirect.zig). The CA path
    // stays exempt so it can be served before the client trusts HTTPS.
    var http_server = try buildHttpServer(
        &app,
        cleartextConfig(opts),
        if (tls_active) .https_redirect else .none,
    );
    defer http_server.deinit();
    try http_server.listen();
}

const HttpzServer = httpz.Server(*App);

fn cleartextConfig(opts: Options) httpz.Config {
    var http_config: httpz.Config = .{
        .address = .all(opts.port),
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
    if (opts.fd > 0) {
        http_config.listen_fd = opts.fd;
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

fn listenHttpz(server: *HttpzServer) void {
    server.listen() catch |err| {
        log.err("https backend listen: {s}", .{@errorName(err)});
    };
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
    const material = prepareTls(opts.allocator, io) catch |err| {
        log.err("tls: disabled ({s})", .{@errorName(err)});
        disableTlsFd(tls_fd);
        return;
    };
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

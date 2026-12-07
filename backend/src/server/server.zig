const std = @import("std");
const httpz = @import("httpz");
const Io = std.Io;
const log = std.log.scoped(.server);
const config = @import("../common/config.zig");
const catalog = @import("../catalog.zig");
const fsx = @import("../common/fsx.zig");
const tls = @import("../tls.zig");
const respond = @import("respond.zig");
const static = @import("static.zig");
const handlers = @import("handlers.zig");

pub const Options = struct {
    allocator: std.mem.Allocator,
    io: Io,
    cfg: *config.Config,
    port: u16 = 5000,
    fd: i32 = 0,
    /// Listening socket for HTTPS (systemd fd 4 / port 443). Zero means no TLS listener.
    /// Accepted and held open here; TLS termination is added in a later stage.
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

    // When systemd passes a 443 listen fd, mint (or refresh) the device CA/leaf
    // before any accept and load them into a tls.zig CertKeyPair. A failed mint
    // closes the fd so we never serve cleartext on 443. Accept/handshake is a
    // later stage.
    var tls_fd: i32 = opts.tls_fd;
    var tls_material: ?tls.certs.Material = null;
    defer if (tls_material) |*m| m.deinit();

    if (tls_fd > 0) {
        fsx.setCloexec(@intCast(tls_fd));
        tls_material = prepareTls(opts.allocator, io, tls_fd) catch |err| blk: {
            log.err("tls: disabled ({s})", .{@errorName(err)});
            _ = std.c.close(@intCast(tls_fd));
            tls_fd = 0;
            break :blk null;
        };
        if (tls_material) |m| {
            log.info("   tls: fd {d} (ca {s})", .{ tls_fd, m.ca_crt_path });
        } else {
            log.info("   tls: off", .{});
        }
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

    var server = try httpz.Server(*App).init(io, opts.allocator, http_config, &app);
    defer server.deinit();

    const date_mw = try server.middleware(respond.DateHeader, .{ .io = io });
    var router = try server.router(.{});
    router.middlewares = &.{date_mw};
    registerRoutes(router);

    try server.listen();
}

fn prepareTls(allocator: std.mem.Allocator, io: Io, tls_fd: i32) !tls.certs.Material {
    _ = tls_fd;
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

fn registerRoutes(router: anytype) void {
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

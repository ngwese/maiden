const std = @import("std");
const posix = std.posix;
const httpz = @import("httpz");

/// Path that must stay on cleartext (CA fetch before the client trusts HTTPS).
pub const ca_path = "/.well-known/norns-ca.crt";

/// httpz middleware: on the public cleartext listener, send non-loopback (i.e.
/// not 127.0.0.1 or ::1) peers to HTTPS. Loopback and `ca_path` are left alone.
/// Host is taken from the request only when it matches this device (hostname,
/// hostname.local, or a local interface address).
pub const HttpsRedirect = struct {
    hostname: []const u8,
    hostname_local: []const u8,
    local_ips: []const []const u8,

    pub const Config = struct {
        hostname: []const u8,
        local_ips: []const []const u8,
    };

    pub fn init(config: Config, mw: httpz.MiddlewareConfig) !HttpsRedirect {
        const hostname_local = try std.fmt.allocPrint(mw.arena, "{s}.local", .{config.hostname});
        return .{
            .hostname = config.hostname,
            .hostname_local = hostname_local,
            .local_ips = config.local_ips,
        };
    }

    pub fn execute(self: *const HttpsRedirect, req: *httpz.Request, res: *httpz.Response, executor: anytype) !void {
        if (std.mem.eql(u8, req.url.path, ca_path)) {
            return executor.next();
        }
        if (isLoopbackAddress(req.address)) {
            return executor.next();
        }

        const host = self.redirectHost(req.header("host"));
        const location = try std.fmt.allocPrint(req.arena, "https://{s}{s}", .{ host, req.url.raw });
        res.setStatus(.moved_permanently);
        res.header("Location", location);
        res.header("Cache-Control", "no-store");
    }

    /// Resolve the `<host>` portion of a redirect Location. Foreign Host values become
    /// `<hostname>.local` so `Host: evil.example` cannot steer the client elsewhere.
    pub fn redirectHost(self: *const HttpsRedirect, host_header: ?[]const u8) []const u8 {
        const raw = host_header orelse return self.hostname_local;
        const host = hostWithoutPort(std.mem.trim(u8, raw, " \t"));
        if (host.len == 0) return self.hostname_local;

        if (std.ascii.eqlIgnoreCase(host, self.hostname) or
            std.ascii.eqlIgnoreCase(host, self.hostname_local))
        {
            return host;
        }
        for (self.local_ips) |ip| {
            if (std.mem.eql(u8, host, ip)) return host;
        }
        return self.hostname_local;
    }
};

/// Capture `gethostname` and IPv4 interface address strings for Host allowlisting.
/// Caller owns the returned slices via `arena`.
pub fn captureDeviceIdentity(arena: std.mem.Allocator) !struct { hostname: []const u8, local_ips: []const []const u8 } {
    var host_buf: [posix.HOST_NAME_MAX]u8 = undefined;
    const hostname_raw = try posix.gethostname(&host_buf);
    const hostname = try arena.dupe(u8, hostname_raw);

    var ips: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (ips.items) |ip| arena.free(ip);
        ips.deinit(arena);
    }
    try collectLocalIpv4(arena, &ips);
    return .{
        .hostname = hostname,
        .local_ips = try ips.toOwnedSlice(arena),
    };
}

pub fn isLoopbackAddress(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| blk: {
            if (std.mem.eql(u8, &a.bytes, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 })) {
                break :blk true;
            }
            if (std.Io.net.Ip4Address.fromIp6(a)) |ip4| {
                break :blk ip4.bytes[0] == 127;
            }
            break :blk false;
        },
    };
}

/// Strip `:port` from a Host header. IPv6 literals stay as `[addr]` without the port.
pub fn hostWithoutPort(host: []const u8) []const u8 {
    if (host.len == 0) return host;
    if (host[0] == '[') {
        if (std.mem.lastIndexOfScalar(u8, host, ']')) |end| {
            return host[0 .. end + 1];
        }
        return host;
    }
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |idx| {
        return host[0..idx];
    }
    return host;
}

const c_ifaddrs = extern struct {
    ifa_next: ?*c_ifaddrs,
    ifa_name: ?[*:0]u8,
    ifa_flags: c_uint,
    ifa_addr: ?*posix.sockaddr,
    ifa_netmask: ?*posix.sockaddr,
    ifa_dstaddr: ?*posix.sockaddr,
    ifa_data: ?*anyopaque,
};

extern "c" fn getifaddrs(ifap: *?*c_ifaddrs) c_int;
extern "c" fn freeifaddrs(ifa: ?*c_ifaddrs) void;

fn collectLocalIpv4(arena: std.mem.Allocator, ips: *std.ArrayList([]const u8)) !void {
    var addrs: ?*c_ifaddrs = null;
    if (getifaddrs(&addrs) != 0) return;
    defer freeifaddrs(addrs);

    var it = addrs;
    while (it) |ifa| : (it = ifa.ifa_next) {
        const addr = ifa.ifa_addr orelse continue;
        if (addr.family != posix.AF.INET) continue;
        const sin: *const posix.sockaddr.in = @ptrCast(@alignCast(addr));
        const b: *const [4]u8 = @ptrCast(&sin.addr);
        var buf: [16]u8 = undefined;
        const s = try std.fmt.bufPrint(&buf, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] });
        try ips.append(arena, try arena.dupe(u8, s));
    }
}

test "hostWithoutPort strips v4 port and keeps ipv6 brackets" {
    try std.testing.expectEqualStrings("norns.local", hostWithoutPort("norns.local:80"));
    try std.testing.expectEqualStrings("192.168.1.2", hostWithoutPort("192.168.1.2:443"));
    try std.testing.expectEqualStrings("[::1]", hostWithoutPort("[::1]:8080"));
    try std.testing.expectEqualStrings("evil.example", hostWithoutPort("evil.example"));
}

test "isLoopbackAddress detects 127/8 and ::1" {
    const loop4: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 80 } };
    try std.testing.expect(isLoopbackAddress(loop4));
    const lan: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 168, 1, 10 }, .port = 80 } };
    try std.testing.expect(!isLoopbackAddress(lan));
    const loop6: std.Io.net.IpAddress = .{ .ip6 = .loopback(443) };
    try std.testing.expect(isLoopbackAddress(loop6));
    // httpz maps AF_UNIX peers to unspecified IPv4; that must not look like loopback
    // or the private HTTPS backend would inherit the cleartext loopback exemption.
    const unix_peer: std.Io.net.IpAddress = .{ .ip4 = .unspecified(0) };
    try std.testing.expect(!isLoopbackAddress(unix_peer));
}

test "redirectHost rejects foreign Host" {
    const mw: HttpsRedirect = .{
        .hostname = "somehost",
        .hostname_local = "somehost.local",
        .local_ips = &.{ "192.168.1.5", "10.0.0.2" },
    };
    try std.testing.expectEqualStrings("somehost.local", mw.redirectHost(null));
    try std.testing.expectEqualStrings("somehost.local", mw.redirectHost("evil.example"));
    try std.testing.expectEqualStrings("somehost", mw.redirectHost("somehost"));
    try std.testing.expectEqualStrings("Somehost.Local", mw.redirectHost("Somehost.Local:80"));
    try std.testing.expectEqualStrings("192.168.1.5", mw.redirectHost("192.168.1.5:80"));
}

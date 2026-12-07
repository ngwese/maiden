const std = @import("std");
const c = @import("openssl");

const ca_days: c_long = 3650;
const leaf_days: c_long = 825;
const rsa_bits: c_int = 2048;
const ca_cn = "norns-maiden-ca";

var g_err: [512]u8 = undefined;
var g_err_len: usize = 0;
var g_inited: bool = false;

pub fn lastError() []const u8 {
    return g_err[0..g_err_len];
}

pub const PemPair = struct {
    key_pem: [:0]u8,
    cert_pem: [:0]u8,

    pub fn deinit(self: PemPair, allocator: std.mem.Allocator) void {
        allocator.free(self.key_pem);
        allocator.free(self.cert_pem);
    }
};

fn setErr(msg: []const u8) void {
    const n = @min(msg.len, g_err.len);
    @memcpy(g_err[0..n], msg[0..n]);
    g_err_len = n;
}

fn setOpenSslErr(prefix: []const u8) void {
    const code = c.ERR_get_error();
    if (code == 0) {
        setErr(prefix);
        return;
    }
    var buf: [256]u8 = undefined;
    _ = c.ERR_error_string_n(code, &buf, buf.len);
    const detail = std.mem.sliceTo(&buf, 0);
    var out: [512]u8 = undefined;
    const formatted = std.fmt.bufPrint(&out, "{s}: {s}", .{ prefix, detail }) catch prefix;
    setErr(formatted);
}

fn ensureInit() !void {
    if (g_inited) return;
    if (c.OPENSSL_init_crypto(0, null) != 1) {
        setErr("OPENSSL_init_crypto failed");
        return error.CertMintFailed;
    }
    g_inited = true;
}

fn generateRsa() ?*c.EVP_PKEY {
    const ctx = c.EVP_PKEY_CTX_new_id(c.EVP_PKEY_RSA, null) orelse return null;
    defer c.EVP_PKEY_CTX_free(ctx);
    if (c.EVP_PKEY_keygen_init(ctx) <= 0) return null;
    if (c.EVP_PKEY_CTX_ctrl(
        ctx,
        c.EVP_PKEY_RSA,
        c.EVP_PKEY_OP_KEYGEN,
        c.EVP_PKEY_CTRL_RSA_KEYGEN_BITS,
        rsa_bits,
        null,
    ) <= 0) return null;
    var pkey: ?*c.EVP_PKEY = null;
    if (c.EVP_PKEY_keygen(ctx, &pkey) <= 0) return null;
    return pkey;
}

fn setRandomSerial(cert: *c.X509) bool {
    var bytes: [8]u8 = undefined;
    if (c.RAND_bytes(&bytes, @intCast(bytes.len)) != 1) return false;
    bytes[0] &= 0x7f;
    var serial: c_long = 0;
    for (bytes) |b| serial = (serial << 8) | b;
    if (serial == 0) serial = 1;
    return c.ASN1_INTEGER_set(c.X509_get_serialNumber(cert), serial) == 1;
}

fn addExt(issuer: ?*c.X509, subject: *c.X509, nid: c_int, value: [*:0]const u8) bool {
    var ctx: c.X509V3_CTX = undefined;
    c.X509V3_set_ctx(&ctx, issuer, subject, null, null, 0);
    const ext = c.X509V3_EXT_conf_nid(null, &ctx, nid, value) orelse return false;
    defer c.X509_EXTENSION_free(ext);
    return c.X509_add_ext(subject, ext, -1) == 1;
}

fn bioToPem(allocator: std.mem.Allocator, bio: *c.BIO) ![:0]u8 {
    var ptr: [*c]u8 = undefined;
    const len = c.BIO_ctrl(bio, c.BIO_CTRL_INFO, 0, @ptrCast(&ptr));
    if (len <= 0 or ptr == null) return error.CertMintFailed;
    const n: usize = @intCast(len);
    const out = try allocator.allocSentinel(u8, n, 0);
    @memcpy(out, ptr[0..n]);
    return out;
}

fn writePemPair(allocator: std.mem.Allocator, key: *c.EVP_PKEY, cert: *c.X509) !PemPair {
    const kb = c.BIO_new(c.BIO_s_mem()) orelse return error.CertMintFailed;
    defer _ = c.BIO_free_all(kb);
    const cb = c.BIO_new(c.BIO_s_mem()) orelse return error.CertMintFailed;
    defer _ = c.BIO_free_all(cb);

    if (c.PEM_write_bio_PrivateKey(kb, key, null, null, 0, null, null) != 1) {
        setOpenSslErr("PEM_write_bio_PrivateKey");
        return error.CertMintFailed;
    }
    if (c.PEM_write_bio_X509(cb, cert) != 1) {
        setOpenSslErr("PEM_write_bio_X509");
        return error.CertMintFailed;
    }
    const key_pem = try bioToPem(allocator, kb);
    errdefer allocator.free(key_pem);
    const cert_pem = try bioToPem(allocator, cb);
    return .{ .key_pem = key_pem, .cert_pem = cert_pem };
}

fn allocZ(allocator: std.mem.Allocator, bytes: []const u8) ![:0]u8 {
    const out = try allocator.allocSentinel(u8, bytes.len, 0);
    @memcpy(out, bytes);
    return out;
}

pub fn generateCa(allocator: std.mem.Allocator) !PemPair {
    try ensureInit();

    const pkey = generateRsa() orelse {
        setOpenSslErr("RSA keygen");
        return error.CertMintFailed;
    };
    defer c.EVP_PKEY_free(pkey);

    const cert = c.X509_new() orelse {
        setOpenSslErr("X509_new");
        return error.CertMintFailed;
    };
    defer c.X509_free(cert);

    if (c.X509_set_version(cert, 2) != 1) {
        setOpenSslErr("X509_set_version");
        return error.CertMintFailed;
    }
    if (!setRandomSerial(cert)) {
        setOpenSslErr("serial");
        return error.CertMintFailed;
    }
    if (c.X509_gmtime_adj(c.X509_getm_notBefore(cert), 0) == null) {
        setOpenSslErr("notBefore");
        return error.CertMintFailed;
    }
    if (c.X509_gmtime_adj(c.X509_getm_notAfter(cert), ca_days * 24 * 60 * 60) == null) {
        setOpenSslErr("notAfter");
        return error.CertMintFailed;
    }
    if (c.X509_set_pubkey(cert, pkey) != 1) {
        setOpenSslErr("set_pubkey");
        return error.CertMintFailed;
    }

    const name = c.X509_get_subject_name(cert) orelse {
        setErr("subject name");
        return error.CertMintFailed;
    };
    if (c.X509_NAME_add_entry_by_txt(name, "CN", c.MBSTRING_ASC, ca_cn, -1, -1, 0) != 1) {
        setOpenSslErr("CN");
        return error.CertMintFailed;
    }
    if (c.X509_set_issuer_name(cert, name) != 1) {
        setOpenSslErr("issuer");
        return error.CertMintFailed;
    }
    if (!addExt(cert, cert, c.NID_basic_constraints, "critical,CA:TRUE")) {
        setOpenSslErr("basicConstraints");
        return error.CertMintFailed;
    }
    if (!addExt(cert, cert, c.NID_key_usage, "critical,keyCertSign,cRLSign")) {
        setOpenSslErr("keyUsage");
        return error.CertMintFailed;
    }
    if (!addExt(cert, cert, c.NID_subject_key_identifier, "hash")) {
        setOpenSslErr("SKI");
        return error.CertMintFailed;
    }
    if (c.X509_sign(cert, pkey, c.EVP_sha256()) == 0) {
        setOpenSslErr("sign CA");
        return error.CertMintFailed;
    }

    return writePemPair(allocator, pkey, cert) catch |err| {
        setErr("PEM encode failed");
        return err;
    };
}

/// `sans` is a comma-separated OpenSSL SAN string, e.g. `DNS:host,DNS:host.local,IP:1.2.3.4`.
pub fn generateLeaf(
    allocator: std.mem.Allocator,
    ca_key_pem: []const u8,
    hostname: []const u8,
    sans: []const u8,
) !PemPair {
    try ensureInit();
    if (hostname.len == 0) {
        setErr("missing hostname");
        return error.CertMintFailed;
    }

    const ca_z = try allocZ(allocator, ca_key_pem);
    defer allocator.free(ca_z);
    const host_z = try allocZ(allocator, hostname);
    defer allocator.free(host_z);
    const san_z = try allocZ(allocator, sans);
    defer allocator.free(san_z);

    const kb = c.BIO_new_mem_buf(ca_z.ptr, @intCast(ca_z.len)) orelse {
        setErr("BIO_new_mem_buf");
        return error.CertMintFailed;
    };
    defer _ = c.BIO_free(kb);

    var ca_key: ?*c.EVP_PKEY = null;
    if (c.PEM_read_bio_PrivateKey(kb, &ca_key, null, null) == null or ca_key == null) {
        setOpenSslErr("read CA key");
        return error.CertMintFailed;
    }
    defer c.EVP_PKEY_free(ca_key.?);

    const leaf_key = generateRsa() orelse {
        setOpenSslErr("leaf RSA");
        return error.CertMintFailed;
    };
    defer c.EVP_PKEY_free(leaf_key);

    const leaf = c.X509_new() orelse {
        setOpenSslErr("leaf X509_new");
        return error.CertMintFailed;
    };
    defer c.X509_free(leaf);

    if (c.X509_set_version(leaf, 2) != 1) {
        setOpenSslErr("leaf version");
        return error.CertMintFailed;
    }
    if (!setRandomSerial(leaf)) {
        setOpenSslErr("leaf serial");
        return error.CertMintFailed;
    }
    if (c.X509_gmtime_adj(c.X509_getm_notBefore(leaf), 0) == null) {
        setOpenSslErr("leaf notBefore");
        return error.CertMintFailed;
    }
    if (c.X509_gmtime_adj(c.X509_getm_notAfter(leaf), leaf_days * 24 * 60 * 60) == null) {
        setOpenSslErr("leaf notAfter");
        return error.CertMintFailed;
    }
    if (c.X509_set_pubkey(leaf, leaf_key) != 1) {
        setOpenSslErr("leaf pubkey");
        return error.CertMintFailed;
    }

    const subj = c.X509_get_subject_name(leaf) orelse {
        setErr("leaf subject");
        return error.CertMintFailed;
    };
    if (c.X509_NAME_add_entry_by_txt(subj, "CN", c.MBSTRING_ASC, host_z.ptr, -1, -1, 0) != 1) {
        setOpenSslErr("leaf CN");
        return error.CertMintFailed;
    }

    const tmp_ca = c.X509_new() orelse {
        setOpenSslErr("tmp CA name");
        return error.CertMintFailed;
    };
    defer c.X509_free(tmp_ca);
    const issuer = c.X509_get_subject_name(tmp_ca) orelse {
        setErr("issuer name");
        return error.CertMintFailed;
    };
    if (c.X509_NAME_add_entry_by_txt(issuer, "CN", c.MBSTRING_ASC, ca_cn, -1, -1, 0) != 1) {
        setOpenSslErr("issuer CN");
        return error.CertMintFailed;
    }
    if (c.X509_set_issuer_name(leaf, issuer) != 1) {
        setOpenSslErr("set issuer");
        return error.CertMintFailed;
    }

    if (!addExt(null, leaf, c.NID_basic_constraints, "critical,CA:FALSE")) {
        setOpenSslErr("leaf basicConstraints");
        return error.CertMintFailed;
    }
    if (!addExt(null, leaf, c.NID_key_usage, "critical,digitalSignature,keyEncipherment")) {
        setOpenSslErr("leaf keyUsage");
        return error.CertMintFailed;
    }
    if (!addExt(null, leaf, c.NID_ext_key_usage, "serverAuth")) {
        setOpenSslErr("leaf EKU");
        return error.CertMintFailed;
    }
    if (!addExt(null, leaf, c.NID_subject_key_identifier, "hash")) {
        setOpenSslErr("leaf SKI");
        return error.CertMintFailed;
    }
    if (!addExt(null, leaf, c.NID_subject_alt_name, san_z.ptr)) {
        setOpenSslErr("leaf SAN");
        return error.CertMintFailed;
    }

    if (c.X509_sign(leaf, ca_key.?, c.EVP_sha256()) == 0) {
        setOpenSslErr("sign leaf");
        return error.CertMintFailed;
    }

    return writePemPair(allocator, leaf_key, leaf) catch |err| {
        setErr("PEM encode failed");
        return err;
    };
}

/// SHA-256 fingerprint of a PEM certificate as uppercase colon-separated hex
/// (`AB:CD:...`), matching typical browser / `openssl x509 -fingerprint` output.
pub fn sha256Fingerprint(allocator: std.mem.Allocator, cert_pem: []const u8) ![]u8 {
    try ensureInit();

    const bio = c.BIO_new_mem_buf(cert_pem.ptr, @intCast(cert_pem.len)) orelse {
        setErr("BIO_new_mem_buf fingerprint");
        return error.CertMintFailed;
    };
    defer _ = c.BIO_free_all(bio);

    const cert = c.PEM_read_bio_X509(bio, null, null, null) orelse {
        setOpenSslErr("PEM_read_bio_X509 fingerprint");
        return error.CertMintFailed;
    };
    defer c.X509_free(cert);

    var md: [32]u8 = undefined;
    var md_len: c_uint = 0;
    if (c.X509_digest(cert, c.EVP_sha256(), &md, &md_len) != 1 or md_len != 32) {
        setOpenSslErr("X509_digest");
        return error.CertMintFailed;
    }

    var out = try allocator.alloc(u8, 32 * 3 - 1);
    errdefer allocator.free(out);
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        const o = i * 3;
        _ = std.fmt.bufPrint(out[o .. o + 2], "{X:0>2}", .{md[i]}) catch unreachable;
        if (i + 1 < 32) out[o + 2] = ':';
    }
    return out;
}

/// Build OpenSSL SAN value: DNS:hostname[,DNS:hostname.local][,IP:...] for non-loopback IPv4.
pub fn buildSans(allocator: std.mem.Allocator, hostname: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);

    try list.print(allocator, "DNS:{s}", .{hostname});
    if (!std.mem.endsWith(u8, hostname, ".local")) {
        try list.print(allocator, ",DNS:{s}.local", .{hostname});
    }

    appendIfaceIps(allocator, &list) catch {};
    return try list.toOwnedSlice(allocator);
}

const c_ifaddrs = extern struct {
    ifa_next: ?*c_ifaddrs,
    ifa_name: ?[*:0]u8,
    ifa_flags: c_uint,
    ifa_addr: ?*std.posix.sockaddr,
    ifa_netmask: ?*std.posix.sockaddr,
    ifa_dstaddr: ?*std.posix.sockaddr,
    ifa_data: ?*anyopaque,
};

extern "c" fn getifaddrs(ifap: *?*c_ifaddrs) c_int;
extern "c" fn freeifaddrs(ifa: ?*c_ifaddrs) void;

fn appendIfaceIps(allocator: std.mem.Allocator, list: *std.ArrayList(u8)) !void {
    var addrs: ?*c_ifaddrs = null;
    if (getifaddrs(&addrs) != 0) return;
    defer freeifaddrs(addrs);

    var it = addrs;
    while (it) |ifa| : (it = ifa.ifa_next) {
        const addr = ifa.ifa_addr orelse continue;
        if (addr.family != std.posix.AF.INET) continue;
        const sin: *const std.posix.sockaddr.in = @ptrCast(@alignCast(addr));
        const ip_bytes: *const [4]u8 = @ptrCast(&sin.addr);
        if (ip_bytes[0] == 127) continue;
        var ip_buf: [16]u8 = undefined;
        const ip = try std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{
            ip_bytes[0], ip_bytes[1], ip_bytes[2], ip_bytes[3],
        });
        try list.print(allocator, ",IP:{s}", .{ip});
    }
}

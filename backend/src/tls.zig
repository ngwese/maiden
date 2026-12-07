//! Device TLS material for maiden: mint a local CA/leaf via Translate-C OpenSSL
//! bindings (`tls/mint.zig`, linked libcrypto), then load the PEMs through
//! [ianic/tls.zig](https://github.com/ianic/tls.zig) for the TLS 1.3 server path.
pub const lib = @import("tls");
pub const certs = @import("tls/certs.zig");

test {
    _ = certs;
}

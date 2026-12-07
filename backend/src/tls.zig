//! Device TLS for maiden: mint a local CA/leaf via Translate-C OpenSSL
//! (`tls/mint.zig`), terminate TLS 1.3 with [ianic/tls.zig](https://github.com/ianic/tls.zig)
//! on `--tls-fd`, and splice cleartext to a private unix socket (`tls/front.zig`).
pub const lib = @import("tls");
pub const certs = @import("tls/certs.zig");
pub const front = @import("tls/front.zig");

test {
    _ = certs;
    _ = front;
}

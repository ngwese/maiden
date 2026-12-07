# backend

zig implementation of the maiden backend http server and cli.

## requirements

zig 0.17.1

## building

native:

```bash
cd backend
zig build
# binary at zig-out/bin/maiden
```

or from the repo root:

```bash
make backend
```

cross-compile for norns (linux arm hard-float, glibc 2.31):

```bash
make backend-arm
# or:

cd backend
zig build -Dtarget=arm-linux-gnueabihf.2.31 -Doptimize=ReleaseSafe
```

## running

```bash
./zig-out/bin/maiden server --debug --app ../web/build --data ~/dust
```

on the norns image, systemd activates listening sockets for ports 80 and 443 and
passes them as file descriptors 3 and 4. the unit starts the server with
`--fd 3 --tls-fd 4`. a developer run with only `--port` serves cleartext and
leaves TLS off.

with `--tls-fd`, maiden mints an RSA 2048 device CA plus leaf under
`$MAIDEN_TLS_DIR` or `$HOME/.local/share/maiden/tls` by running the embedded
`tls/ensure-tls.sh` helper against the `openssl` CLI (`OPENSSL=` overrides the
binary; `MAIDEN_ENSURE_TLS=` can point at an external copy of the script), then
terminates TLS 1.3 with [ianic/tls.zig](https://github.com/ianic/tls.zig) and
splices cleartext to a mode-`0600` unix socket (`/run/norns/maiden-https.sock`,
or `$MAIDEN_HTTPS_SOCK` / `$TMPDIR` on macOS) served by a second httpz instance.
that private backend is not treated as loopback. a hostname change regenerates
only the leaf. a failed mint or listen closes the 443 fd instead of serving
cleartext on it.

when TLS is active, the cleartext listener redirects non-loopback peers with
`301` to `https://` (Host allowed only for this device's hostname,
`hostname.local`, or a local interface IP; otherwise `hostname.local`). loopback
stays on cleartext. `GET /.well-known/norns-ca.crt` returns the device CA PEM
(`application/x-x509-ca-cert`, no-store) on both cleartext and HTTPS without a
redirect. a `leaf.sha256` fingerprint file is written next to the certs for the
norns system menu.

the host needs an `openssl` binary on `PATH` at runtime (norns image and
Homebrew `openssl@3` both work). there is no link-time OpenSSL / Translate-C
dependency.

built-in TUI REPL (replaces the external `maiden-repl` binary). Websocket
endpoints are loaded from `{--api}/maiden/repl-endpoints.json` (`maiden_app_location`
is replaced with the API host):

```bash
./zig-out/bin/maiden repl
# optional: override discovered websocket URLs, and/or --api for the maiden server
./zig-out/bin/maiden repl ws://127.0.0.1:5555/ ws://127.0.0.1:5556/ --api http://127.0.0.1/
```

## testing

unit tests (includes hostname→leaf SAN regeneration and loopback/peer helpers):

```bash
zig build test
```

stage 2 peer / redirect smoke (needs a non-loopback IPv4 on the host):

```bash
zig build
python3 scripts/test_tls_peer.py
```

point the api test suite at a running server:

```bash
MAIDEN_BASE_URL=http://127.0.0.1:5000 yarn --cwd ../api-tests test
```

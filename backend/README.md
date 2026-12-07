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

built-in TUI REPL (replaces the external `maiden-repl` binary). Websocket
endpoints are loaded from `{--api}/maiden/repl-endpoints.json` (`maiden_app_location`
is replaced with the API host):

```bash
./zig-out/bin/maiden repl
# optional: override discovered websocket URLs, and/or --api for the maiden server
./zig-out/bin/maiden repl ws://127.0.0.1:5555/ ws://127.0.0.1:5556/ --api http://127.0.0.1/
```

## testing

point the api test suite at a running server:

```bash
MAIDEN_BASE_URL=http://127.0.0.1:5000 yarn --cwd ../api-tests test
```

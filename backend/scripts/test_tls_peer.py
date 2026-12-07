#!/usr/bin/env python3
"""peer / redirect checks for maiden.

Starts `maiden server` with inherited cleartext + TLS listen fds, then verifies:

  * non-loopback cleartext `/maiden/` → 301 to https
  * non-loopback `/.well-known/norns-ca.crt` → 200 PEM, no redirect
  * loopback `/maiden/` is not upgraded to https (200 or 302)
  * a client on the private unix socket is served (200) and not redirected
  * the unix socket is mode 0600

Usage:
  zig build
  python3 scripts/test_tls_peer.py [path/to/maiden]

Exit 0 on success.
"""

from __future__ import annotations

import fcntl
import http.client
import os
import signal
import socket
import stat
import sys
import tempfile
import time


def non_loopback_ipv4() -> str:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
    finally:
        s.close()
    if ip.startswith("127."):
        raise SystemExit("no non-loopback IPv4 available for redirect check")
    return ip


def raw_http(ip: str, port: int, path: str, host: str) -> tuple[int, dict[str, str], bytes]:
    conn = http.client.HTTPConnection(ip, port, timeout=2)
    try:
        conn.request("GET", path, headers={"Host": host, "Connection": "close"})
        resp = conn.getresponse()
        headers = {k.lower(): v for k, v in resp.getheaders()}
        body = resp.read()
        return resp.status, headers, body
    finally:
        conn.close()


def unix_http(sock_path: str, path: str, host: str) -> tuple[int, dict[str, str], bytes]:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(5)
    sock.connect(sock_path)
    try:
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}\r\n"
            f"Connection: close\r\n"
            f"\r\n"
        ).encode()
        sock.sendall(req)
        data = b""
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            data += chunk
    finally:
        sock.close()

    head, _, body = data.partition(b"\r\n\r\n")
    lines = head.decode("iso-8859-1", errors="replace").split("\r\n")
    status = int(lines[0].split(" ", 2)[1])
    headers: dict[str, str] = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    return status, headers, body


def child_alive(pid: int) -> bool:
    got = os.waitpid(pid, os.WNOHANG)
    if got == (0, 0):
        return True
    return False


def prefer_homebrew_openssl(env: dict[str, str]) -> None:
    if env.get("OPENSSL"):
        return
    for candidate in (
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/usr/local/opt/openssl@3/bin/openssl",
    ):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            env["OPENSSL"] = candidate
            return


def main() -> None:
    maiden = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./zig-out/bin/maiden")
    if not os.path.isfile(maiden):
        raise SystemExit(f"maiden binary not found: {maiden}")

    tmp = tempfile.mkdtemp(prefix="maiden-tls-peer-")
    tls_dir = os.path.join(tmp, "tls")
    os.makedirs(tls_dir)
    sock_path = os.path.join(tmp, "maiden-https.sock")
    web = os.path.join(tmp, "web")
    os.makedirs(web)
    open(os.path.join(web, "index.html"), "w", encoding="utf-8").write("ok\n")

    http_s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    http_s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    http_s.bind(("0.0.0.0", 0))
    http_s.listen(128)
    http_port = http_s.getsockname()[1]

    tls_s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    tls_s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    tls_s.bind(("127.0.0.1", 0))
    tls_s.listen(128)

    env = os.environ.copy()
    env["MAIDEN_TLS_DIR"] = tls_dir
    env["MAIDEN_HTTPS_SOCK"] = sock_path
    prefer_homebrew_openssl(env)

    log_path = os.path.join(tmp, "maiden.log")
    logf = open(log_path, "w", encoding="utf-8")

    cmd = [
        maiden,
        "server",
        "--fd",
        "3",
        "--tls-fd",
        "4",
        "--app",
        web,
        "--data",
        tmp,
        "--doc",
        tmp,
    ]

    def child() -> None:
        # Map listen sockets onto the fds maiden expects, then drop everything
        # else. A Cursor/IDE parent can leave hundreds of inherited fds; those
        # both confuse listen-fd adoption (EMFILE on dup) and keep duplicate
        # listen FDs alive in the parent after a partial close.
        #
        # Python sockets are FD_CLOEXEC. On Darwin, dup2 preserves that flag, so
        # execve would close 3/4 unless we clear CLOEXEC after remapping.
        http_fd = http_s.fileno()
        tls_fd = tls_s.fileno()
        log_fd = logf.fileno()
        os.dup2(http_fd, 3)
        os.dup2(tls_fd, 4)
        os.dup2(log_fd, 1)
        os.dup2(log_fd, 2)
        keep = {0, 1, 2, 3, 4}
        for fd in (1, 2, 3, 4):
            flags = fcntl.fcntl(fd, fcntl.F_GETFD)
            fcntl.fcntl(fd, fcntl.F_SETFD, flags & ~fcntl.FD_CLOEXEC)
        # Close only currently-open fds. Scanning SC_OPEN_MAX (often ~1M on
        # macOS) before exec delays maiden long enough that this test times out.
        try:
            inherited = [int(name) for name in os.listdir("/dev/fd")]
        except OSError:
            inherited = list(range(64))
        for fd in inherited:
            if fd in keep:
                continue
            try:
                os.close(fd)
            except OSError:
                pass
        for fd in (3, 4):
            mode = os.fstat(fd).st_mode
            if not stat.S_ISSOCK(mode):
                os.write(2, f"child: fd {fd} not a socket before exec\n".encode())
                os._exit(2)
        os.execve(cmd[0], cmd, env)

    pid = os.fork()
    if pid == 0:
        child()

    # Parent must not keep the listen sockets open: if maiden dies, connects must
    # fail fast with ECONNREFUSED instead of hanging in an un-accepted backlog.
    http_s.close()
    tls_s.close()
    reaped = False

    try:
        host_name = socket.gethostname().split(".")[0]
        host_local = host_name + ".local"
        lan = non_loopback_ipv4()
        print(f"waiting for maiden on :{http_port} (cold TLS mint may take a few seconds)...", flush=True)

        ready = False
        # Cold LibreSSL RSA mint can take tens of seconds; budget ~90s.
        for i in range(360):
            if not child_alive(pid):
                reaped = True
                print(open(log_path, encoding="utf-8", errors="replace").read(), file=sys.stderr)
                raise SystemExit("maiden exited before becoming ready")
            try:
                st, _, _ = raw_http("127.0.0.1", http_port, "/api/v1", host_local)
                if st == 200:
                    ready = True
                    break
            except OSError:
                pass
            if i % 20 == 19:
                elapsed = (i + 1) * 0.25
                print(f"  still waiting ({elapsed:.0f}s)...", flush=True)
            time.sleep(0.25)
        if not ready:
            print(open(log_path, encoding="utf-8", errors="replace").read(), file=sys.stderr)
            raise SystemExit("server did not become ready")

        # Loopback: /maiden/ stays cleartext (200 index or 302 to trailing slash).
        st, hdrs, _ = raw_http("127.0.0.1", http_port, "/maiden/", host_local)
        assert st in (200, 302), f"loopback /maiden/ expected 200/302, got {st}"
        loc = hdrs.get("location", "")
        assert not loc.startswith("https://"), f"loopback must not redirect to https: {loc}"
        print("ok  loopback /maiden/", st, flush=True)

        # Non-loopback: redirect to https.
        st, hdrs, _ = raw_http(lan, http_port, "/maiden/", host_local)
        assert st == 301, f"non-loopback /maiden/ expected 301, got {st}"
        assert hdrs.get("location") == f"https://{host_local}/maiden/", hdrs.get("location")
        print("ok  non-loopback /maiden/ →", hdrs.get("location"), flush=True)

        # CA URL: PEM, no redirect, even from non-loopback.
        # Cleartext HTTP is up before cold TLS mint finishes; wait for the CA.
        ca_ok = False
        for _ in range(360):
            if not child_alive(pid):
                reaped = True
                print(open(log_path, encoding="utf-8", errors="replace").read(), file=sys.stderr)
                raise SystemExit("maiden exited before CA was ready")
            try:
                st, hdrs, body = raw_http(lan, http_port, "/.well-known/norns-ca.crt", host_local)
                if st == 200:
                    assert hdrs.get("content-type") == "application/x-x509-ca-cert"
                    assert not hdrs.get("location")
                    assert body.startswith(b"-----BEGIN CERTIFICATE-----")
                    ca_ok = True
                    break
            except OSError:
                pass
            time.sleep(0.25)
        assert ca_ok, "CA PEM not served in time"
        print("ok  non-loopback CA PEM", flush=True)

        # Private unix backend: served, not redirected; mode 0600.
        for _ in range(360):
            if os.path.exists(sock_path):
                break
            time.sleep(0.25)
        mode = stat.S_IMODE(os.stat(sock_path).st_mode)
        assert mode == 0o600, f"unix sock mode {oct(mode)} != 0o600"
        st, hdrs, body = unix_http(sock_path, "/api/v1", host_local)
        assert st == 200, f"unix /api/v1 expected 200, got {st} {hdrs}"
        assert not hdrs.get("location")
        assert b'"api":"maiden"' in body or b'"api": "maiden"' in body
        print("ok  unix socket /api/v1 (not loopback-exempt / not redirected), mode 0600", flush=True)

        fp_path = os.path.join(tls_dir, "leaf.sha256")
        assert os.path.isfile(fp_path), "missing leaf.sha256"
        print("ok  leaf.sha256 present", flush=True)
        print("PASS", flush=True)
    finally:
        if not reaped:
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass
            for _ in range(20):
                try:
                    if os.waitpid(pid, os.WNOHANG) != (0, 0):
                        reaped = True
                        break
                except ChildProcessError:
                    reaped = True
                    break
                time.sleep(0.05)
            else:
                try:
                    os.kill(pid, signal.SIGKILL)
                    os.waitpid(pid, 0)
                except (OSError, ChildProcessError):
                    pass
        logf.close()


if __name__ == "__main__":
    main()

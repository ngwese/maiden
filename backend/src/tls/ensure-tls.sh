#!/bin/sh
# Ensure device CA + leaf under $1 for maiden TLS.
# Creates ca.key/ca.crt on first run; regenerates leaf.key/leaf.crt (+ hostname,
# leaf.sha256) when hostname changes. Leaf writes are atomic (tmp + mv).
#
# Requires openssl(1) on PATH (OpenSSL 1.1.1+ or LibreSSL with -addext).
# Override binary with OPENSSL=/path/to/openssl.
set -eu

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "usage: ensure-tls.sh <tls-dir>" >&2
  exit 2
fi

DIR=$1
OPENSSL=${OPENSSL:-openssl}
CA_DAYS=3650
LEAF_DAYS=825
CA_CN=norns-maiden-ca

command -v "$OPENSSL" >/dev/null 2>&1 || {
  echo "ensure-tls: openssl not found (OPENSSL=$OPENSSL)" >&2
  exit 1
}

HOST=$(hostname 2>/dev/null || true)
HOST=${HOST%%.*}
if [ -z "$HOST" ]; then
  echo "ensure-tls: empty hostname" >&2
  exit 1
fi

mkdir -p "$DIR"

# --- SAN: DNS:host, DNS:host.local, non-loopback IPv4 ---
SANS="DNS:${HOST}"
case "$HOST" in
  *.local) ;;
  *) SANS="${SANS},DNS:${HOST}.local" ;;
esac

collect_ips() {
  if command -v ip >/dev/null 2>&1; then
    ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1
    return
  fi
  if command -v ifconfig >/dev/null 2>&1; then
    # macOS / BSD: inet lines that are not 127.*
    ifconfig 2>/dev/null | awk '/inet / {print $2}' | grep -v '^127\.' || true
  fi
}

for ip in $(collect_ips); do
  case "$ip" in
    ''|127.*) continue ;;
    *) SANS="${SANS},IP:${ip}" ;;
  esac
done

chmod_key() { chmod 600 "$1" 2>/dev/null || true; }
chmod_pub() { chmod 644 "$1" 2>/dev/null || true; }

# --- CA (once) ---
# PKCS#8 ("BEGIN PRIVATE KEY") — ianic/tls.zig does not accept PKCS#1 RSA PEM.
gen_rsa_key() {
  "$OPENSSL" genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1"
}

if [ ! -f "$DIR/ca.key" ] || [ ! -f "$DIR/ca.crt" ]; then
  umask 077
  gen_rsa_key "$DIR/ca.key"
  "$OPENSSL" req -new -x509 -key "$DIR/ca.key" -out "$DIR/ca.crt" \
    -days "$CA_DAYS" -sha256 -subj "/CN=${CA_CN}" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -addext "subjectKeyIdentifier=hash"
  chmod_key "$DIR/ca.key"
  chmod_pub "$DIR/ca.crt"
fi

# --- Leaf when missing or hostname changed ---
NEED_LEAF=0
[ -f "$DIR/leaf.key" ] && [ -f "$DIR/leaf.crt" ] || NEED_LEAF=1
STORED=
[ -f "$DIR/hostname" ] && STORED=$(tr -d ' \t\r\n' < "$DIR/hostname" || true)
[ "$STORED" = "$HOST" ] || NEED_LEAF=1

if [ "$NEED_LEAF" -eq 1 ]; then
  TMP="$DIR/.leaf-tmp.$$"
  mkdir -p "$TMP"
  cleanup() { rm -rf "$TMP"; }
  trap cleanup EXIT INT TERM

  umask 077
  gen_rsa_key "$TMP/leaf.key"
  "$OPENSSL" req -new -key "$TMP/leaf.key" -out "$TMP/leaf.csr" -subj "/CN=${HOST}"

  {
    echo "basicConstraints=critical,CA:FALSE"
    echo "keyUsage=critical,digitalSignature,keyEncipherment"
    echo "extendedKeyUsage=serverAuth"
    echo "subjectAltName=${SANS}"
    echo "subjectKeyIdentifier=hash"
  } > "$TMP/ext.cnf"

  "$OPENSSL" x509 -req -in "$TMP/leaf.csr" \
    -CA "$DIR/ca.crt" -CAkey "$DIR/ca.key" -CAcreateserial \
    -out "$TMP/leaf.crt" -days "$LEAF_DAYS" -sha256 \
    -extfile "$TMP/ext.cnf"

  chmod_key "$TMP/leaf.key"
  chmod_pub "$TMP/leaf.crt"
  mv -f "$TMP/leaf.key" "$DIR/leaf.key"
  mv -f "$TMP/leaf.crt" "$DIR/leaf.crt"
  printf '%s\n' "$HOST" > "$DIR/hostname"
  chmod_pub "$DIR/hostname"

  trap - EXIT INT TERM
  cleanup
fi

# --- Fingerprint for the norns system menu ---
FP=$("$OPENSSL" x509 -in "$DIR/leaf.crt" -fingerprint -sha256 -noout)
# "SHA256 Fingerprint=AB:CD:..." or "sha256 Fingerprint=..."
FP=${FP#*=}
printf '%s\n' "$FP" > "$DIR/leaf.sha256"
chmod_pub "$DIR/leaf.sha256"

exit 0

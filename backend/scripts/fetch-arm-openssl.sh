#!/usr/bin/env bash
# Download Debian OpenSSL -dev + runtime .debs and flatten into Zig-friendly
# prefixes for arm cross builds:
#   backend/vendor/openssl/armhf-bullseye   (OpenSSL 1.1, arm-linux-gnueabihf)
#   backend/vendor/openssl/aarch64-trixie   (OpenSSL 3, aarch64-linux-gnu)
#
# Requires: curl, ar, tar
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="${ROOT}/vendor/openssl"
TMP="${VENDOR}/.tmp-fetch"
MIRROR_MAIN="https://deb.debian.org/debian"
MIRROR_SEC="https://security.debian.org/debian-security"
UA="Mozilla/5.0 (compatible; maiden-fetch-arm-openssl/1.0)"

# Pinned to filenames present on deb.debian.org pool mirrors.
# Bump when you intentionally want a newer security revision.
BULLSEYE_VER="1.1.1w-0+deb11u1"
TRIXIE_VER="3.5.10-1~deb13u1"

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "error: missing required tool: $1" >&2
    exit 1
  }
}

need curl
need ar
need tar

rm -rf "${TMP}"
mkdir -p "${TMP}" "${VENDOR}"

download() {
  local url="$1" out="$2"
  echo "fetch ${url}"
  curl -fsSL -A "${UA}" -o "${out}" "${url}"
}

# Try security pool first, then main pool.
download_deb() {
  local filename="$1" out="$2"
  local urls=(
    "${MIRROR_SEC}/pool/updates/main/o/openssl/${filename}"
    "${MIRROR_MAIN}/pool/main/o/openssl/${filename}"
  )
  local url
  for url in "${urls[@]}"; do
    if curl -fsSL -A "${UA}" -o "${out}" "${url}" 2>/dev/null; then
      echo "fetch ${url}"
      return 0
    fi
  done
  echo "error: could not download ${filename}" >&2
  return 1
}

# Unpack a .deb into $2 (merges data.tar.* usr/ tree).
unpack_deb() {
  local deb="$1" dest="$2"
  local work
  work="$(mktemp -d "${TMP}/deb.XXXXXX")"
  (
    cd "${work}"
    ar x "${deb}"
    local data
    data="$(echo data.tar.*)"
    mkdir -p extracted
    tar -xf "${data}" -C extracted
  )
  mkdir -p "${dest}/usr"
  if [[ -d "${work}/extracted/usr" ]]; then
    cp -a "${work}/extracted/usr/." "${dest}/usr/"
  fi
  rm -rf "${work}"
}

# Flatten Debian multiarch layout into {prefix}/include and {prefix}/lib.
flatten_prefix() {
  local src="$1" prefix="$2" triplet="$3"
  rm -rf "${prefix}"
  mkdir -p "${prefix}/include" "${prefix}/lib"

  if [[ -d "${src}/usr/include" ]]; then
    cp -a "${src}/usr/include/." "${prefix}/include/"
  fi

  # Debian keeps opensslconf.h under the multiarch include dir. Flatten it into
  # include/openssl/ so a single -I${prefix}/include is enough for Translate-C.
  local multiarch_inc="${prefix}/include/${triplet}/openssl"
  if [[ -d "${multiarch_inc}" ]]; then
    mkdir -p "${prefix}/include/openssl"
    cp -a "${multiarch_inc}/." "${prefix}/include/openssl/"
    rm -rf "${prefix}/include/${triplet}"
  fi

  local libdir="${src}/usr/lib/${triplet}"
  if [[ ! -d "${libdir}" ]]; then
    echo "error: expected ${libdir} after unpack" >&2
    exit 1
  fi
  shopt -s nullglob
  local f
  for f in "${libdir}"/libcrypto* "${libdir}"/libssl*; do
    cp -a "${f}" "${prefix}/lib/"
  done
  if [[ -d "${libdir}/pkgconfig" ]]; then
    cp -a "${libdir}/pkgconfig" "${prefix}/lib/"
  fi
  shopt -u nullglob

  if [[ ! -e "${prefix}/include/openssl/evp.h" ]]; then
    echo "error: missing include/openssl/evp.h in ${prefix}" >&2
    exit 1
  fi
  if [[ ! -e "${prefix}/include/openssl/opensslconf.h" ]] && \
     [[ ! -e "${prefix}/include/openssl/configuration.h" ]]; then
    echo "error: missing opensslconf/configuration.h in ${prefix}/include/openssl" >&2
    exit 1
  fi
  if ! ls "${prefix}"/lib/libcrypto.so* >/dev/null 2>&1 && \
     ! ls "${prefix}"/lib/libcrypto.a >/dev/null 2>&1; then
    echo "error: missing libcrypto in ${prefix}/lib" >&2
    exit 1
  fi
}

fetch_pair() {
  local arch="$1" ver="$2" runtime_pkg="$3" triplet="$4" out_name="$5"

  local work="${TMP}/${out_name}"
  rm -rf "${work}"
  mkdir -p "${work}/usr"

  local dev="libssl-dev_${ver}_${arch}.deb"
  local run="${runtime_pkg}_${ver}_${arch}.deb"
  local dest_dev="${TMP}/${dev}"
  local dest_run="${TMP}/${run}"

  download_deb "${dev}" "${dest_dev}"
  download_deb "${run}" "${dest_run}"

  unpack_deb "${dest_dev}" "${work}"
  unpack_deb "${dest_run}" "${work}"

  local prefix="${VENDOR}/${out_name}"
  flatten_prefix "${work}" "${prefix}" "${triplet}"
  echo "ready ${prefix}"
}

fetch_pair "armhf" "${BULLSEYE_VER}" "libssl1.1" \
  "arm-linux-gnueabihf" "armhf-bullseye"

fetch_pair "arm64" "${TRIXIE_VER}" "libssl3t64" \
  "aarch64-linux-gnu" "aarch64-trixie"

rm -rf "${TMP}"

echo
echo "Use with:"
echo "  zig build -Dtarget=arm-linux-gnueabihf.2.31 -Dopenssl-prefix=${VENDOR}/armhf-bullseye"
echo "  zig build -Dtarget=aarch64-linux-gnu -Dopenssl-prefix=${VENDOR}/aarch64-trixie"

#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# =============================================================================
#  Builds the Alpine Linux root filesystem for the embedded iSH runtime.
# -----------------------------------------------------------------------------
#  Steps:
#   1. Download Alpine's i386 ("x86") minirootfs tarball (cached, SHA-256 checked).
#   2. Build iSH's host tool tools/fakefsify using meson + ninja.
#   3. Run fakefsify to turn the tarball into ish-rootfs/base/ (meta.db + data/).
#
#  The generated ish-rootfs/ folder is NOT committed to Git (see .gitignore).
#  The build workflow runs this script and bundles ish-rootfs/ in the app.
#  On first launch the app copies it into Application Support and runs
#  `apk add git nodejs npm python3 py3-pip ca-certificates` inside Alpine.
#
#  Needs (macOS): brew install meson ninja llvm lld libarchive
#  Needs (Linux): meson, ninja, clang, lld, libarchive-dev, sqlite3
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ISH="$ROOT/ish"
OUT_DIR="${ISH_ROOTFS_DIR:-$ROOT/ish-rootfs}"
CACHE_DIR="${ISH_ROOTFS_CACHE:-$ROOT/.ish-cache}"

# Alpine 3.19 is used on purpose: the iSH CPU emulator does not support the
# unaligned 64-bit atomics that Python 3.14 (Alpine 3.24+) uses at startup, and
# Node.js 24 (Alpine 3.24+) hits an unsupported instruction. Alpine 3.19 has
# Python 3.12 and Node.js 20, which run on iSH.
ALPINE_BRANCH="v3.19"
ALPINE_VERSION="3.19.8"
ALPINE_FILE="alpine-minirootfs-${ALPINE_VERSION}-x86.tar.gz"
ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/releases/x86/${ALPINE_FILE}"
ALPINE_SHA256="02b8c6be872436efcf95695b90e9fea8933b3b3ee1c087da296714d7572fcfda"

for bin in meson ninja curl; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "error: $bin is not installed. Run: brew install meson ninja llvm lld libarchive" >&2
        exit 1
    fi
done

if command -v brew >/dev/null 2>&1; then
    LLVM_PREFIX="$(brew --prefix llvm 2>/dev/null || true)"
    if [[ -n "$LLVM_PREFIX" && -d "$LLVM_PREFIX/bin" ]]; then
        export PATH="$LLVM_PREFIX/bin:$PATH"
    fi
fi

sha256_of() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        sha256sum "$1" | awk '{print $1}'
    fi
}

mkdir -p "$CACHE_DIR"
TARBALL="$CACHE_DIR/$ALPINE_FILE"
if [[ ! -f "$TARBALL" ]] || [[ "$(sha256_of "$TARBALL")" != "$ALPINE_SHA256" ]]; then
    echo "Downloading $ALPINE_FILE …"
    rm -f "$TARBALL"
    curl -fsSL --retry 3 -o "$TARBALL.part" "$ALPINE_URL"
    mv "$TARBALL.part" "$TARBALL"
fi
if [[ "$(sha256_of "$TARBALL")" != "$ALPINE_SHA256" ]]; then
    echo "error: SHA-256 mismatch for $ALPINE_FILE" >&2
    exit 1
fi
echo "Alpine minirootfs OK: $ALPINE_FILE"

# --- Build fakefsify for the build machine (not for iOS) --------------------
HOST_BUILD="$ISH/build-host"
if [[ ! -x "$HOST_BUILD/tools/fakefsify" && ! -x "$HOST_BUILD/fakefsify" ]]; then
    echo "Building iSH fakefsify for the host…"
    rm -rf "$HOST_BUILD"
    LOG="$CACHE_DIR/fakefsify-build.log"
    if ! meson setup "$HOST_BUILD" "$ISH" \
        --buildtype=release \
        -Dkernel=ish \
        -Dengine=asbestos \
        -Dlog='' \
        -Dnolog='' \
        -Dlog_handler=dprintf >"$LOG" 2>&1; then
        echo "error: meson setup (host fakefsify) failed (last 25 lines):" >&2
        tail -n 25 "$LOG" >&2
        exit 1
    fi
    if ! ninja -C "$HOST_BUILD" tools/fakefsify >"$LOG" 2>&1; then
        echo "error: ninja (host fakefsify) failed (last 25 lines):" >&2
        tail -n 25 "$LOG" >&2
        exit 1
    fi
fi

FAKEFSIFY=""
for candidate in "$HOST_BUILD/tools/fakefsify" "$HOST_BUILD/fakefsify"; do
    if [[ -x "$candidate" ]]; then
        FAKEFSIFY="$candidate"
        break
    fi
done
if [[ -z "$FAKEFSIFY" ]]; then
    echo "error: fakefsify was not built. Install libarchive and retry." >&2
    exit 1
fi

# --- Convert the Alpine tarball to an iSH fakefs ----------------------------
rm -rf "$OUT_DIR/base"
mkdir -p "$OUT_DIR"
"$FAKEFSIFY" "$TARBALL" "$OUT_DIR/base"

if [[ ! -f "$OUT_DIR/base/meta.db" || ! -d "$OUT_DIR/base/data" ]]; then
    echo "error: fakefsify did not create base/meta.db and base/data" >&2
    exit 1
fi

cat > "$OUT_DIR/NOTICE.txt" <<EOF
Alpine Linux root filesystem for the embedded iSH runtime.

Base image : alpine-minirootfs-${ALPINE_VERSION}-x86.tar.gz (i386/x86)
Source     : $ALPINE_URL
SHA-256    : $ALPINE_SHA256
Built with : iSH tools/fakefsify (https://github.com/ish-app/ish, GPL-3.0)

The rootfs is generated at build time and is not stored in Git.
On first launch the app installs git, nodejs, npm, python3, py3-pip and
ca-certificates with apk, sets pip break-system-packages=true, and adds a
pip -> pip3 symlink if needed. For compiled pip packages run:
  apk add build-base python3-dev
EOF

du -sh "$OUT_DIR" "$OUT_DIR/base"
echo "Rootfs ready: $OUT_DIR/base"

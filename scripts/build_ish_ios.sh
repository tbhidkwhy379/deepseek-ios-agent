#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# =============================================================================
#  Builds the vendored iSH core (GPL-3.0) as static libraries for iOS (arm64).
# -----------------------------------------------------------------------------
#  Runs on macOS with Xcode. Outputs:
#    ish/build-ios/libish.a
#    ish/build-ios/libish_emu.a
#    ish/build-ios/libfakefs.a
#
#  This does NOT use iSH's Xcode project and never signs anything. The app
#  target in project.yml links these static libraries with code signing off.
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ISH="$ROOT/ish"
BUILD="$ISH/build-ios"
TOOLS="$ISH/build-ios-tools"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: build_ish_ios.sh needs macOS with Xcode (xcrun, iPhoneOS SDK)." >&2
    exit 1
fi

for bin in meson ninja xcrun; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "error: $bin is not installed. Run: brew install xcodegen meson ninja llvm lld libarchive" >&2
        exit 1
    fi
done

# LLVM clang + ld.lld are needed for iSH's i386 VDSO. Put Homebrew LLVM first.
if command -v brew >/dev/null 2>&1; then
    LLVM_PREFIX="$(brew --prefix llvm 2>/dev/null || true)"
    if [[ -n "$LLVM_PREFIX" && -d "$LLVM_PREFIX/bin" ]]; then
        export PATH="$LLVM_PREFIX/bin:$PATH"
    fi
fi

if ! command -v ld.lld >/dev/null 2>&1; then
    echo "error: ld.lld is not installed. Run: brew install llvm lld" >&2
    exit 1
fi

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
MIN_IOS="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"

mkdir -p "$TOOLS"

cat > "$TOOLS/cc-ios.sh" <<EOF
#!/bin/sh
exec xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=$MIN_IOS -isysroot "$SDK_PATH" "\$@"
EOF
cat > "$TOOLS/ar-ios.sh" <<EOF
#!/bin/sh
exec xcrun --sdk iphoneos ar "\$@"
EOF
chmod +x "$TOOLS/cc-ios.sh" "$TOOLS/ar-ios.sh"

cat > "$TOOLS/cross.txt" <<EOF
[binaries]
c = '$TOOLS/cc-ios.sh'
ar = '$TOOLS/ar-ios.sh'

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[properties]
needs_exe_wrapper = true
EOF

LOG="$TOOLS/build.log"
if [[ ! -f "$BUILD/build.ninja" ]]; then
    rm -rf "$BUILD"
    if ! meson setup "$BUILD" "$ISH" \
        --cross-file "$TOOLS/cross.txt" \
        --buildtype=debugoptimized \
        -Dkernel=ish \
        -Dengine=asbestos \
        -Dlog='' \
        -Dnolog='' \
        -Dlog_handler=dprintf >"$LOG" 2>&1; then
        echo "error: meson setup failed (last 25 lines):" >&2
        tail -n 25 "$LOG" >&2
        exit 1
    fi
fi

if ! ninja -C "$BUILD" libish.a libish_emu.a libfakefs.a >"$LOG" 2>&1; then
    echo "error: ninja failed (last 25 lines):" >&2
    tail -n 25 "$LOG" >&2
    exit 1
fi

for f in libish.a libish_emu.a libfakefs.a vdso/libvdso.so.elf; do
    if [[ ! -f "$BUILD/$f" ]]; then
        echo "error: expected iSH build output is missing: $BUILD/$f" >&2
        exit 1
    fi
done

ls -lh "$BUILD/libish.a" "$BUILD/libish_emu.a" "$BUILD/libfakefs.a" "$BUILD/vdso/libvdso.so.elf"

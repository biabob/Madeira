#!/usr/bin/env bash
set -euo pipefail
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 8)}"
WINE="$ROOT/wine"
MINGW="$ROOT/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin"
export PATH="$MINGW:$PATH"

[[ -x "$WINE/configure" ]] || { echo "ERROR: wine submodule is missing" >&2; exit 1; }

# On an Intel (x86_64) build host, configure the trees as a cross build for
# arm64 macOS, so config.h and the PE architectures match an Apple Silicon
# build. Wine's build tools then come from a native x86_64 tools-only tree.
CROSS=()
if [[ "$(uname -m)" != "arm64" ]]; then
  if [[ ! -f "$WINE/build-tools/Makefile" ]]; then
    echo "Configuring Wine build tools (native $(uname -m))..."
    mkdir -p "$WINE/build-tools"
    (
      cd "$WINE/build-tools"
      CC=/usr/bin/clang CXX=/usr/bin/clang++ \
        ../configure --enable-archs="$(uname -m)" --disable-tests --without-x \
        --without-freetype --without-gnutls --without-gstreamer
    )
  fi
  make -C "$WINE/build-tools" -j"$JOBS" tools/all tools/widl/all tools/winebuild/all tools/winegcc/all __tooldeps__ \
    tools/wrc/all tools/wmc/all tools/sfnt2fon/all
  # wrc looks for nls/locale.nls next to its own build tree.
  for f in "$WINE"/nls/*.nls; do
    mkdir -p "$WINE/build-tools/nls"
    [[ -e "$WINE/build-tools/nls/$(basename "$f")" ]] || ln -s "$f" "$WINE/build-tools/nls/"
  done
  CROSS=(--host=aarch64-apple-darwin --with-wine-tools="$WINE/build-tools"
         CC="/usr/bin/clang -arch arm64" CXX="/usr/bin/clang++ -arch arm64")
fi

# Native macOS build tree. Madeira's iOS unix-side libraries consume config.h,
# generated headers, and host build outputs from here. aarch64 is the native
# PE architecture used by the tracked Wine/DXMT side.
if [[ ! -f "$WINE/build-macos/Makefile" ]]; then
  echo "Configuring Wine (macOS/aarch64)..."
  mkdir -p "$WINE/build-macos"
  (
    cd "$WINE/build-macos"
    ../configure --enable-archs=aarch64 --disable-tests --without-x \
      --without-freetype --without-gnutls --enable-winegstreamer ${CROSS[@]+"${CROSS[@]}"}
  )
fi

# The iOS static libraries only consume config.h, the build tools and the
# widl-generated headers, so build just those instead of every PE module.
if [[ ${#CROSS[@]} -gt 0 ]]; then
  # Cross tree: its tools come from build-tools (--with-wine-tools).
  make -C "$WINE/build-macos" -j"$JOBS" include/all
  [[ -e "$WINE/build-macos/tools" ]] || ln -s "$WINE/build-tools/tools" "$WINE/build-macos/tools"
else
  make -C "$WINE/build-macos" -j"$JOBS" tools/all tools/widl/all tools/winebuild/all include/all
fi

# Madeira's ntdll iOS build currently includes generated dwrite headers from a
# directory named build-arm64ec. Configure that tree reproducibly and build only
# the generated headers required by the iOS static libraries. The shared
# windows-runtime stage rebuilds the PE half before packaging.
if [[ ! -f "$WINE/build-arm64ec/Makefile" ]]; then
  echo "Configuring Wine (ARM64EC headers)..."
  mkdir -p "$WINE/build-arm64ec"
  (
    cd "$WINE/build-arm64ec"
    ../configure --enable-archs=arm64ec --without-x --disable-tests \
      --without-freetype --without-gnutls --enable-winegstreamer ${CROSS[@]+"${CROSS[@]}"}
  )
fi

make -C "$WINE/build-arm64ec" -j"$JOBS" include/dwrite.h include/dwrite_3.h
# Cross trees: DXMT's meson looks for winebuild inside each tree.
if [[ ${#CROSS[@]} -gt 0 ]]; then
  [[ -e "$WINE/build-arm64ec/tools/winebuild/winebuild" ]] || { rm -rf "$WINE/build-arm64ec/tools"; ln -s "$WINE/build-tools/tools" "$WINE/build-arm64ec/tools"; }
  [[ -e "$WINE/build-macos/tools/winebuild/winebuild" ]] || { rm -rf "$WINE/build-macos/tools"; ln -s "$WINE/build-tools/tools" "$WINE/build-macos/tools"; }
fi

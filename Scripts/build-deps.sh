#!/usr/bin/env bash
#
# DeckShell — fetch and build every native dependency inside ./Vendor.
#
# Nothing is installed outside the project directory: downloads, toolchains,
# object files and the resulting libraries all live under ./Vendor, which is
# disposable (delete it and rerun to rebuild from scratch).
#
#   Vendor/_downloads      downloaded archives (kept, so rebuilds are offline)
#   Vendor/_build          scratch build trees
#   Vendor/_install        universal headers + libraries consumed by Package.swift
#   Vendor/cmake           project-local CMake toolchain
#   Vendor/SwiftTerm       pinned SwiftTerm source
#   Vendor/Citadel         pinned Citadel source
#
# Environment overrides:
#   DECKSHELL_ARCHS="arm64"      build a single architecture (default: arm64 x86_64)
#   DECKSHELL_JOBS=8             parallel compile jobs (default: all CPU cores)
#   DECKSHELL_SKIP_X86_64=1      alias for DECKSHELL_ARCHS="arm64"
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR="$ROOT/Vendor"
DL="$VENDOR/_downloads"
BUILD="$VENDOR/_build"
INSTALL="$VENDOR/_install"
LOGS="$BUILD/logs"

# ---- Pinned versions (edit these to upgrade) --------------------------------
CMAKE_VERSION="3.31.8"
OPENSSL_VERSION="3.5.10"
FREERDP_VERSION="3.35.0"
SWIFTERM_REVISION="7691f85b222a67a66b58499e1b2647443cf0dda7" # tag v1.18.0
CITADEL_REVISION="ae8562f895de06ccb86fdb1cbb65fd99c8976e12"   # tag 0.12.1

CMAKE_SHA256="FILL_ME"
OPENSSL_SHA256="FILL_ME"
FREERDP_SHA256="FILL_ME"

MACOS_MIN="14.0"
if [[ "${DECKSHELL_SKIP_X86_64:-0}" == "1" ]]; then ARCHS="arm64"; else ARCHS="${DECKSHELL_ARCHS:-arm64 x86_64}"; fi
JOBS="${DECKSHELL_JOBS:-$(sysctl -n hw.ncpu)}"

# ---- Helpers ----------------------------------------------------------------
log()  { printf '\033[1;34m[deps]\033[0m %s\n' "$*"; }
step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[deps] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
have() { [[ -f "$1" ]]; }

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

# fetch <url> <output-path> <sha256>
fetch() {
  local url="$1" out="$2" expected="$3"
  if have "$out"; then
    local actual; actual="$(sha256_of "$out")"
    if [[ "$expected" != "FILL_ME" && "$actual" != "$expected" ]]; then
      log "checksum mismatch for $(basename "$out"), re-downloading"; rm -f "$out"
    else
      log "using cached $(basename "$out")"; return
    fi
  fi
  log "downloading $(basename "$out")"
  curl -fL --retry 3 --retry-delay 2 --progress-bar -o "$out.part" "$url"
  mv "$out.part" "$out"
  if [[ "$expected" != "FILL_ME" ]]; then
    local actual; actual="$(sha256_of "$out")"
    [[ "$actual" == "$expected" ]] || die "sha256 mismatch for $out (got $actual, expected $expected)"
  fi
}

# checkout <url> <dir> <revision>
checkout() {
  local url="$1" dir="$2" rev="$3"
  if [[ -d "$dir/.git" ]] && [[ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" == "$rev" ]]; then
    log "using cached $(basename "$dir") @ ${rev:0:8}"; return
  fi
  step "Checking out $(basename "$dir") @ ${rev:0:8}"
  rm -rf "$dir"
  git clone --quiet "$url" "$dir"
  git -C "$dir" checkout --quiet "$rev"
}

# run_logged <log-name> <command...>  — stream to the console and keep a log file
run_logged() {
  local name="$1"; shift
  mkdir -p "$LOGS"
  "$@" 2>&1 | tee "$LOGS/$name.log"
  return "${PIPESTATUS[0]}"
}

mkdir -p "$DL" "$BUILD" "$INSTALL/universal/lib" "$INSTALL/universal/include"

# ---- 1. Project-local CMake ---------------------------------------------------
CMAKE="$VENDOR/cmake/Contents/bin/cmake"
step "CMake $CMAKE_VERSION"
if ! have "$CMAKE"; then
  fetch "https://github.com/Kitware/CMake/releases/download/v$CMAKE_VERSION/cmake-$CMAKE_VERSION-macos-universal.tar.gz" \
        "$DL/cmake-$CMAKE_VERSION-macos-universal.tar.gz" "$CMAKE_SHA256"
  rm -rf "$VENDOR/cmake" "$VENDOR/cmake.tmp"
  mkdir -p "$VENDOR/cmake.tmp"
  tar -xzf "$DL/cmake-$CMAKE_VERSION-macos-universal.tar.gz" -C "$VENDOR/cmake.tmp"
  mv "$VENDOR/cmake.tmp/cmake-$CMAKE_VERSION-macos-universal/CMake.app" "$VENDOR/cmake"
  rm -rf "$VENDOR/cmake.tmp"
fi
log "$(basename "$CMAKE") -> $("$CMAKE" --version | head -1)"

# ---- 2. SwiftTerm + Citadel sources (consumed as local Swift packages) -------
step "SwiftTerm and Citadel sources"
checkout https://github.com/migueldeicaza/SwiftTerm.git "$VENDOR/SwiftTerm" "$SWIFTERM_REVISION"
checkout https://github.com/orlandos-nl/Citadel.git "$VENDOR/Citadel" "$CITADEL_REVISION"
# One line patch: Citadel does not expose the transport channel, which is needed to open
# interactive PTY shells. Applied once; skipped when already applied.
if ! git -C "$VENDOR/Citadel" apply --reverse --check "$ROOT/Scripts/patches/citadel-transport-channel.patch" 2>/dev/null; then
  git -C "$VENDOR/Citadel" apply "$ROOT/Scripts/patches/citadel-transport-channel.patch"
fi

# ---- 3. OpenSSL --------------------------------------------------------------
OPENSSL_SLUG="openssl-$OPENSSL_VERSION"
step "OpenSSL $OPENSSL_VERSION"
fetch "https://github.com/openssl/openssl/releases/download/$OPENSSL_SLUG/$OPENSSL_SLUG.tar.gz" \
      "$DL/$OPENSSL_SLUG.tar.gz" "$OPENSSL_SHA256"
if ! have "$BUILD/src/$OPENSSL_SLUG/Configure"; then
  rm -rf "$BUILD/src/$OPENSSL_SLUG"
  mkdir -p "$BUILD/src"
  tar -xzf "$DL/$OPENSSL_SLUG.tar.gz" -C "$BUILD/src"
fi
for arch in $ARCHS; do
  prefix="$BUILD/openssl-install-$arch"
  if have "$prefix/lib/libssl.3.dylib"; then log "OpenSSL $arch already built"; continue; fi
  step "Building OpenSSL for $arch"
  case "$arch" in
    arm64)  target="darwin64-arm64-cc" ;;
    x86_64) target="darwin64-x86_64-cc" ;;
    *) die "unsupported architecture $arch" ;;
  esac
  tree="$BUILD/openssl-$arch"
  rm -rf "$tree"; mkdir -p "$tree"
  (
    cd "$tree"
    export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN"
    run_logged "openssl-configure-$arch" "$BUILD/src/$OPENSSL_SLUG/Configure" "$target" \
      shared no-tests no-docs no-apps no-legacy no-engine no-module no-dso \
      --prefix="$prefix" --libdir=lib
    run_logged "openssl-build-$arch" make -j"$JOBS"
    run_logged "openssl-install-$arch" make -j"$JOBS" install_sw
  )
  # Give the libraries the install name they will have inside the app bundle.
  for lib in libssl libcrypto; do
    install_name_tool -id "@rpath/$lib.3.dylib" "$prefix/lib/$lib.3.dylib"
  done
  rm -rf "$tree"
done

# ---- 4. FreeRDP / WinPR -------------------------------------------------------
step "FreeRDP $FREERDP_VERSION"
fetch "https://github.com/FreeRDP/FreeRDP/archive/refs/tags/$FREERDP_VERSION.tar.gz" \
      "$DL/freerdp-$FREERDP_VERSION.tar.gz" "$FREERDP_SHA256"
if ! have "$BUILD/src/FreeRDP-$FREERDP_VERSION/CMakeLists.txt"; then
  rm -rf "$BUILD/src/FreeRDP-$FREERDP_VERSION"
  mkdir -p "$BUILD/src"
  tar -xzf "$DL/freerdp-$FREERDP_VERSION.tar.gz" -C "$BUILD/src"
fi
for arch in $ARCHS; do
  prefix="$BUILD/freerdp-install-$arch"
  if have "$prefix/lib/libfreerdp3.dylib"; then log "FreeRDP $arch already built"; continue; fi
  step "Building FreeRDP for $arch"
  tree="$BUILD/freerdp-$arch"
  ossl="$BUILD/openssl-install-$arch"
  [[ -d "$ossl/lib" ]] || die "OpenSSL for $arch is missing"
  rm -rf "$tree"; mkdir -p "$tree"
  run_logged "freerdp-configure-$arch" "$CMAKE" -S "$BUILD/src/FreeRDP-$FREERDP_VERSION" -B "$tree" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
    -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_INSTALL_NAME_DIR=@rpath \
    -DCMAKE_PREFIX_PATH="$ossl" \
    -DOPENSSL_ROOT_DIR="$ossl" \
    -DBUILD_SHARED_LIBS=ON \
    -DBUILD_TESTING=OFF \
    -DWITH_SERVER=OFF \
    -DWITH_X11=OFF \
    -DWITH_WAYLAND=OFF \
    -DWITH_SDL=OFF \
    -DWITH_MANPAGES=OFF \
    -DWITH_FFMPEG=OFF \
    -DWITH_GSTREAMER=OFF \
    -DWITH_ALSA=OFF \
    -DWITH_PULSE=OFF \
    -DWITH_OSS=OFF \
    -DWITH_LIBSYSTEMD=OFF \
    -DWITH_PCSC=OFF \
    -DWITH_CUPS=OFF \
    -DWITH_JPEG=OFF \
    -DWITH_OPENH264=OFF \
    -DWITH_ICU=OFF \
    -DWITH_KRB5=OFF \
    -DWITH_WEBVIEW=OFF \
    -DWITH_SWSCALE=OFF \
    -DCHANNEL_URBDRC=OFF \
    -DWITH_JSON_DISABLED=ON \
    -DCMAKE_DISABLE_FIND_PACKAGE_PkgConfig=ON \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local"
  run_logged "freerdp-build-$arch" "$CMAKE" --build "$tree" --config Release --parallel "$JOBS"
  run_logged "freerdp-install-$arch" "$CMAKE" --install "$tree" --config Release
done

# ---- 5. Merge architectures --------------------------------------------------
step "Assembling universal libraries in Vendor/_install"
first="${ARCHS%% *}"
for lib in libfreerdp3.3.dylib libfreerdp-client3.3.dylib libwinpr3.3.dylib; do
  [[ -f "$BUILD/freerdp-install-$first/lib/$lib" ]] || die "FreeRDP did not produce $lib"
  inputs=()
  for arch in $ARCHS; do inputs+=("$BUILD/freerdp-install-$arch/lib/$lib"); done
  lipo -create -output "$INSTALL/universal/lib/$lib" "${inputs[@]}"
done
for lib in libssl.3.dylib libcrypto.3.dylib; do
  inputs=()
  for arch in $ARCHS; do inputs+=("$BUILD/openssl-install-$arch/lib/$lib"); done
  lipo -create -output "$INSTALL/universal/lib/$lib" "${inputs[@]}"
done
rm -rf "$INSTALL/universal/include"
mkdir -p "$INSTALL/universal/include"
cp -R "$BUILD/freerdp-install-$first/include/." "$INSTALL/universal/include/"
cp -R "$BUILD/openssl-install-$first/include/openssl" "$INSTALL/universal/include/openssl"

step "Done"
for lib in "$INSTALL/universal/lib/"*.dylib; do
  printf '   %-28s %s\n' "$(basename "$lib")" "$(lipo -archs "$lib" | tr '\n' ' ')"
done

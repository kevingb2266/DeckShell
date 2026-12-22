#!/usr/bin/env bash
#
# DeckShell — one-shot build: fetch dependencies, compile everything, bundle and sign.
#
#   ./build.sh                 -> build/DeckShell.app (universal: Apple Silicon + Intel)
#   ./build.sh arm64           -> Apple Silicon only (about twice as fast)
#   ./build.sh x86_64          -> Intel only
#
# Nothing is written outside the project directory. HOME is redirected for the build
# tools, so SwiftPM and friends keep their caches in .build/ instead of your home folder.
# The only requirement is a full Xcode (command line tools alone are not enough).
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

log()  { printf '\033[1;34m[build]\033[0m %s\n' "$*"; }
step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[build] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

VERSION="1.0.0"
BUILD_NUMBER="1"
BUNDLE_ID="com.deckshell.macos"
APP_NAME="DeckShell"

ARCH_ARGS=()
case "${1:-}" in
  arm64)  ARCH_ARGS=(--arch arm64) ;;
  x86_64) ARCH_ARGS=(--arch x86_64) ;;
  "")     ARCH_ARGS=(--arch arm64 --arch x86_64) ;;
  *)      die "unknown argument '$1' (use arm64 or x86_64)" ;;
esac

# Keep every cache inside the project: SwiftPM, clang modules, git, curl.
export HOME="$ROOT/.build/home"
mkdir -p "$HOME"

SWIFT_FLAGS=(--scratch-path .build --cache-path .build/cache --config-path .build/config --security-path .build/security)
OUT="$ROOT/build"
APP="$OUT/$APP_NAME.app"
LOGS="$ROOT/.build/logs"
mkdir -p "$LOGS"

# ---- 1. Toolchain ------------------------------------------------------------
step "Checking the toolchain"
xcode-select -p >/dev/null 2>&1 || die "Xcode is not installed or not selected (run: sudo xcode-select -s /Applications/Xcode.app)"
xcodebuild -version >/dev/null 2>&1 || die "a full Xcode is required (the command line tools alone cannot build Swift packages)"
log "$(swift --version 2>&1 | head -1)"
log "$(xcodebuild -version 2>&1 | head -1)"

# ---- 2. Dependencies (OpenSSL, FreeRDP, SwiftTerm, Citadel, curl headers) ----
step "Dependencies"
"$ROOT/Scripts/build-deps.sh" >"$LOGS/deps.log" 2>&1 || {
  tail -n 40 "$LOGS/deps.log"
  die "building dependencies failed (full log: $LOGS/deps.log)"
}
log "native libraries ready in Vendor/_install"

# libcurl itself ships with macOS; only its headers are needed, and the SDK has them.
if [[ ! -f Sources/CCurl/curl/curl.h ]]; then
  SDK="$(xcrun --sdk macosx --show-sdk-path)"
  [[ -f "$SDK/usr/include/curl/curl.h" ]] || die "libcurl headers not found in the macOS SDK"
  mkdir -p Sources/CCurl/curl
  cp -R "$SDK/usr/include/curl/." Sources/CCurl/curl/
  log "copied libcurl headers from the SDK"
fi

# ---- 3. Compile --------------------------------------------------------------
step "Compiling DeckShell"
echo > "$LOGS/build-started"   # timestamp used to locate the fresh products
log "release build for: ${ARCH_ARGS[*]//--arch /}"
if ! swift build -c release "${ARCH_ARGS[@]}" "${SWIFT_FLAGS[@]}" --product DeckShell >"$LOGS/swift-build.log" 2>&1; then
  /usr/bin/grep -E "error:|Undefined symbols|ld: " "$LOGS/swift-build.log" | sort -u | head -n 40 || true
  die "compilation failed (full log: $LOGS/swift-build.log)"
fi
# `--arch` builds land in a per-architecture (or "apple/Products") folder, so take the
# newest executable produced since the build started rather than guessing the path.
BIN="$(find .build -type f -name DeckShell -perm +111 -newer "$LOGS/build-started" 2>/dev/null | head -n 1)"
[[ -n "$BIN" && -f "$BIN" ]] || die "executable not produced"
PRODUCTS="$(dirname "$BIN")"
log "architectures: $(lipo -archs "$BIN")"

# ---- 4. App bundle -----------------------------------------------------------
step "Bundling $APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"

# Native libraries the executable links against, with their install names set to @rpath.
for lib in libfreerdp3.3.dylib libfreerdp-client3.3.dylib libwinpr3.3.dylib libssl.3.dylib libcrypto.3.dylib; do
  [[ -f "Vendor/_install/universal/lib/$lib" ]] || die "missing Vendor/_install/universal/lib/$lib"
  cp "Vendor/_install/universal/lib/$lib" "$APP/Contents/Frameworks/"
done

# libssl still looks for libcrypto in the folder where it was compiled. Point it at the
# bundled copy, or the app fails to start once it leaves the build folder.
for arch in arm64 x86_64; do
  install_name_tool -change "$ROOT/Vendor/_build/openssl-install-$arch/lib/libcrypto.3.dylib" "@rpath/libcrypto.3.dylib" "$APP/Contents/Frameworks/libssl.3.dylib"
done

# Resource bundles SwiftPM produced for the dependencies (e.g. SwiftTerm's Metal shader).
find "$PRODUCTS" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$APP/Contents/Resources/" \;

# Icon.
if [[ ! -f "$ROOT/Resources/AppIcon.icns" ]]; then
  ICONSET="$ROOT/.build/AppIcon.iconset"
  rm -rf "$ICONSET" && mkdir -p "$ICONSET"
  swift "$ROOT/Scripts/make-icon.swift" "$ICONSET/icon_512x512@2x.png" >"$LOGS/icon.log" 2>&1 || {
    tail -n 5 "$LOGS/icon.log"; die "drawing the icon failed"
  }
  for spec in "16 icon_16x16" "32 icon_16x16@2x" "32 icon_32x32" "64 icon_32x32@2x" "128 icon_128x128" "256 icon_128x128@2x" "256 icon_256x256" "512 icon_256x256@2x" "512 icon_512x512"; do
    sips -z "${spec%% *}" "${spec%% *}" "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/${spec#* }.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$ROOT/Resources/AppIcon.icns"
fi
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"

# Licence notices, assembled from the licence files of the exact versions built.
"$ROOT/Scripts/make-notices.sh" > "$APP/Contents/Resources/ThirdPartyNotices.md"
cp "$APP/Contents/Resources/ThirdPartyNotices.md" "$ROOT/ThirdPartyNotices.md"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
	<key>CFBundleExecutable</key><string>$APP_NAME</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>$APP_NAME</string>
	<key>CFBundleDisplayName</key><string>$APP_NAME</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
	<key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSHumanReadableCopyright</key><string>Apache License 2.0</string>
	<key>NSSupportsAutomaticTermination</key><true/>
	<key>NSSupportsSuddenTermination</key><false/>
</dict>
</plist>
PLIST

# ---- 5. Sign -----------------------------------------------------------------
step "Signing"
# A code-signing certificate whose name starts with "DeckShell" in the login keychain gives
# every build the same identity, so the Keychain hands out saved passwords without asking
# after a rebuild. Without one the app is ad-hoc signed: it runs right away, but macOS asks
# for the Keychain password after every rebuild. Another identity can be forced with
# DECKSHELL_SIGN_IDENTITY (a Developer ID for distribution, for example).
SIGN="-"
SIGN_NOTE="ad-hoc signature: the Keychain asks once for its password after every rebuild"
if [[ -z "${DECKSHELL_SIGN_IDENTITY:-}" ]]; then
  DECKSHELL_SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null     | awk -F'"' '$2 ~ /^DeckShell/ { n = split($1, f, " "); print f[n]; exit }')"
fi
if [[ -n "${DECKSHELL_SIGN_IDENTITY:-}" ]]; then
  SIGN="$DECKSHELL_SIGN_IDENTITY"
  SIGN_NOTE="certificate: saved passwords open without a Keychain prompt"
fi
codesign --force --deep --sign "$SIGN" "$APP" 2> "$LOGS/codesign.log" || {
  cat "$LOGS/codesign.log"; die "codesign failed"
}
codesign --verify --deep --strict "$APP" 2>/dev/null || die "signature verification failed"

# ---- 6. Disk image -----------------------------------------------------------
step "Creating the disk image"
DMG="$OUT/$APP_NAME.dmg"
STAGING="$ROOT/.build/dmg"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
# The licence files travel inside the app (Contents/Resources), so the window holds only the app.
cp "$ROOT/Scripts/dmg/DS_Store" "$STAGING/.DS_Store"  # window layout: the app on the left, Applications on the right
hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$STAGING" -ov -format UDZO "$DMG" || die "creating the disk image failed"
codesign --force --sign "$SIGN" "$DMG" 2>/dev/null || true

# ---- 7. Report ---------------------------------------------------------------
step "Done"
log "$APP"
log "$DMG"
log "architectures: $(lipo -archs "$APP/Contents/MacOS/$APP_NAME")"
log "size: $(du -sh "$APP" | cut -f1)"
log "signed with: $SIGN_NOTE"
log "first launch on another Mac: right-click the app and choose Open (not notarized)"

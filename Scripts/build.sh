#!/bin/bash
#
# build.sh — compile KindleBeam and assemble a real .app bundle.
#
#   Scripts/build.sh              build into .build/KindleBeam.app
#   Scripts/build.sh --install    also copy to /Applications and ad-hoc sign there
#
# No Xcode required: CommandLineTools' Swift + swiftc are enough.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIG=release
APP_NAME="KindleBeam"
BUNDLE_ID="com.xapqrt.kindlebeam"
BUILD_DIR="$ROOT/.build"
APP="$BUILD_DIR/$APP_NAME.app"
INSTALL=false

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=true ;;
    --debug) CONFIG=debug ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

echo "==> toolchain"
swift --version | head -2
echo "    xcode-select: $(xcode-select -p)"

echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG" --product "$APP_NAME"

BIN="$BUILD_DIR/$CONFIG/$APP_NAME"
[ -x "$BIN" ] || { echo "build produced no binary at $BIN" >&2; exit 1; }

echo "==> assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"

# PkgInfo: classic four-char type/creator.
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> icon"
ICON_SRC="$BUILD_DIR/icon-1024.png"
if [ ! -f "$ICON_SRC" ]; then
  swift Scripts/make-icon.swift "$ICON_SRC"
fi
ICONSET="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
for spec in "16 16x16" "32 16x16@2x" "32 32x32" "64 32x32@2x" \
            "128 128x128" "256 128x128@2x" "256 256x256" "512 256x256@2x" \
            "512 512x512" "1024 512x512@2x"; do
  set -- $spec
  sips -z "$1" "$1" "$ICON_SRC" --out "$ICONSET/icon_$2.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> Info.plist"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>KindleBeam</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleSignature</key><string>????</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>KindleBeam — personal Kindle delivery tool</string>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>KindleBeam watches ~/Documents/KindleDrop for PDF and EPUB files you want to send to your Kindle.</string>
  <key>NSDesktopFolderUsageDescription</key>
  <string>KindleBeam reads PDF and EPUB files you drag in from the Desktop so it can convert and send them.</string>
  <key>NSDownloadsFolderUsageDescription</key>
  <string>KindleBeam reads PDF and EPUB files you drag in from Downloads so it can convert and send them.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>KindleBeam uses Finder to reveal converted files when you ask it to.</string>
</dict>
</plist>
PLIST

plutil -lint "$APP/Contents/Info.plist" >/dev/null

deploy_target() {
  local target="$1"
  codesign --force --sign - --timestamp=none "$target" 2>&1 | sed 's/^/    /'
  codesign --verify --deep --strict "$target" 2>&1 | sed 's/^/    /' || true
}

echo "==> ad-hoc codesign"
deploy_target "$APP"
xattr -cr "$APP" 2>/dev/null || true

echo "==> smoke test (headless CLI)"
"$APP/Contents/MacOS/$APP_NAME" --version

if $INSTALL; then
  echo "==> installing to /Applications"
  rm -rf "/Applications/$APP_NAME.app"
  ditto "$APP" "/Applications/$APP_NAME.app"
  xattr -cr "/Applications/$APP_NAME.app" 2>/dev/null || true
  codesign --force --sign - --timestamp=none "/Applications/$APP_NAME.app" 2>&1 | sed 's/^/    /'
  codesign --verify --strict "/Applications/$APP_NAME.app" && echo "    signature OK"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "/Applications/$APP_NAME.app" >/dev/null 2>&1 || true
  echo "    installed: /Applications/$APP_NAME.app"
fi

echo
echo "bundle: $APP"
du -sh "$APP" | sed 's/^/        /'
echo "done."

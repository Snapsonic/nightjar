#!/bin/bash
# Assemble Nightjar.app.
#
# Everything the app runs lives inside the bundle: the node as pre-bundled
# JavaScript, its two native modules, the detection model, and static builds of
# node/ffmpeg/ffprobe/go2rtc. Nothing is resolved from PATH, a repo checkout,
# or Homebrew at runtime — that was the whole point.
#
# Usage: build.sh [debug|release]   (default: release)
set -euo pipefail

MAC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-release}"
APP="$MAC/build/Nightjar.app"
CONTENTS="$APP/Contents"

echo "==> swift build ($CONFIG)"
swift build --package-path "$MAC" -c "$CONFIG"
BIN="$(swift build --package-path "$MAC" -c "$CONFIG" --show-bin-path)/Nightjar"
[ -x "$BIN" ] || { echo "build: no executable at $BIN" >&2; exit 1; }

echo "==> vendored runtime"
"$MAC/scripts/fetch-runtime.sh" "$MAC/vendor/bin"

echo "==> bundle layout"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources/bin"
cp "$BIN" "$CONTENTS/MacOS/Nightjar"
cp "$MAC/vendor/bin/node" "$MAC/vendor/bin/ffmpeg" \
   "$MAC/vendor/bin/ffprobe" "$MAC/vendor/bin/go2rtc" "$CONTENTS/Resources/bin/"

echo "==> node payload"
"$MAC/scripts/stage-node.sh" "$CONTENTS/Resources/node"

# LSUIElement is what makes this a menu bar app: no Dock icon, no window, and
# no app switcher entry. An NVR supervisor that stole a Dock slot and a Cmd-Tab
# position for a thing you interact with twice a month would be a nuisance.
cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>              <string>Nightjar</string>
  <key>CFBundleDisplayName</key>       <string>Nightjar</string>
  <key>CFBundleIdentifier</key>        <string>ca.nightjar.app</string>
  <key>CFBundleExecutable</key>        <string>Nightjar</string>
  <key>CFBundlePackageType</key>       <string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key>           <string>1</string>
  <key>LSMinimumSystemVersion</key>    <string>14.0</string>
  <key>LSUIElement</key>               <true/>
  <key>NSHighResolutionCapable</key>   <true/>
</dict>
</plist>
PLIST

# Ad-hoc signature. Not a substitute for Developer ID + notarization before
# this goes to anyone else, but without any signature at all macOS kills the
# child processes we spawn out of the bundle.
echo "==> codesign (ad-hoc)"
codesign --force --sign - --timestamp=none \
  "$CONTENTS/Resources/bin/node" "$CONTENTS/Resources/bin/ffmpeg" \
  "$CONTENTS/Resources/bin/ffprobe" "$CONTENTS/Resources/bin/go2rtc" 2>/dev/null
find "$CONTENTS/Resources/node" -name "*.node" -o -name "*.dylib" | while read -r lib; do
  codesign --force --sign - --timestamp=none "$lib" 2>/dev/null || true
done
codesign --force --sign - --timestamp=none "$APP"

codesign --verify --deep "$APP" && echo "    signature verifies"
echo "==> built $APP ($(du -sh "$APP" | cut -f1))"

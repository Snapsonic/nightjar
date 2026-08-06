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

# --- signing -----------------------------------------------------------------
# Default is ad-hoc: no certificate, no account, no team. That is enough for
# macOS to let the app spawn its own bundled binaries locally, and nothing
# more — Gatekeeper rejects it on any other machine.
#
# For a real signature, name the identity:
#   NIGHTJAR_SIGN_IDENTITY="Developer ID Application: … (TEAMID)" ./scripts/build.sh
SIGN_IDENTITY="${NIGHTJAR_SIGN_IDENTITY:--}"

if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "==> codesign (ad-hoc)"
  SIGN_ARGS=(--force --sign - --timestamp=none)
else
  echo "==> codesign ($SIGN_IDENTITY)"
  security find-identity -v -p codesigning | grep -qF "$SIGN_IDENTITY" || {
    echo "build: no such signing identity in the keychain:" >&2
    echo "  $SIGN_IDENTITY" >&2
    echo "Available:" >&2
    security find-identity -v -p codesigning | sed 's/^/  /' >&2
    exit 1
  }
  # --options runtime is what notarization requires; the entitlements beside it
  # are what keeps Node alive under it (V8 cannot JIT otherwise).
  # --timestamp contacts Apple's timestamp server: without it a signature stops
  # verifying once the certificate expires, which turns a working install into
  # a broken one on a date nobody is watching for.
  SIGN_ARGS=(--force --sign "$SIGN_IDENTITY" --options runtime --timestamp
             --entitlements "$MAC/Nightjar.entitlements")
fi

# Inside-out: a bundle's signature seals its contents, so anything signed after
# the outer bundle invalidates it. Nested executables first, then the app.
find "$CONTENTS/Resources/node" \( -name "*.node" -o -name "*.dylib" \) -print0 |
  while IFS= read -r -d '' lib; do
    codesign "${SIGN_ARGS[@]}" "$lib"
  done
codesign "${SIGN_ARGS[@]}" \
  "$CONTENTS/Resources/bin/node" "$CONTENTS/Resources/bin/ffmpeg" \
  "$CONTENTS/Resources/bin/ffprobe" "$CONTENTS/Resources/bin/go2rtc"
codesign "${SIGN_ARGS[@]}" "$APP"

codesign --verify --deep --strict "$APP" && echo "    signature verifies"
if [ "$SIGN_IDENTITY" != "-" ]; then
  # Gatekeeper still rejects a signed-but-unnotarized app, so this is expected
  # to fail until scripts/notarize.sh has run. Report it rather than hide it.
  spctl -a -vv "$APP" 2>&1 | sed 's/^/    /' || true
fi
echo "==> built $APP ($(du -sh "$APP" | cut -f1))"

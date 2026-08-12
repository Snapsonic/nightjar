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
REPO="$(cd "$MAC/../.." && pwd)"

# The version comes from the workspace package.json, which is the one place it
# was already declared. It used to be repeated in Info.plist and in the node's
# main.ts, and an appcast that disagrees with the running app is how an update
# loop starts: Sparkle offers a version the app already is, forever.
VERSION="$(python3 -c 'import json;print(json.load(open("'"$REPO"'/package.json"))["version"])')"
CONFIG="${1:-release}"
APP="$MAC/build/Nightjar.app"
CONTENTS="$APP/Contents"

# One architecture per build, not universal.
#
# A universal app would be one download for everyone, and that is what this
# did first — but macOS 26 is retiring Rosetta and raises a "Support Ending
# for Intel-based Apps" notice for any app that merely CONTAINS x86_64 code.
# The app runs natively on Apple Silicon either way, so the notice is
# inaccurate in effect and alarming in tone, and it would reach every user on
# current hardware to serve the few on old hardware.
#
#   NIGHTJAR_ARCHS="arm64"   (default) Apple Silicon
#   NIGHTJAR_ARCHS="x86_64"            Intel, no object detection
ARCH_LIST="${NIGHTJAR_ARCHS:-arm64}"
ARCH_FLAGS=()
for a in $ARCH_LIST; do ARCH_FLAGS+=(--arch "$a"); done
echo "==> swift build ($CONFIG, $ARCH_LIST)"
swift build --package-path "$MAC" -c "$CONFIG" "${ARCH_FLAGS[@]}"
BIN="$(swift build --package-path "$MAC" -c "$CONFIG" "${ARCH_FLAGS[@]}" --show-bin-path)/Nightjar"
[ -x "$BIN" ] || { echo "build: no executable at $BIN" >&2; exit 1; }

echo "==> vendored runtime"
"$MAC/scripts/fetch-runtime.sh" "$MAC/vendor/bin-$ARCH_LIST"

echo "==> bundle layout"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources/bin"
cp "$BIN" "$CONTENTS/MacOS/Nightjar"
cp "$MAC/vendor/bin-$ARCH_LIST"/{node,ffmpeg,ffprobe,go2rtc} "$CONTENTS/Resources/bin/"

echo "==> node payload"
NIGHTJAR_ARCHS="$ARCH_LIST" "$MAC/scripts/stage-node.sh" "$CONTENTS/Resources/node"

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
  <key>CFBundleShortVersionString</key><string>__VERSION__</string>
  <key>CFBundleVersion</key>           <string>1</string>
  <key>LSMinimumSystemVersion</key>    <string>12.0</string>
  <key>LSUIElement</key>               <true/>
  <key>NSHighResolutionCapable</key>   <true/>
</dict>
</plist>
PLIST
/usr/bin/sed -i '' "s|__VERSION__|$VERSION|" "$CONTENTS/Info.plist"

# --- updates -----------------------------------------------------------------
# Sparkle checks an EdDSA-signed appcast, so an update cannot be substituted
# even by someone who controls the feed host: the signature is verified against
# the public key below, whose private half lives only in the release machine's
# keychain.
#
# A build with no feed simply does not check — see Updater.start() — which is
# what a local build or a fork without its own key should do.
FEED_ARCH="$(echo "$ARCH_LIST" | tr ' ' '\n' | sort | tr '\n' '-' | sed 's/-$//')"
case "$FEED_ARCH" in *-*) FEED_ARCH="universal" ;; esac
FEED_URL="${NIGHTJAR_FEED_URL:-https://github.com/Snapsonic/nightjar/releases/latest/download/appcast-$FEED_ARCH.xml}"
ED_KEY="${NIGHTJAR_ED_KEY:-}"
if [ -n "$ED_KEY" ]; then
  /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $FEED_URL" "$CONTENTS/Info.plist" >/dev/null
  /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $ED_KEY" "$CONTENTS/Info.plist" >/dev/null
  # Checking daily rather than hourly: this is an appliance, and an update
  # prompt is an interruption to something recording continuously.
  /usr/libexec/PlistBuddy -c "Add :SUScheduledCheckInterval integer 86400" "$CONTENTS/Info.plist" >/dev/null
  /usr/libexec/PlistBuddy -c "Add :SUEnableAutomaticChecks bool true" "$CONTENTS/Info.plist" >/dev/null
  echo "    updates: $FEED_URL"
else
  echo "    no NIGHTJAR_ED_KEY — this build will not check for updates"
fi

# Sparkle ships as a framework and has to travel inside the bundle.
SPARKLE="$(find "$MAC/.build/artifacts/sparkle" -name "Sparkle.framework" -type d 2>/dev/null | head -1)"
if [ -n "$SPARKLE" ]; then
  mkdir -p "$CONTENTS/Frameworks"
  cp -R "$SPARKLE" "$CONTENTS/Frameworks/"
  # SwiftPM links Sparkle by @rpath but does not add the bundle's Frameworks
  # directory to the executable's run-path list, so the app aborted at launch
  # with "Library not loaded: @rpath/Sparkle.framework". Add it here, before
  # signing — a later install_name_tool would invalidate the signature.
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$CONTENTS/MacOS/Nightjar" 2>/dev/null || true
  echo "    embedded Sparkle $(defaults read "$CONTENTS/Frameworks/Sparkle.framework/Resources/Info" CFBundleShortVersionString 2>/dev/null || echo '?')"
else
  echo "build: Sparkle.framework not found — run swift build first" >&2; exit 1
fi

# --- cloud configuration -----------------------------------------------------
# Without these the node logs "cloud link disabled" and a fresh install can
# never pair, which makes the app look broken rather than unconfigured. Both
# values are publishable — the anon key is designed to ship in clients and is
# governed by row-level security, not by being secret.
#
# Injected from the environment rather than committed, so a fork builds against
# its own project by exporting two variables instead of editing a plist.
#
# The Google pair is NOT injected here. It is baked into the bundled JS by
# stage-node.sh, using the node's own bake-oauth script — the same path the
# Docker image uses, so both builds carry the credential the same way instead
# of drifting into two mechanisms for one decision.
for key in NIGHTJAR_SUPABASE_URL NIGHTJAR_SUPABASE_ANON_KEY; do
  value="${!key:-}"
  if [ -n "$value" ]; then
    /usr/libexec/PlistBuddy -c "Add :$key string $value" "$CONTENTS/Info.plist" >/dev/null
    echo "    baked $key"
  fi
done
if [ -z "${NIGHTJAR_SUPABASE_URL:-}" ]; then
  echo "    no NIGHTJAR_SUPABASE_URL — this build starts with cloud disabled"
fi
if [ -n "${NIGHTJAR_GOOGLE_CLIENT_SECRET:-}" ]; then
  # Not a warning about distribution — an official build is *supposed* to carry
  # this, or "Connect Drive" can never work for someone who never sees a shell.
  # The thing that actually matters is which client type it is.
  echo "    Drive fallback OAuth client baked in (see backup/default-oauth.ts)."
  echo "    This is only safe for a \"TVs and Limited Input devices\" client,"
  echo "    whose secret Google does not treat as confidential, and which grants"
  echo "    drive.file alone. Never bake a Web application client here."
fi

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
# Sparkle carries its own helpers and XPC services, each of which must be
# signed before the framework, and the framework before the app.
if [ -d "$CONTENTS/Frameworks/Sparkle.framework" ]; then
  find "$CONTENTS/Frameworks/Sparkle.framework" \
    \( -name "*.app" -o -name "*.xpc" -o -name "Autoupdate" -o -name "Updater" \) -print0 |
    while IFS= read -r -d '' helper; do
      codesign "${SIGN_ARGS[@]}" "$helper" 2>/dev/null || true
    done
  codesign "${SIGN_ARGS[@]}" "$CONTENTS/Frameworks/Sparkle.framework"
fi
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

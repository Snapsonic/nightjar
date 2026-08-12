#!/bin/bash
# Wrap build/Nightjar.app in a distributable disk image.
#
# Plain hdiutil rather than create-dmg or a background-image installer: this
# needs to build on a machine with nothing installed, and the whole point of
# the app is to stop requiring tools nobody has. A window with an arrow
# pointing at /Applications can come later if it ever earns its keep.
#
# Usage: package-dmg.sh [path-to-.app]
set -euo pipefail

MAC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-$MAC/build/Nightjar.app}"
[ -d "$APP" ] || { echo "package-dmg: no app at $APP — run scripts/build.sh first" >&2; exit 1; }

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")"
# Named by architecture: the two builds are not interchangeable, and one
# overwriting the other silently would be very easy to miss.
ARCH="$(lipo -archs "$APP/Contents/MacOS/Nightjar")"
# "x86_64-arm64" is an awkward filename for the thing everyone calls universal.
case "$ARCH" in *" "*) ARCH="universal" ;; esac
DMG="$MAC/build/Nightjar-$VERSION-$ARCH.dmg"
STAGE="$MAC/build/dmg-stage"

echo "==> staging"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
# -R preserves the signature; a plain cp -r would break it on the nested
# binaries and the image would ship an app that fails its own verification.
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

echo "==> hdiutil"
hdiutil create \
  -volname "Nightjar" \
  -srcfolder "$STAGE" \
  -ov -format UDZO \
  "$DMG" >/dev/null

rm -rf "$STAGE"

# Sign the image itself, not just the app inside it.
#
# Gatekeeper's decision that matters is made on the app after it is dragged
# out, and that passes either way. But an unsigned image is assessed as
# "rejected — no usable signature" in its own right, which is what anyone
# checking the download before opening it will see, and it leaves the image
# free to be modified after notarization without detection.
#
# Uses the same identity the app was signed with, so there is nothing extra to
# configure; skipped for ad-hoc builds, where it would add nothing.
APP_IDENTITY="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=\(Developer ID Application:.*\)$/\1/p' | head -1)"
if [ -n "$APP_IDENTITY" ]; then
  echo "==> codesign the image ($APP_IDENTITY)"
  codesign --force --sign "$APP_IDENTITY" --timestamp "$DMG"
fi

# Verify what actually landed in the image, not what we think we put there.
MOUNT="$(mktemp -d)"
hdiutil attach "$DMG" -mountpoint "$MOUNT" -nobrowse -quiet
if codesign --verify --deep "$MOUNT/Nightjar.app" 2>/dev/null; then
  echo "    signature survived the round trip"
else
  echo "package-dmg: signature broken inside the image" >&2
  hdiutil detach "$MOUNT" -quiet; exit 1
fi
hdiutil detach "$MOUNT" -quiet
rmdir "$MOUNT" 2>/dev/null || true

echo "==> $DMG ($(du -h "$DMG" | cut -f1))"

# The app is ad-hoc signed, so Gatekeeper on any other Mac will refuse it with
# "Apple could not verify Nightjar is free of malware". That is not a flaw in
# the image — it is the missing Developer ID signature and notarization. Say so
# here rather than letting it be discovered by whoever opens the DMG.
# Captured rather than piped into grep -q, which took two goes to get right.
# `codesign -dv` prints no Authority lines at all (needs -dvv), and piping into
# `grep -q` then breaks it a second way: grep exits on the first match, codesign
# dies with EPIPE, and `set -o pipefail` reports the pipeline as failed — so a
# correctly signed build was reported as ad-hoc, which is exactly backwards.
AUTHORITY="$(codesign -dvv "$APP" 2>&1 || true)"
case "$AUTHORITY" in
  *"Authority=Developer ID"*) ;;
  *)
    echo
    echo "    NOTE: ad-hoc signed. This image is fine for your own machines, but"
    echo "    Gatekeeper will block it on anyone else's until the app is signed"
    echo "    with a Developer ID certificate and notarized."
    ;;
esac

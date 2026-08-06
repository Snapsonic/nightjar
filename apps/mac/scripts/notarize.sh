#!/bin/bash
# Notarize and staple the disk image.
#
# Signing and notarizing are different things and both are required. A signed
# app tells macOS who built it; notarizing is Apple scanning that build and
# recording a verdict. Without the second one Gatekeeper still refuses the app
# on a machine that did not build it — the error is identical to an unsigned
# app, which is why this step is easy to think you have already done.
#
# Stapling then writes the verdict into the image itself, so it opens on a Mac
# with no network. Skip it and the first launch depends on Apple being
# reachable, which is exactly when you least want a surprise.
#
# Credentials — set up once, stored in the keychain, never in this repo:
#
#   xcrun notarytool store-credentials nightjar \
#     --apple-id xlags@mac.com \
#     --team-id 3BHK898WF3 \
#     --password <app-specific-password>
#
# The password is NOT the Apple ID password: generate an app-specific one at
# appleid.apple.com → Sign-In and Security → App-Specific Passwords.
#
# Usage: notarize.sh [path-to-.dmg]
set -euo pipefail

MAC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE="${NIGHTJAR_NOTARY_PROFILE:-nightjar}"

DMG="${1:-}"
if [ -z "$DMG" ]; then
  DMG="$(ls -t "$MAC"/build/Nightjar-*.dmg 2>/dev/null | head -1)"
fi
[ -f "$DMG" ] || { echo "notarize: no disk image — run scripts/package-dmg.sh first" >&2; exit 1; }

# Notarization rejects ad-hoc signatures, and it does so after the upload and
# the wait. Catch it in a second here instead.
# Captured, not piped into grep -q: with `set -o pipefail`, grep exiting early
# makes codesign die with EPIPE and the whole pipeline report failure.
if ! { codesign -dvv "$DMG" 2>&1 || true; } | grep -q "Authority=Developer ID Application"; then
  inner="$(mktemp -d)"
  hdiutil attach "$DMG" -mountpoint "$inner" -nobrowse -quiet
  authority="$(codesign -dvv "$inner/Nightjar.app" 2>&1 | grep -m1 "Authority=" || true)"
  hdiutil detach "$inner" -quiet; rmdir "$inner" 2>/dev/null || true
  case "$authority" in
    *"Developer ID Application"*) ;;
    *)
      echo "notarize: the app inside this image is not Developer ID signed." >&2
      echo "  found: ${authority:-no signing authority (ad-hoc)}" >&2
      echo "  rebuild with NIGHTJAR_SIGN_IDENTITY set — see scripts/build.sh" >&2
      exit 1
      ;;
  esac
fi

echo "==> submitting $(basename "$DMG") ($(du -h "$DMG" | cut -f1))"
if ! xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait; then
  echo >&2
  echo "notarize: submission failed. If this is a credentials error, create the" >&2
  echo "profile first (see the header of this script). For a rejection, the log" >&2
  echo "says exactly which binary failed:" >&2
  echo "  xcrun notarytool log <submission-id> --keychain-profile $PROFILE" >&2
  exit 1
fi

echo "==> stapling"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

echo "==> Gatekeeper verdict"
mount="$(mktemp -d)"
hdiutil attach "$DMG" -mountpoint "$mount" -nobrowse -quiet
spctl -a -vv "$mount/Nightjar.app" 2>&1 | sed 's/^/    /' || true
hdiutil detach "$mount" -quiet
rmdir "$mount" 2>/dev/null || true

echo "==> $DMG is notarized and stapled"

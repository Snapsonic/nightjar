#!/bin/bash
# Sign a built disk image for Sparkle and produce the appcast that advertises
# it, ready to attach to a GitHub release.
#
# Sparkle verifies an EdDSA signature over the update itself, checked against
# the public key baked into the installed app. That is what makes the feed host
# untrusted: even someone who can replace files on GitHub cannot ship code to
# an installed Nightjar without the private key, which lives only in this
# machine's keychain and never in this repo.
#
# Usage:
#   scripts/release.sh                    # every built image
#   scripts/release.sh build/Nightjar-0.1.0-arm64.dmg
#
# Then attach the .dmg files AND the appcast-*.xml files to a GitHub release
# tagged for this version. The feed URL baked into the app points at
#   /releases/latest/download/appcast-<arch>.xml
# so "latest" must be the release carrying them.
set -euo pipefail

MAC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$MAC/../.." && pwd)"
VERSION="$(python3 -c "import json;print(json.load(open('$REPO/package.json'))['version'])")"
OUT="$MAC/build"

SIGN_TOOL="$(find "$MAC/.build/artifacts/sparkle" -name "sign_update" -type f 2>/dev/null | head -1)"
[ -x "$SIGN_TOOL" ] || {
  echo "release: sign_update not found — run 'swift build' so Sparkle is fetched" >&2
  exit 1
}

images=("$@")
if [ ${#images[@]} -eq 0 ]; then
  # shellcheck disable=SC2207
  images=($(ls "$OUT"/Nightjar-"$VERSION"-*.dmg 2>/dev/null || true))
fi
[ ${#images[@]} -gt 0 ] || { echo "release: no images for $VERSION in $OUT" >&2; exit 1; }

# GitHub serves release assets from a stable "latest" path, which is what makes
# this work without any server of our own.
BASE="${NIGHTJAR_RELEASE_BASE:-https://github.com/Snapsonic/nightjar/releases/download/v$VERSION}"
NOTES="${NIGHTJAR_RELEASE_NOTES:-https://github.com/Snapsonic/nightjar/releases/tag/v$VERSION}"
# Matches LSMinimumSystemVersion; Sparkle refuses to offer an update a machine
# cannot run, which is the difference between skipping an update and bricking
# an install.
MIN_OS="12.0"

for image in "${images[@]}"; do
  [ -f "$image" ] || { echo "release: no such image: $image" >&2; exit 1; }
  name="$(basename "$image")"
  # Nightjar-<version>-<arch>.dmg
  arch="${name#Nightjar-"$VERSION"-}"; arch="${arch%.dmg}"

  # sign_update prints the enclosure attributes it owns — both the signature
  # AND the length. Adding our own length produced a duplicate attribute, which
  # is not merely untidy: it makes the XML invalid, and Sparkle would have
  # rejected the feed rather than offering the update.
  attrs="$("$SIGN_TOOL" "$image")"
  pubdate="$(date -u "+%a, %d %b %Y %H:%M:%S +0000")"

  appcast="$OUT/appcast-$arch.xml"
  cat > "$appcast" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Nightjar ($arch)</title>
    <link>$BASE/appcast-$arch.xml</link>
    <description>Updates for Nightjar on macOS ($arch).</description>
    <language>en</language>
    <item>
      <title>Version $VERSION</title>
      <link>$NOTES</link>
      <sparkle:version>$VERSION</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <pubDate>$pubdate</pubDate>
      <enclosure url="$BASE/$name" type="application/octet-stream" $attrs />
    </item>
  </channel>
</rss>
XML
  echo "  $name -> $(basename "$appcast")"
done

echo
echo "release: attach these to the v$VERSION GitHub release, and make it 'latest':"
for image in "${images[@]}"; do echo "  $(basename "$image")"; done
ls "$OUT"/appcast-*.xml 2>/dev/null | while read -r a; do echo "  $(basename "$a")"; done

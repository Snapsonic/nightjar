#!/bin/bash
# Download the third-party binaries the packaged app runs, and verify each one
# against a pinned sha256.
#
# None of these can be copied out of Homebrew. `node` and `ffmpeg` there link
# against dylibs under /opt/homebrew/opt, so a copied binary dies on any
# machine that does not have the same brew formulae installed — which is every
# machine we would be distributing to. These are self-contained builds instead:
# only /usr/lib and /System/Library.
#
# The hashes are the point of this script. Two of these come from sources that
# publish no signature, so the pin IS the trust: if an upstream file is ever
# swapped, the build stops here rather than shipping it.
#
# Usage: fetch-runtime.sh [dest-dir]   (default: apps/mac/vendor/bin)
set -euo pipefail

MAC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${1:-$MAC/vendor/bin}"
CACHE="$MAC/vendor/cache"
mkdir -p "$DEST" "$CACHE"

NODE_VERSION="24.9.0"
FFMPEG_VERSION="7.1.1"
GO2RTC_VERSION="1.9.14"

# sha256 of the downloaded artifact (archive where the source ships one, bare
# binary otherwise).
NODE_SHA="961024296c2a8e60daed0784f8b61e0fab5c51d197502a92eff052c72b53209b"
FFMPEG_SHA="011221d75eae36943b5a6a28f70e25928cfb5602fe616d06da0a3b9b55ff6b75"
FFPROBE_SHA="ae77d6751f4db81098a11dcc966a8d098925411430169475c8f8a7bfad76188b"
GO2RTC_SHA="6e5039d56d652d2d325cb3ce3f7cc20248a34db42fe8abf9bb13488494ac023e"

fetch() { # url, cached filename
  local url="$1" file="$CACHE/$2"
  [ -f "$file" ] && { echo "$file"; return; }
  curl -fsSL --retry 3 --max-time 600 -o "$file.part" "$url" || {
    rm -f "$file.part"; echo "fetch-runtime: download failed: $url" >&2; exit 1; }
  mv "$file.part" "$file"
  echo "$file"
}

verify() { # path, expected sha, label
  local got
  got="$(shasum -a 256 "$1" | cut -d' ' -f1)"
  if [ "$got" != "$2" ]; then
    echo "fetch-runtime: $3 sha256 mismatch" >&2
    echo "  expected $2" >&2
    echo "  got      $got" >&2
    echo "  Upstream changed. Verify the new file deliberately before repinning." >&2
    exit 1
  fi
  echo "  $3: verified"
}

echo "fetch-runtime: staging into $DEST"

# --- node --------------------------------------------------------------------
# Official nodejs.org build; sha256 is the one published in that release's
# SHASUMS256.txt. Only bin/node is kept — npm and the headers are ~60MB of
# things a packaged app never invokes.
tarball="$(fetch "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-darwin-arm64.tar.gz" "node-$NODE_VERSION.tar.gz")"
verify "$tarball" "$NODE_SHA" "node $NODE_VERSION"
tar -xzf "$tarball" -C "$CACHE" "node-v$NODE_VERSION-darwin-arm64/bin/node"
cp "$CACHE/node-v$NODE_VERSION-darwin-arm64/bin/node" "$DEST/node"

# --- ffmpeg + ffprobe --------------------------------------------------------
# Static arm64 builds. The pair is kept at one version deliberately: the node
# probes a camera with ffprobe and then records it with ffmpeg, and a mismatch
# between the two shows up as a stream that probes fine and records nothing.
ff="$(fetch "https://www.osxexperts.net/ffmpeg711arm.zip" "ffmpeg-$FFMPEG_VERSION.zip")"
fp="$(fetch "https://www.osxexperts.net/ffprobe711arm.zip" "ffprobe-$FFMPEG_VERSION.zip")"
rm -rf "$CACHE/ff"; mkdir -p "$CACHE/ff"
unzip -oq "$ff" -d "$CACHE/ff"; unzip -oq "$fp" -d "$CACHE/ff"
verify "$CACHE/ff/ffmpeg" "$FFMPEG_SHA" "ffmpeg $FFMPEG_VERSION"
verify "$CACHE/ff/ffprobe" "$FFPROBE_SHA" "ffprobe $FFMPEG_VERSION"
cp "$CACHE/ff/ffmpeg" "$CACHE/ff/ffprobe" "$DEST/"

# --- go2rtc ------------------------------------------------------------------
# Upstream release. This hashes identically to the binary already running on
# the deployment, which is how we know that one is unmodified upstream too.
g2="$(fetch "https://github.com/AlexxIT/go2rtc/releases/download/v$GO2RTC_VERSION/go2rtc_mac_arm64.zip" "go2rtc-$GO2RTC_VERSION.zip")"
rm -rf "$CACHE/g2"; mkdir -p "$CACHE/g2"
unzip -oq "$g2" -d "$CACHE/g2"
verify "$CACHE/g2/go2rtc" "$GO2RTC_SHA" "go2rtc $GO2RTC_VERSION"
cp "$CACHE/g2/go2rtc" "$DEST/"

chmod +x "$DEST"/node "$DEST"/ffmpeg "$DEST"/ffprobe "$DEST"/go2rtc

# A binary that links anything outside the OS will not survive being moved to
# another Mac, which is the whole failure this script exists to avoid. Catch it
# here rather than in a crash report from someone else's machine.
for b in node ffmpeg ffprobe go2rtc; do
  if otool -L "$DEST/$b" | tail -n +2 | grep -qvE "/usr/lib/|/System/Library/"; then
    echo "fetch-runtime: $b links a non-system library — not relocatable:" >&2
    otool -L "$DEST/$b" | tail -n +2 | grep -vE "/usr/lib/|/System/Library/" >&2
    exit 1
  fi
done

echo "fetch-runtime: $(du -sh "$DEST" | cut -f1) in $DEST (all relocatable)"

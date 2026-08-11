#!/bin/bash
# Download the third-party binaries the packaged app runs, verifying each
# against the sha256 pinned in runtime.json.
#
# What to fetch and what it must hash to lives in runtime.json, not in this
# script: that is the dependency manifest, and a change to a pin should be a
# reviewable one-line diff rather than an edit buried in shell. This file is
# only the mechanism.
#
# See runtime.json for why these are pinned artifacts rather than package
# dependencies, and why Homebrew's copies cannot be used.
#
# Usage: fetch-runtime.sh [dest-dir]   (default: apps/mac/vendor/bin)
set -euo pipefail

MAC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${1:-$MAC/vendor/bin}"
CACHE="$MAC/vendor/cache"
MANIFEST="$MAC/runtime.json"

[ -f "$MANIFEST" ] || { echo "fetch-runtime: missing $MANIFEST" >&2; exit 1; }
mkdir -p "$DEST" "$CACHE"

echo "fetch-runtime: staging into $DEST"

# Emit one tab-separated line per binary so the shell never parses JSON itself.
python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
for b in m["binaries"]:
    print("\t".join([b["name"], b["version"], b["url"], b["sha256"],
                     b["archive"], b["extract"], b.get("hashes", "archive")]))
' "$MANIFEST" | while IFS=$'\t' read -r name version url sha256 archive extract hashes; do

  cached="$CACHE/$name-$version.$archive"
  if [ ! -f "$cached" ]; then
    curl -fsSL --retry 3 --max-time 600 -o "$cached.part" "$url" || {
      rm -f "$cached.part"
      echo "fetch-runtime: download failed: $url" >&2
      exit 1
    }
    mv "$cached.part" "$cached"
  fi

  work="$CACHE/work-$name"
  rm -rf "$work"; mkdir -p "$work"
  case "$archive" in
    tar.gz) tar -xzf "$cached" -C "$work" "$extract" ;;
    zip)    unzip -oq "$cached" -d "$work" ;;
    raw)    cp "$cached" "$work/$extract" ;;
    *)      echo "fetch-runtime: unknown archive type $archive" >&2; exit 1 ;;
  esac

  # Some sources publish a hash of the archive, others only ever of the binary
  # inside it (and repack the archive), so the manifest says which one the pin
  # describes.
  case "$hashes" in
    archive)   subject="$cached" ;;
    extracted) subject="$work/$extract" ;;
    *)         echo "fetch-runtime: unknown hashes mode $hashes" >&2; exit 1 ;;
  esac

  got="$(shasum -a 256 "$subject" | cut -d' ' -f1)"
  if [ "$got" != "$sha256" ]; then
    echo "fetch-runtime: $name $version sha256 mismatch" >&2
    echo "  subject  $subject" >&2
    echo "  expected $sha256" >&2
    echo "  got      $got" >&2
    echo "  Upstream changed. Verify the new file deliberately before repinning." >&2
    exit 1
  fi

  cp "$work/$extract" "$DEST/$name"
  chmod +x "$DEST/$name"
  echo "  $name $version: verified"
done

# A binary that links anything outside the OS will not survive being moved to
# another Mac, which is the whole failure this script exists to avoid. Catch it
# here rather than in a crash report from someone else's machine.
for binary in "$DEST"/*; do
  [ -f "$binary" ] || continue
  if otool -L "$binary" | tail -n +2 | grep -qvE "/usr/lib/|/System/Library/"; then
    echo "fetch-runtime: $(basename "$binary") links a non-system library — not relocatable:" >&2
    otool -L "$binary" | tail -n +2 | grep -vE "/usr/lib/|/System/Library/" >&2
    exit 1
  fi
done

echo "fetch-runtime: $(du -sh "$DEST" | cut -f1) in $DEST (all relocatable)"

#!/bin/bash
# Download the third-party binaries the packaged app runs, verifying each
# against the sha256 pinned in runtime.json.
#
# NIGHTJAR_ARCHS selects which architectures to stage (default: this machine's).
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
# Which slices to fetch. Defaults to this machine's own architecture.
WANT_ARCHS="${NIGHTJAR_ARCHS:-$(uname -m)}"

[ -f "$MANIFEST" ] || { echo "fetch-runtime: missing $MANIFEST" >&2; exit 1; }
mkdir -p "$DEST" "$CACHE"

echo "fetch-runtime: staging into $DEST"

# One tab-separated line per (binary, architecture) so the shell never parses
# JSON itself.
python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
for b in m["binaries"]:
    for arch, v in b["variants"].items():
        print("\t".join([b["name"], arch, v["url"], v["sha256"],
                         b["archive"], v["extract"], b.get("hashes", "archive")]))
'  "$MANIFEST" | while IFS=$'\t' read -r name arch url sha256 archive extract hashes; do

  case " $WANT_ARCHS " in *" $arch "*) ;; *) continue ;; esac

  cached="$CACHE/$name-$arch.$archive"
  if [ ! -f "$cached" ]; then
    curl -fsSL --retry 3 --max-time 900 -o "$cached.part" "$url" || {
      rm -f "$cached.part"
      echo "fetch-runtime: download failed: $url" >&2
      exit 1
    }
    mv "$cached.part" "$cached"
  fi

  work="$CACHE/work-$name-$arch"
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
    echo "fetch-runtime: $name ($arch) sha256 mismatch" >&2
    echo "  subject  $subject" >&2
    echo "  expected $sha256" >&2
    echo "  got      $got" >&2
    echo "  Upstream changed. Verify the new file deliberately before repinning." >&2
    exit 1
  fi

  # A slice that is not the architecture it claims would produce a universal
  # binary missing that arch — which fails only on the machine that needs it.
  actual="$(lipo -archs "$work/$extract" 2>/dev/null || echo unknown)"
  case " $actual " in
    *" $arch "*) ;;
    *) echo "fetch-runtime: $name claims $arch but is '$actual'" >&2; exit 1 ;;
  esac

  mkdir -p "$CACHE/slices"
  cp "$work/$extract" "$CACHE/slices/$name.$arch"
  echo "  $name ($arch): verified"
done

# --- combine ------------------------------------------------------------------
# Usually one architecture, so this is a copy. It still goes through lipo so
# that asking for both produces a universal binary without a second code path —
# see build.sh for why both is not the default.
echo "fetch-runtime: assembling"
python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
for b in m["binaries"]:
    print(b["name"])
' "$MANIFEST" | while read -r name; do
  slices=""
  for arch in $WANT_ARCHS; do
    s="$CACHE/slices/$name.$arch"
    [ -f "$s" ] && slices="$slices $s"
  done
  [ -n "$slices" ] || { echo "fetch-runtime: no slices for $name" >&2; exit 1; }
  # shellcheck disable=SC2086
  lipo -create $slices -output "$DEST/$name"
  chmod +x "$DEST/$name"
  echo "  $name: $(lipo -archs "$DEST/$name")"
done

# A binary that links anything outside the OS will not survive being moved to
# another Mac, which is the whole failure this script exists to avoid. Catch it
# here rather than in a crash report from someone else's machine.
for binary in "$DEST"/*; do
  [ -f "$binary" ] || continue
  # Only tab-indented lines are dependencies. On a universal binary otool also
  # prints a "<path> (architecture arm64):" header per slice, and treating
  # those as libraries made a correct binary look unrelocatable.
  bad="$(otool -L "$binary" | grep $'^\t' | grep -vE "/usr/lib/|/System/Library/" || true)"
  if [ -n "$bad" ]; then
    echo "fetch-runtime: $(basename "$binary") links a non-system library — not relocatable:" >&2
    echo "$bad" >&2
    exit 1
  fi
done

echo "fetch-runtime: $(du -sh "$DEST" | cut -f1) in $DEST ($WANT_ARCHS, all relocatable)"

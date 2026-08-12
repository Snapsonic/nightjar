#!/bin/bash
# Stage the Nightjar node as a self-contained payload — no pnpm, no tsx, no
# repo checkout at runtime.
#
# The installed node today is `pnpm --filter @nightjar/node start`, which is
# `tsx src/main.ts` inside a workspace. That is three dependencies a normal
# user has no reason to have, so the payload replaces all of it: the
# TypeScript is bundled ahead of time, and the only things left on disk are
# plain .js plus the two packages that cannot be bundled because they are
# native code.
#
# Usage: stage-node.sh <output-dir>
set -euo pipefail

OUT="${1:?usage: stage-node.sh <output-dir>}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
MAC_CACHE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/vendor/cache"
mkdir -p "$MAC_CACHE"

ESBUILD="$(find "$REPO/node_modules/.pnpm" -path "*@esbuild/darwin-arm64*/bin/esbuild" -type f 2>/dev/null | head -1)"
[ -x "$ESBUILD" ] || { echo "stage-node: esbuild not found — run pnpm install" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT/models" "$OUT/node_modules"

# --- 1. bundle the TypeScript ------------------------------------------------
# Two entry points, emitted flat and side by side: main.js and the detection
# worker it spawns. They must land in the same directory because the worker is
# resolved relative to its parent module (see detect/worker.ts).
#
# The native packages stay external — esbuild cannot inline a .node addon, and
# rewriting their loader paths would break the way each finds its own binary.
#
# The output has to be ESM, because the node's own source uses import.meta.url
# to locate both the worker and the model. But fastify and avvio are still
# CommonJS and call require() at runtime, and esbuild's ESM output replaces
# require with a stub that throws. The banner hands those modules a real one:
# esbuild's stub defers to a global `require` when it finds one.
BANNER='import{createRequire as __nj_cr}from"node:module";import{fileURLToPath as __nj_f}from"node:url";import{dirname as __nj_d}from"node:path";const require=__nj_cr(import.meta.url);const __filename=__nj_f(import.meta.url);const __dirname=__nj_d(__filename);'

# The fallback Google OAuth client for Drive backup is baked the same way the
# Docker image bakes it — by running the node's own bake-oauth script — rather
# than through a second Mac-only mechanism. One decision, one implementation.
#
# This rewrites a tracked source file, so it is restored unconditionally: a
# failed build must not leave credentials sitting in the working tree.
#
# Nest is deliberately not involved. Its credentials are per-node, entered in
# the UI and stored in config.json, because Google's Device Access programme
# makes every user register their own project.
OAUTH_SRC="$REPO/apps/node/src/backup/default-oauth.ts"
if [ -n "${NIGHTJAR_GOOGLE_CLIENT_ID:-}" ] && [ -n "${NIGHTJAR_GOOGLE_CLIENT_SECRET:-}" ]; then
  cp "$OAUTH_SRC" "$OAUTH_SRC.orig"
  trap 'mv -f "$OAUTH_SRC.orig" "$OAUTH_SRC" 2>/dev/null || true' EXIT
  (cd "$REPO" && node apps/node/scripts/bake-oauth.mjs) | sed 's/^/  /'
fi

for entry in "src/main.ts:main.js" "src/detect/inference-worker.ts:inference-worker.js"; do
  "$ESBUILD" "$REPO/apps/node/${entry%%:*}" \
    --bundle --platform=node --target=node24 --format=esm \
    --external:better-sqlite3 --external:onnxruntime-node \
    --banner:js="$BANNER" \
    --outfile="$OUT/${entry##*:}" --log-level=warning
done

# Credentials are in the bundled JS now; put the source back immediately rather
# than relying only on the exit trap.
if [ -f "$OAUTH_SRC.orig" ]; then
  mv -f "$OAUTH_SRC.orig" "$OAUTH_SRC"
  trap - EXIT
fi

# Declare the module type. Without this, Node has nothing next to main.js
# telling it the file is ESM, so it tries CommonJS, fails, reparses as a module
# and warns — and to find that out it walks up the directory tree looking for a
# package.json, straight out of the bundle. On the build machine it lands on
# the repo's own package.json, which is exactly the dependency on a source
# checkout this payload exists to remove.
cat > "$OUT/package.json" <<'JSON'
{
  "name": "nightjar-node-payload",
  "private": true,
  "type": "module"
}
JSON

# --- 2. native packages ------------------------------------------------------
# Walk the pnpm store graph and flatten the transitive closure of the two
# native packages into one plain node_modules.
#
# A store entry (.pnpm/<name>@<ver>/node_modules/) holds the real package plus
# a symlink per *direct* dependency, each pointing at that dependency's own
# store entry. Copying one entry is therefore not enough — better-sqlite3
# needs `bindings`, which needs `file-uri-to-path`, which lives two entries
# away. Follow the symlinks instead of guessing at version directory names.
python3 - "$REPO/node_modules/.pnpm" "$OUT/node_modules" better-sqlite3 onnxruntime-node <<'PY'
import os, shutil, sys

store, out, roots = sys.argv[1], sys.argv[2], sys.argv[3:]

def entry_for(name):
    """The store node_modules/ directory that owns `name`."""
    for d in sorted(os.listdir(store)):
        # scoped packages are stored as `@scope+name@version`
        flat = name.replace("/", "+")
        if d.startswith(flat + "@") and os.path.isdir(os.path.join(store, d, "node_modules", name)):
            return os.path.join(store, d, "node_modules")
    return None

seen, queue = set(), list(roots)
while queue:
    name = queue.pop()
    if name in seen:
        continue
    seen.add(name)
    nm = entry_for(name)
    if nm is None:
        sys.exit(f"stage-node: {name} not found in the pnpm store — run pnpm install")
    dest = os.path.join(out, name)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    shutil.copytree(os.path.join(nm, name), dest, symlinks=False, dirs_exist_ok=True)
    # siblings of the package in its store entry are exactly its direct deps
    for sib in os.listdir(nm):
        p = os.path.join(nm, sib)
        if sib.startswith("@") and os.path.isdir(p):
            queue += [f"{sib}/{s}" for s in os.listdir(p)]
        elif os.path.islink(p):
            queue.append(sib)
print("stage-node: staged packages —", ", ".join(sorted(seen)))
PY

# onnxruntime ships prebuilt binaries for every platform it supports; three
# quarters of the payload would otherwise be Windows and Linux libraries that
# can never load here.
#
# Only darwin/arm64 exists: onnxruntime-node dropped macOS Intel after 1.23,
# and this project is on 1.27. So an Intel Mac gets everything except object
# detection — the node already degrades to leaving events as "motion" when the
# worker cannot start, and DetectWorker says so explicitly rather than failing
# quietly. Restoring detection on Intel would mean pinning the whole project
# back to 1.23, which is a real cost to the machine actually doing the work.
ORT_BIN="$OUT/node_modules/onnxruntime-node/bin/napi-v6"
[ -d "$ORT_BIN" ] && find "$ORT_BIN" -maxdepth 1 -mindepth 1 ! -name darwin -exec rm -rf {} +

# better-sqlite3 is a different story: it builds from source, so the missing
# Intel slice can simply be built. Without this the app would not open its
# database at all on an Intel Mac, which is not a degraded feature — it is a
# node that cannot record.
BS3_DIR="$OUT/node_modules/better-sqlite3"
BS3_NODE="$BS3_DIR/build/Release/better_sqlite3.node"
WANT_ARCHS="${NIGHTJAR_ARCHS:-$(uname -m)}"
case " $WANT_ARCHS " in *" x86_64 "*) NEED_X64=1 ;; *) NEED_X64=0 ;; esac
if [ "$NEED_X64" = 1 ] && [ -f "$BS3_NODE" ] && ! lipo -archs "$BS3_NODE" | grep -q x86_64; then
  echo "  cross-compiling better-sqlite3 for x86_64"
  XBUILD="$MAC_CACHE/bs3-x64"
  rm -rf "$XBUILD"; mkdir -p "$XBUILD"
  src="$(find "$REPO/node_modules/.pnpm" -maxdepth 1 -name "better-sqlite3@*" -type d | head -1)/node_modules/better-sqlite3"
  cp -RL "$src" "$XBUILD/better-sqlite3"
  (cd "$XBUILD/better-sqlite3" &&
    npx --yes node-gyp@11 rebuild --arch=x64 --target_arch=x64 \
      --target="$(node -p 'process.versions.node')" >/dev/null 2>&1) || {
    echo "stage-node: could not cross-compile better-sqlite3 for x86_64" >&2; exit 1; }
  lipo -create "$BS3_NODE" "$XBUILD/better-sqlite3/build/Release/better_sqlite3.node" \
    -output "$BS3_NODE.universal"
  mv "$BS3_NODE.universal" "$BS3_NODE"
  echo "  better-sqlite3: $(lipo -archs "$BS3_NODE")"
fi

# The two dylibs are byte-identical; the copy above turned one hard link into
# 38MB of duplicate.
ORT_LIB="$ORT_BIN/darwin/arm64"
if [ -f "$ORT_LIB/libonnxruntime.1.dylib" ] && [ -f "$ORT_LIB/libonnxruntime.1.27.0.dylib" ]; then
  if cmp -s "$ORT_LIB/libonnxruntime.1.dylib" "$ORT_LIB/libonnxruntime.1.27.0.dylib"; then
    ln -f "$ORT_LIB/libonnxruntime.1.dylib" "$ORT_LIB/libonnxruntime.1.27.0.dylib"
  fi
fi

# better-sqlite3 builds from source into build/Release; everything it needed to
# do that (9.5MB of amalgamated SQLite source, node-gyp intermediates) is dead
# weight once the addon exists.
BS3="$OUT/node_modules/better-sqlite3"
rm -rf "$BS3/deps" "$BS3/src" "$BS3/build/Release/obj" "$BS3/build/Release/obj.target" \
       "$BS3/build/deps" "$BS3/build/Makefile" "$BS3/prebuilds"
rm -rf "$OUT/node_modules/prebuild-install"

# --- 3. the detection model --------------------------------------------------
# Gitignored and 35MB, so it is fetched rather than committed; a build machine
# that has never run the node will not have it.
# --- 4. the local UI --------------------------------------------------------
# The dashboard the node serves on :8080. Without it the API answers and every
# page 404s, which reads as a broken install rather than a missing directory.
cp -R "$REPO/apps/node/ui" "$OUT/ui"

MODEL="$REPO/apps/node/models/yolox_s.onnx"
[ -f "$MODEL" ] || { echo "stage-node: missing $MODEL — run pnpm --filter @nightjar/node fetch-model" >&2; exit 1; }
cp "$MODEL" "$OUT/models/"

echo "stage-node: staged $(du -sh "$OUT" | cut -f1) in $OUT"

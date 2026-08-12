# Nightjar for macOS

A menu bar app that runs a Nightjar node. It exists to remove the install
instructions: today a node needs a git checkout, pnpm, tsx, a go2rtc binary,
Homebrew's ffmpeg on `PATH`, and two hand-written launchd plists. The app needs
none of them — every executable and path resolves inside the bundle.

## Build

```sh
./scripts/build.sh          # → build/Nightjar.app
```

That runs three steps, each usable on its own:

| script | what it does |
| --- | --- |
| `fetch-runtime.sh` | downloads `node`, `ffmpeg`, `ffprobe`, `go2rtc` per `runtime.json` and verifies each sha256 |
| `stage-node.sh` | bundles `apps/node` to plain JS and stages its native modules + the detection model |
| `build.sh` | `swift build`, assembles the `.app`, ad-hoc signs it |

Downloads are cached in `vendor/` (gitignored, ~225MB per architecture), so only the first build
pays for them.

## Why these binaries are downloaded rather than copied

Homebrew's `node` and `ffmpeg` link against dylibs under `/opt/homebrew/opt`.
Copied into a bundle they run fine on the machine that built them and fail on
every other one. The vendored builds link nothing outside `/usr/lib` and
`/System/Library`, and `fetch-runtime.sh` fails the build if that ever stops
being true.

Two of the three sources publish no signature, so the sha256 pins are the trust
boundary: if an upstream file is swapped, the build stops rather than shipping
it. Repinning is meant to be a deliberate act.

The pins live in **`runtime.json`** — url, version, sha256, what to extract —
so changing what the app ships is a reviewable one-line diff rather than an
edit buried in shell. `fetch-runtime.sh` is only the mechanism that reads it.

These cannot be ordinary package dependencies. SwiftPM's `binaryTarget` accepts
only XCFrameworks, and the npm packages that look like the answer
(`ffmpeg-static`, `node`) ship a wrapper that downloads the real binary at
install time — so a lockfile would attest to a 48KB wrapper, not to the 50MB
executable it fetches. Pinning the artifact hash is the stronger guarantee.

## Architectures

One build per architecture, macOS 12 or newer:

```sh
./scripts/build.sh                              # arm64 (default)
NIGHTJAR_ARCHS=x86_64 ./scripts/build.sh        # Intel
```

Each produces `Nightjar-<version>-<arch>.dmg`, named so the two cannot
silently overwrite each other.

**Not universal, deliberately.** A universal app would be one download for
everyone, and that is what this did first — but macOS 26 is retiring Rosetta
and raises a "Support Ending for Intel-based Apps" notice for any app that
merely *contains* x86_64 code. The app runs natively on Apple Silicon either
way, so the notice is inaccurate in effect and alarming in tone, and it would
reach every user on current hardware in order to serve the few on old
hardware. Two downloads is the better trade.

For the Intel build, `better-sqlite3` is cross-compiled for x86_64 during
staging, because no prebuild exists for Node 24's ABI.

**Object detection does not run on Intel Macs.** `onnxruntime-node` dropped
macOS Intel after 1.23 and this project is on 1.27. Everything else works —
recording, motion, quiet hours, alerts, cloud, Drive backup — but events stay
`motion` and are never identified as a person or an animal. The node logs that
at ERROR on startup and reports it as `detectUnavailable` on `/api/status`,
because a silent loss of detection is the failure this deployment has found
hardest to notice. Restoring it would mean pinning the whole project back to
onnxruntime 1.23, which costs the machine actually doing the work.

## Layout

```
Nightjar.app/Contents/
  MacOS/Nightjar              menu bar app
  Resources/bin/              node, ffmpeg, ffprobe, go2rtc
  Resources/node/             main.js, inference-worker.js, node_modules/, models/
```

Runtime state lives in `~/Library/Application Support/Nightjar/`
(`config/`, `db/`, `go2rtc/`, `logs/`) — deliberately not in a checkout, which
was the single biggest thing making the old install developer-only.

## Settings

Read from `UserDefaults` under `ca.nightjar.app`:

```sh
defaults write ca.nightjar.app port -int 8099          # local UI/API port (default 8080)
defaults write ca.nightjar.app autostart -bool false   # don't start services on launch
```

`autostart` matters on a machine that already runs a node the old way: go2rtc's
ports are fixed at 1984/8554/8555, so two instances fight over them.

## Distributing

`build.sh` defaults to an **ad-hoc** signature: no certificate, no account, no
team. Enough for the app to spawn its own bundled binaries on this machine,
and nothing more — Gatekeeper rejects it everywhere else.

For a real build, all three steps are required:

```sh
NIGHTJAR_SIGN_IDENTITY="Developer ID Application: … (TEAMID)" ./scripts/build.sh
./scripts/package-dmg.sh
./scripts/notarize.sh
```

Signing and notarizing are not the same thing, and skipping the second gives
you an app that fails *identically* to an unsigned one. `notarize.sh` refuses
an ad-hoc image up front rather than after the upload and the wait.

Credentials are stored in the keychain once, never in this repo:

```sh
xcrun notarytool store-credentials nightjar \
  --apple-id <apple-id> --team-id <TEAMID> --password <app-specific-password>
```

The hardened runtime that notarization requires would kill Node — V8 cannot
JIT under it — so `Nightjar.entitlements` carries the two entitlements that
keep it alive. They are the narrowest that work.

## Updates

The app checks an EdDSA-signed appcast on GitHub Releases once a day, via
Sparkle. The signature is verified against a public key baked into the bundle
whose private half lives only in the release machine's keychain — so the feed
host is untrusted: even someone who can replace files on GitHub cannot ship
code to an installed Nightjar.

Cutting a release:

```sh
# 1. bump the version in the workspace package.json (the single source)
NIGHTJAR_ED_KEY=<public key> ./scripts/build.sh    # + notarize + staple
./scripts/package-dmg.sh
./scripts/release.sh                               # signs, writes appcast-<arch>.xml
```

Then attach the `.dmg` and `appcast-*.xml` to a GitHub release tagged
`v<version>`, and make it **latest** — the feed URL baked into installed apps
points at `/releases/latest/download/appcast-<arch>.xml`.

A build without `NIGHTJAR_ED_KEY` carries no feed and never checks, which is
what a local build or a fork without its own key should do.

Updating relaunches the app, so the node and go2rtc restart. `Updater` stops
them via the supervisor first, so the node still saves its scenery model and
closes open segments on the way down.

## Credentials, and the two kinds of build

`build.sh` bakes into `Info.plist` only what you export, which makes the
difference between a build for your own machines and a build for other people
an explicit choice rather than an accident.

```sh
# public build — cloud pairing works, no secrets in the bundle
NIGHTJAR_SUPABASE_URL=… NIGHTJAR_SUPABASE_ANON_KEY=… ./scripts/build.sh

# private build — adds Nest support, must not be distributed
NIGHTJAR_GOOGLE_CLIENT_ID=… NIGHTJAR_GOOGLE_CLIENT_SECRET=… ./scripts/build.sh
```

The Supabase pair goes into `Info.plist`; the anon key is designed to sit in
clients and is governed by row-level security.

The Google pair does **not** go into `Info.plist`. It is compiled into the
bundled JavaScript by the node's own `bake-oauth` script — the same path the
Docker image uses, so both builds carry it identically.

**Nest is not affected by any of this.** Each node stores its own
`projectId` / `clientId` / `clientSecret` in `config.json`, entered through the
UI, because Google's Device Access programme makes every user register their
own project. A public build drives Nest cameras fine.

What the Google pair actually enables is the **Google Drive backup** fallback
client, so someone who never opens a shell can still press "Connect Drive".
See `apps/node/src/backup/default-oauth.ts` for the reasoning: for a
**"TVs and Limited Input devices"** client, Google does not treat the secret as
confidential — precisely because it ships inside distributed binaries — and it
grants `drive.file` alone. A Web application client must never be baked here.

`bake-oauth` rewrites a tracked source file, so `stage-node.sh` restores it
immediately after bundling and again from an `EXIT` trap, meaning a failed
build cannot leave credentials in the working tree.

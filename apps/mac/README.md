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
| `fetch-runtime.sh` | downloads `node`, `ffmpeg`, `ffprobe`, `go2rtc` and checks each against a pinned sha256 |
| `stage-node.sh` | bundles `apps/node` to plain JS and stages its native modules + the detection model |
| `build.sh` | `swift build`, assembles the `.app`, ad-hoc signs it |

Downloads are cached in `vendor/` (gitignored, ~225MB), so only the first build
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

The Supabase pair is safe to ship: the anon key is designed to sit in clients
and is governed by row-level security.

**The Google pair is not.** Anyone holding the app can read it back out of the
bundle. But Nest cameras need their streams continually extended, so a node
without those credentials records for about five minutes and then stops — which
means a public build cannot drive Nest cameras, and that is a product problem
rather than a packaging one. The honest options are: have each user register
their own Google OAuth client, or move the token exchange behind a server you
control so the secret never ships. Until one of those exists, a build with Nest
support is a build you keep. `build.sh` prints a warning when it bakes one.

## Not done yet

- **Per-user Google OAuth**, per the above — the one thing blocking a public
  build that supports Nest.

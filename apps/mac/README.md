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

## Not done yet

- **Signing.** The bundle is ad-hoc signed, which is enough to run locally but
  not to hand to anyone else. Developer ID + notarization is still needed.
- **Login item.** The launchd plists it replaces start at login; the app does
  not register itself yet.
- **Cloud credentials.** `NIGHTJAR_SUPABASE_URL` and `NIGHTJAR_SUPABASE_ANON_KEY`
  are read from `Info.plist` if present but nothing injects them yet.
  `NIGHTJAR_GOOGLE_CLIENT_SECRET` is deliberately excluded — it cannot be kept
  secret inside a distributed `.app`, so it needs a different answer rather than
  being copied along.

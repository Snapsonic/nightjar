import { startApiServer } from "./api/server.js";
import { GdriveBackup } from "./backup/gdrive.js";
import { CameraManager } from "./cameras/manager.js";
import { CloudLink } from "./cloud/link.js";
import { IdentityStore } from "./config/identity.js";
import { ConfigStore } from "./config/store.js";
import { NodeDb } from "./db.js";
import { DetectWorker } from "./detect/worker.js";
import { EventPipeline } from "./events/pipeline.js";
import { Go2rtcSupervisor } from "./go2rtc/supervisor.js";
import { createLogger } from "./log.js";
import { MotionDetector } from "./motion/detector.js";
import { NestBridge } from "./nest/sdm.js";
import { NestStreamManager } from "./nest/streams.js";
import { StreamBreaker, StreamStartGate } from "./backoff.js";
import { isCaptureLive, Recorder } from "./recorder/recorder.js";

/** Injected at bundle time; the workspace package.json is the single source.
 *  A node reporting a different version from the app it ships inside is how a
 *  support conversation goes wrong. */
const VERSION = process.env.NIGHTJAR_VERSION ?? "0.1.0";

/**
 * How long to wait after a forced Nest stream refresh before restarting the
 * capture loops. The refresh debounces a go2rtc restart 5s out, and go2rtc
 * needs a moment to bind its RTSP port — reconnecting before then just fails
 * and earns a fresh backoff.
 */
const GO2RTC_SETTLE_MS = 10_000;

async function main(): Promise<void> {
  const log = createLogger("node");
  log.info(`Nightjar node v${VERSION} starting`);

  // Global guards: a stray rejection in a background worker must not take the
  // whole NVR down; a truly unknown synchronous throw still exits (default
  // Node contract) but only after the stack has hit the log.
  process.on("unhandledRejection", (reason) => {
    const message =
      reason instanceof Error ? (reason.stack ?? reason.message) : String(reason);
    log.error(`unhandled promise rejection (continuing): ${message}`);
  });
  process.on("uncaughtException", (err) => {
    log.error(`uncaught exception: ${err.stack ?? err.message}`);
    // Brief delay so stderr flushes even when piped, then keep the fatal exit.
    setTimeout(() => process.exit(1), 100);
  });

  const store = new ConfigStore(log.child("config"));
  const identity = new IdentityStore(log.child("identity"));
  const db = new NodeDb();
  // Both storage locations, once, at startup. They come from different places
  // — the database from DB_DIR, recordings from config — and a node quietly
  // indexing into the wrong database looks identical to one that is fine.
  log.info(`database ${db.directory} · recordings ${store.get().paths.recordings}`);

  // Nest camera bridge (Google SDM) — supplies the params go2rtc's `nest:`
  // source lines need; re-renders go2rtc.yaml on connect/disconnect.
  const nest = new NestBridge({ store, log: log.child("nest") });
  nest.startProbe();

  // The node owns Nest stream lifetimes rather than letting go2rtc mint and
  // renew its own — see nest/streams.ts for why that mattered.
  const nestStreams = new NestStreamManager(nest, log.child("nest"));

  const go2rtc = new Go2rtcSupervisor(
    store,
    log.child("go2rtc"),
    undefined,
    () => nest.getStreamParams(),
    (cameraId) => nestStreams.urlFor(cameraId),
  );
  await go2rtc.start();
  nest.onChange(() => void go2rtc.resync());
  // Startup mints a stream per camera within a few seconds of each other, and
  // one restart per stream would churn every capture on the way up. Collapse a
  // burst into a single restart.
  let go2rtcRestart: NodeJS.Timeout | null = null;
  nestStreams.onChange((change) => {
    // A token rotation must reach the config file but must NOT restart go2rtc:
    // renewal happens every few minutes per camera, and restarting on each one
    // tore down every capture roughly every 40 seconds. Only a brand new
    // stream — whose old session is already dead — is worth a restart.
    if (change.reason === "renewed") {
      void go2rtc.refreshConfig();
      return;
    }
    if (go2rtcRestart) clearTimeout(go2rtcRestart);
    go2rtcRestart = setTimeout(() => {
      go2rtcRestart = null;
      void go2rtc.resync();
    }, 5_000);
    go2rtcRestart.unref();
  });

  const syncNestStreams = (): void => {
    void nestStreams.syncCameras(
      store
        .get()
        .cameras.filter((c) => c.enabled && c.source === "nest" && c.nest?.deviceId)
        .map((c) => ({ id: c.id, deviceId: c.nest!.deviceId })),
    );
  };
  syncNestStreams();
  store.onChange(syncNestStreams);
  nest.onChange(syncNestStreams);
  // Periodic reconcile so a camera whose stream could not be minted (SDM
  // quota exhausted, camera briefly offline) is retried instead of sitting on
  // go2rtc's fallback forever. Cheap when everything is healthy — cameras that
  // already hold a live stream are skipped.
  const nestReconcile = setInterval(syncNestStreams, 60_000);
  nestReconcile.unref();

  const cameras = new CameraManager(store, log.child("cameras"));


  // Recorder and motion detector reconcile themselves on config changes.
  // One breaker for both capture loops: the rate limit they trip is per
  // Google project, not per camera or per consumer.
  const streamBreaker = new StreamBreaker();
  const streamGate = new StreamStartGate();
  const recorder = new Recorder(db, store, log.child("recorder"), streamBreaker, streamGate);
  // Disk-full writes free the oldest recordings instead of failing repeatedly.
  db.setDiskFullHandler(() => recorder.emergencyPrune());
  recorder.sync();
  const motion = new MotionDetector(store, log.child("motion"), streamBreaker, streamGate);
  motion.sync();
  const detect = new DetectWorker(log.child("detect"));

  /**
   * Ties capture health back to stream health.
   *
   * A Nest camera can hold a stream the node believes is live while recording
   * nothing: go2rtc reads its config once at startup, so if it loses its
   * producer and re-dials with a URL whose token has since rotated, it can
   * never reconnect — and nothing else notices, because the node's renewals
   * keep succeeding. That is exactly how five cameras sat dead for ten hours
   * after a transient Google 500, needing a manual restart.
   *
   * Two triggers. Repeated "404 Not Found" from the local restream is the
   * stale-token signature itself and appears within seconds, so it is acted on
   * directly. Segment staleness stays as the catch-all for failures that do
   * not announce themselves. Either way the camera gets a brand new stream,
   * which restarts go2rtc against a current URL. Rate-limited inside the
   * manager so a camera down for another reason cannot spin on SDM.
   */
  const captureWatchdog = setInterval(() => {
    const now = Date.now();
    for (const camera of store.get().cameras) {
      if (!camera.enabled || !camera.record) continue;
      if (camera.source !== "nest" || !camera.nest?.deviceId) continue;
      // No managed stream yet — that is the reconcile's job, not this one.
      if (!nestStreams.urlFor(camera.id)) continue;
      // Two ways in. Repeated "404 Not Found" is the stale-token signature and
      // shows up within seconds, so act on it immediately rather than waiting
      // out the liveness window. Staleness stays as the catch-all for failures
      // that do not announce themselves.
      const missing = recorder.streamMissing(camera.id);
      if (!missing && isCaptureLive(recorder.lastSegmentAt(camera.id), now)) continue;
      // Log only if a stream was actually minted. A camera stays un-live for a
      // minute or two after a refresh while ffmpeg reconnects and fills its
      // first segment, and the per-camera cooldown correctly suppresses the
      // repeat attempts in that window — announcing them anyway reads as the
      // watchdog flapping when it is doing exactly the right thing.
      const cameraId = camera.id;
      void nestStreams
        .refresh(cameraId, camera.nest.deviceId)
        .then((refreshed) => {
          if (!refreshed) return;
          log.warn(
            `camera ${cameraId} ${missing ? "could not reach its stream on go2rtc" : "held a Nest stream but had not recorded recently"}` +
              ` — forced a fresh stream`,
          );
          // Repaired upstream, so clear the capture backoff instead of letting
          // the loops sit out the delay they earned while it was broken (up to
          // ~450s at the cap). Deferred past the debounced go2rtc restart that
          // this refresh triggers — reconnecting before go2rtc is listening
          // would just fail and earn a fresh backoff.
          setTimeout(() => {
            recorder.kick(cameraId);
            motion.kick(cameraId);
          }, GO2RTC_SETTLE_MS).unref();
        });
    }
    // 15s, not 60s: the 404 signature appears within seconds of the stream
    // going away, and the watchdog can only be as fast as the interval that
    // looks for it. The work per tick is a few map lookups, and the real cost —
    // minting a stream — is still rate-limited per camera inside the manager.
  }, 15_000);
  captureWatchdog.unref();

  // Optional user-owned Google Drive backup (device flow, drive.file scope).
  // Constructed before the cloud link: the link relays the device flow to the
  // dashboard at app.nightjar.ca, so it needs this instance.
  const gdrive = new GdriveBackup({ db, store, log: log.child("gdrive") });
  gdrive.start();

  const link = new CloudLink({
    store,
    identity,
    cameras,
    go2rtc,
    db,
    recorder,
    gdrive,
    version: VERSION,
    log: log.child("cloud"),
  });
  link.start();

  const pipeline = new EventPipeline({
    db,
    link,
    recorder,
    detect,
    store,
    gdrive,
    log: log.child("events"),
  });
  pipeline.attach(motion);
  // Drive backups publish their share URL through the pipeline (which owns the
  // cloud event_clips writes) — wired here because the pipeline needs gdrive.
  gdrive.setDriveUrlPublisher((eventId, driveUrl) => pipeline.publishDriveUrl(eventId, driveUrl));

  const api = await startApiServer({
    store,
    identity,
    cameras,
    go2rtc,
    link,
    db,
    recorder,
    gdrive,
    nest,
    detect,
    version: VERSION,
    log: log.child("api"),
  });

  let shuttingDown = false;
  const shutdown = (signal: string): void => {
    if (shuttingDown) return;
    shuttingDown = true;
    log.info(`${signal} received — shutting down`);
    void (async () => {
      try {
        pipeline.stop();
        nest.stopProbe();
        clearInterval(nestReconcile);
        clearInterval(captureWatchdog);
        if (go2rtcRestart) clearTimeout(go2rtcRestart);
        nestStreams.stopAll();
        go2rtc.stop();
        // Wait for every capture/decoder child to actually exit (3s cap each)
        // so ffmpeg processes are not orphaned mid-segment.
        await Promise.allSettled([motion.stopAll(), recorder.stopAll()]);
        await Promise.allSettled([api.close(), link.stop(), detect.close(), gdrive.stop()]);
        db.close();
        log.info("shutdown complete");
        process.exit(0);
      } catch (err) {
        log.error(`shutdown error: ${err instanceof Error ? err.message : String(err)}`);
        process.exit(1);
      }
    })();
  };
  process.on("SIGTERM", () => shutdown("SIGTERM"));
  process.on("SIGINT", () => shutdown("SIGINT"));
}

main().catch((err) => {
  console.error("fatal:", err);
  process.exit(1);
});

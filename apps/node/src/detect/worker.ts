import { Worker } from "node:worker_threads";
import type { Detection } from "@nightjar/shared";
import type { Logger } from "../log.js";
import type { DetectRequest, DetectResponse } from "./inference-worker.js";

/** Warn when a single inference call takes longer than this. */
const SLOW_INFERENCE_MS = 2_000;
/** Safety valve: resolve [] if the worker never answers (hung session). */
const REQUEST_TIMEOUT_MS = 15_000;

/**
 * Why detection could not start, in words that name the cause.
 *
 * On an Intel Mac the reason is that onnxruntime-node has no binary for this
 * architecture at all — it dropped macOS Intel after 1.23 — and the raw
 * module-not-found error points at a path rather than at that fact.
 */
export function describeDetectFailure(message: string): string {
  if (process.arch === "x64" && /onnxruntime|napi-v6|Cannot find module|dlopen/i.test(message)) {
    return (
      "not available on Intel Macs — onnxruntime has no build for this " +
      "architecture. Recording, motion and alerts still work, but events stay " +
      '"motion" and are never identified as a person or animal'
    );
  }
  if (/yolox|model/i.test(message)) return `the detection model could not be loaded (${message})`;
  return message;
}

/**
 * Object-detection front end: a pool of one worker_thread (see
 * inference-worker.ts) shared across cameras. JPEG snapshots are posted with
 * a transferable ArrayBuffer (zero-copy into the thread) and matched back by
 * request id. The worker runs a YOLOX-s ONNX session (Apache-2.0, see
 * inference-worker.ts for provenance); if the worker cannot start (or dies,
 * e.g. missing model file), detect() degrades to returning [] so the event
 * pipeline keeps running with kind "motion".
 */
export class DetectWorker {
  private worker: Worker | null = null;
  private workerFailed = false;
  /** Set when detection is off, so callers can say so instead of looking healthy. */
  private unavailableReason: string | null = null;

  /** Non-null when object detection is not running. */
  get unavailable(): string | null {
    return this.unavailableReason;
  }

  private nextId = 1;
  private readonly pending = new Map<number, (detections: Detection[]) => void>();

  constructor(private readonly log: Logger) {}

  private ensureWorker(): Worker | null {
    if (this.worker) return this.worker;
    if (this.workerFailed) return null;
    try {
      // Under tsx this module is the .ts source and the worker is loaded as
      // .ts; in the packaged Mac app both have been bundled to .js sitting
      // side by side. Deriving the extension from this module's own URL keeps
      // one line working in both, instead of a build-time substitution.
      const ext = import.meta.url.endsWith(".ts") ? "ts" : "js";
      const worker = new Worker(new URL(`./inference-worker.${ext}`, import.meta.url));
      worker.unref();
      worker.on("message", (response: DetectResponse) => {
        const resolve = this.pending.get(response.id);
        if (resolve) {
          this.pending.delete(response.id);
          resolve(response.detections);
        }
      });
      worker.on("error", (err) => {
        this.unavailableReason = describeDetectFailure(err.message);
        this.log.error(`object detection is OFF: ${this.unavailableReason}`);
        this.failWorker(worker);
      });
      worker.on("exit", () => {
        if (this.worker === worker) this.failWorker(worker);
      });
      this.worker = worker;
      this.log.info("detect worker thread started (YOLOX-s, CPU)");
      return worker;
    } catch (err) {
      this.workerFailed = true;
      const message = err instanceof Error ? err.message : String(err);
      this.unavailableReason = describeDetectFailure(message);
      // ERROR, not WARN. Everything else keeps working when detection dies —
      // cameras record, motion fires, events are raised — so the only symptom
      // is that every event stays "motion" and nothing is ever a person or a
      // cat. That is precisely the failure this deployment has found hardest
      // to notice.
      this.log.error(`object detection is OFF: ${this.unavailableReason}`);
      return null;
    }
  }

  private failWorker(worker: Worker): void {
    if (this.worker !== worker) return;
    this.worker = null;
    this.workerFailed = true;
    for (const [id, resolve] of [...this.pending]) {
      this.pending.delete(id);
      resolve([]);
    }
    void worker.terminate().catch(() => undefined);
  }

  /**
   * Run object detection on one JPEG-encoded snapshot. The bytes are copied
   * into a standalone ArrayBuffer and transferred to the worker. Returns []
   * when the worker is down, the model file is missing, or nothing relevant
   * is detected.
   */
  async detect(jpeg: Buffer): Promise<Detection[]> {
    const worker = this.ensureWorker();
    if (!worker) return [];
    // Standalone ArrayBuffer so the transfer never detaches a pooled Buffer slab.
    const data = new ArrayBuffer(jpeg.byteLength);
    new Uint8Array(data).set(jpeg);
    const id = this.nextId++;
    const startedAt = Date.now();
    const detections = await new Promise<Detection[]>((resolve) => {
      const timeout = setTimeout(() => {
        if (this.pending.delete(id)) {
          this.log.warn(`detect request ${id} timed out after ${REQUEST_TIMEOUT_MS}ms`);
          resolve([]);
        }
      }, REQUEST_TIMEOUT_MS);
      timeout.unref();
      this.pending.set(id, (result) => {
        clearTimeout(timeout);
        resolve(result);
      });
      worker.postMessage({ id, data } satisfies DetectRequest, [data]);
    });
    const elapsed = Date.now() - startedAt;
    if (elapsed > SLOW_INFERENCE_MS) {
      this.log.warn(`slow inference: ${elapsed}ms for one frame (CPU overloaded?)`);
    }
    return detections;
  }

  /** Terminate the worker thread. */
  async close(): Promise<void> {
    const worker = this.worker;
    this.worker = null;
    for (const [id, resolve] of [...this.pending]) {
      this.pending.delete(id);
      resolve([]);
    }
    if (worker) await worker.terminate().catch(() => undefined);
  }
}

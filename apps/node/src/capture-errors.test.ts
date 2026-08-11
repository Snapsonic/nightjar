import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { captureExitMessage, describeCaptureFailure } from "./ffmpeg.js";

/**
 * The tails below are verbatim from this deployment's own logs, with the
 * counts they appeared at while one camera sat unplugged for a day and a half.
 * They are the reason this translation exists: every one of them is accurate
 * and none of them says what to do.
 */
describe("describeCaptureFailure", () => {
  const NOT_FOUND = "Error opening input files: Server returned 404 Not Found";

  it("names an unreachable camera once the 404 keeps repeating", () => {
    const cause = describeCaptureFailure(NOT_FOUND, true);
    assert.ok(cause);
    assert.match(cause, /unreachable/);
    // The whole point: it should send someone to look at the camera.
    assert.match(cause, /powered off|unplugged|network/);
  });

  it("does not accuse the camera on the first 404", () => {
    // Every node restart and every go2rtc reload produces one of these before
    // the restream is up. Claiming the camera is unplugged there would be a
    // false alarm on every restart — which is how a log trains people to
    // ignore it, and this deployment cannot afford that.
    const cause = describeCaptureFailure(NOT_FOUND, false);
    assert.ok(cause);
    assert.doesNotMatch(cause, /unplugged|powered off/);
    assert.match(cause, /not serving this camera yet/);
  });

  it("treats undecodable input as a transient upstream reconnect", () => {
    const cause = describeCaptureFailure(
      "Error opening input files: Invalid data found when processing input",
    );
    assert.ok(cause);
    assert.match(cause, /reconnecting/);
  });

  it("explains a header failure as a stream with no video track yet", () => {
    // Seen while a camera reconnected after being moved: go2rtc had a
    // producer but no media, so ffmpeg had nothing to build a header from.
    const cause = describeCaptureFailure(
      "[out#0/segment @ 0x600002180000] Could not write header (incorrect codec parameters ?): Invalid argument",
    );
    assert.ok(cause);
    assert.match(cause, /no video track yet|still connecting/);
  });

  it("points at go2rtc for a refused local connection", () => {
    const cause = describeCaptureFailure("Error opening input files: Connection refused");
    assert.ok(cause);
    assert.match(cause, /go2rtc/);
  });

  it("names a full disk, which is not a camera problem at all", () => {
    const cause = describeCaptureFailure("av_interleaved_write_frame(): No space left on device");
    assert.ok(cause);
    assert.match(cause, /disk is full/);
  });

  it("returns null for a tail it cannot explain, rather than guessing", () => {
    assert.equal(
      describeCaptureFailure("Assertion next_dts <= 2147483647 failed at libavformat/movenc.c:1232"),
      null,
    );
    assert.equal(describeCaptureFailure(""), null);
  });
});

describe("captureExitMessage", () => {
  const base = {
    what: "recording",
    cameraId: "37947fc4-fc23-46e8-bc7e-783fba1c50de",
    cameraName: "Nest Cam (unnamed)",
    code: 8,
    signal: null,
    delayMs: 300_000,
  };

  it("leads with the camera's name, not its uuid", () => {
    const line = captureExitMessage({
      ...base,
      tail: "Error opening input files: Server returned 404 Not Found",
    });
    // A log full of uuids means mapping ids to cameras by hand before you can
    // even tell which one is broken.
    assert.match(line, /Nest Cam \(unnamed\)/);
    assert.match(line, /37947fc4/);
  });

  it("keeps the raw tail after the explanation", () => {
    const tail = "Error opening input files: Server returned 404 Not Found";
    const line = captureExitMessage({ ...base, tail, persistent: true });
    assert.match(line, /unreachable/);
    // The cause makes it actionable; the tail keeps it diagnosable.
    assert.ok(line.includes(tail));
  });

  it("prints an unrecognised tail unchanged", () => {
    const tail = "Assertion next_dts <= 2147483647 failed";
    const line = captureExitMessage({ ...base, tail });
    assert.ok(line.includes(tail));
    assert.ok(!line.includes("["), "no empty explanation brackets");
  });

  it("still says when it will retry, and why it stopped", () => {
    const line = captureExitMessage({ ...base, tail: "Connection refused" });
    assert.match(line, /retrying in 300s/);
    assert.match(line, /code=8/);
  });
});

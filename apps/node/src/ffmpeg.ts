/** Shared ffmpeg invocation details for the RTSP capture loops. */

/**
 * ffmpeg input socket timeout, in microseconds: abort a wedged RTSP read after
 * 30s so the restart path can recover instead of the process hanging forever.
 */
const INPUT_TIMEOUT_US = "30000000";

/**
 * The input half of every RTSP capture command (recorder and motion detector).
 *
 * This lives in one place because getting it wrong is silent and expensive.
 * The timeout MUST be spelled `-timeout`, not `-rw_timeout`: the RTSP demuxer
 * does not accept `-rw_timeout`, so ffmpeg exits immediately with
 * "Option not found" before it ever dials the stream. Every capture then looks
 * like an upstream outage, every loop retries, and the retries saturate the
 * Nest per-minute stream quota — which is exactly how five cameras went two
 * hours with zero recording while the logs blamed Google.
 */
export function rtspInputArgs(url: string): string[] {
  // prettier-ignore
  return [
    "-nostdin",
    "-loglevel", "error",
    "-rtsp_transport", "tcp",
    "-timeout", INPUT_TIMEOUT_US,
    "-i", url,
  ];
}

/**
 * Turn an ffmpeg stderr tail into something that names the cause.
 *
 * The raw tails are accurate and useless. "Server returned 404 Not Found"
 * appeared 6,152 times in one log while a camera sat unplugged for a day and a
 * half, and nothing in those words suggests going to look at the camera —
 * which was the entire answer. The 404 is ffmpeg reporting that the local
 * restream has no such stream, which is two steps removed from the cause.
 *
 * `persistent` says the same failure has now repeated, which is what
 * separates "starting up" from "broken" — see the 404 case.
 *
 * Returns null when the tail is not one we can explain, in which case callers
 * should print it unchanged rather than guess.
 */
export function describeCaptureFailure(tail: string, persistent = false): string | null {
  if (!tail) return null;
  // go2rtc serves nothing for a camera it cannot pull from upstream, which is
  // what an unplugged, powered-off, or off-network camera looks like from here.
  if (/404 Not Found/i.test(tail)) {
    // A single 404 is the ordinary case at startup and after any go2rtc
    // reload: the restream simply has not come up yet, and it clears itself
    // within seconds. Saying "the camera is unplugged" there would be a false
    // alarm on every restart, which is how a log teaches people to ignore it.
    // Only once it keeps happening is the camera itself the likely answer.
    return persistent
      ? "no stream — the camera is unreachable (powered off, unplugged, or off the network)"
      : "the local restream is not serving this camera yet";
  }
  // The stream exists but carries nothing decodable: usually a reconnect
  // caught mid-handshake, and usually transient.
  if (/Invalid data found when processing input/i.test(tail)) {
    return "stream produced no usable video (upstream reconnecting)";
  }
  // The restream answered but offered no usable video track, so the segment
  // muxer had nothing to write a header from. Seen while a camera was
  // reconnecting after being physically moved: go2rtc had a producer but no
  // media yet, and every retry hit the same half-open stream.
  if (/Could not write header|incorrect codec parameters/i.test(tail)) {
    return "the stream carried no video track yet — the camera is still connecting";
  }
  if (/Connection refused/i.test(tail)) {
    return "nothing is serving the local restream — go2rtc may be down or restarting";
  }
  if (/timed? ?out|Operation timed out/i.test(tail)) {
    return "stream timed out — upstream stopped sending";
  }
  if (/40[13]|Unauthorized|Forbidden/i.test(tail)) {
    return "upstream rejected our credentials — the camera may need re-authorising";
  }
  if (/No space left on device/i.test(tail)) {
    return "the recordings disk is full";
  }
  return null;
}

/**
 * One line explaining why a capture died, for the log.
 *
 * Keeps the raw tail after the explanation: the plain-language cause is what
 * makes the line actionable, but the tail is what makes it diagnosable, and
 * dropping it would trade one kind of unhelpfulness for another.
 */
export function captureExitMessage(args: {
  what: string;
  cameraId: string;
  cameraName?: string;
  code: number | null;
  signal: string | null;
  tail: string;
  delayMs: number;
  /** This failure has repeated — see describeCaptureFailure. */
  persistent?: boolean;
}): string {
  const { what, cameraId, cameraName, code, signal, tail, delayMs, persistent } = args;
  const who = cameraName ? `${cameraName} (${cameraId.slice(0, 8)})` : cameraId;
  const cause = describeCaptureFailure(tail, persistent);
  const detail = cause ? `${cause} [${tail}]` : tail;
  return (
    `${what} for camera ${who} stopped: ` +
    `${detail ? `${detail} — ` : ""}retrying in ${Math.round(delayMs / 1000)}s ` +
    `(exit code=${code} signal=${signal})`
  );
}

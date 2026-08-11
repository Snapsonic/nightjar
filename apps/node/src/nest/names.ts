import type { CameraConfig } from "@nightjar/shared";

/**
 * Following camera names from the Google Home app.
 *
 * A camera keeps whatever name it was given when it was added, so a rename in
 * Home never reached Nightjar and the list drifted into stale guesses —
 * "Nest Cam (unnamed)" for a camera that had been named and moved twice.
 *
 * The rule is "follow Nest when Nest changes", not "copy Nest every time".
 * Copying on every probe would revert a name set in Nightjar within fifteen
 * minutes, which is worse than not syncing at all; the last adopted name is
 * remembered so a local rename survives until Nest itself changes again.
 */

/**
 * Google returns this literal string for a camera with no custom name and no
 * room, which is not a name and must never be adopted.
 */
const SDM_EMPTY = "<null>";

export function isUsableNestName(name: string | null | undefined): name is string {
  if (!name) return false;
  const trimmed = name.trim();
  return trimmed.length > 0 && trimmed !== SDM_EMPTY;
}

export interface NestDeviceName {
  deviceId: string;
  name: string | null;
}

export interface NameChange {
  cameraId: string;
  from: string;
  to: string;
}

/**
 * Work out which cameras should take a new name from Nest.
 *
 * Returns the changes rather than applying them, so the caller decides when to
 * write config — and so the rules can be tested without a config store.
 */
export function planNestNameSync(
  cameras: readonly CameraConfig[],
  devices: readonly NestDeviceName[],
): NameChange[] {
  const byDevice = new Map(devices.map((d) => [d.deviceId, d.name]));
  const changes: NameChange[] = [];

  // Names already in use, so a sync can never produce two cameras called the
  // same thing. Google happily reports two cameras as "Driveway" — both take
  // their name from the room and neither has a custom name — and adopting that
  // blindly turned a usable "Driveway"/"Driveway 2" pair into two identical
  // entries in the menu bar, the dashboard and every log line. A duplicate
  // name is worse than a stale one, because a stale name still identifies a
  // camera.
  const taken = new Set(cameras.map((c) => c.name));

  for (const camera of cameras) {
    const deviceId = camera.nest?.deviceId;
    if (!deviceId) continue;
    const nestName = byDevice.get(deviceId);
    if (!isUsableNestName(nestName)) continue;

    const incoming = nestName.trim();
    // Already adopted this exact name: leave it alone, even if the camera has
    // since been renamed locally. That local name is deliberate.
    if (camera.nest?.syncedName === incoming) continue;
    if (camera.name === incoming) continue;
    if (taken.has(incoming)) continue;

    taken.delete(camera.name);
    taken.add(incoming);
    changes.push({ cameraId: camera.id, from: camera.name, to: incoming });
  }
  return changes;
}

/**
 * Apply a plan, returning the updated cameras.
 *
 * `syncedName` is recorded even when the name already matched, so the first
 * sync after this ships does not re-announce every camera.
 */
export function applyNestNames(
  cameras: readonly CameraConfig[],
  devices: readonly NestDeviceName[],
): { cameras: CameraConfig[]; changes: NameChange[] } {
  const changes = planNestNameSync(cameras, devices);
  const byId = new Map(changes.map((c) => [c.cameraId, c.to]));
  const byDevice = new Map(devices.map((d) => [d.deviceId, d.name]));

  const updated = cameras.map((camera) => {
    const deviceId = camera.nest?.deviceId;
    if (!deviceId || !camera.nest) return camera;
    const nestName = byDevice.get(deviceId);
    if (!isUsableNestName(nestName)) return camera;

    const incoming = nestName.trim();
    const name = byId.get(camera.id) ?? camera.name;
    if (name === camera.name && camera.nest.syncedName === incoming) return camera;
    return { ...camera, name, nest: { ...camera.nest, syncedName: incoming } };
  });

  return { cameras: updated, changes };
}

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { CameraConfig } from "@nightjar/shared";
import { applyNestNames, isUsableNestName, planNestNameSync } from "./names.js";

function camera(over: Partial<CameraConfig> & { id: string }): CameraConfig {
  return {
    name: "Nest Cam (unnamed)",
    source: "nest",
    enabled: true,
    record: true,
    detect: true,
    hideWatermark: false,
    zones: [],
    quietHours: [],
    ...over,
  } as CameraConfig;
}

const NEST = (deviceId: string, syncedName?: string) => ({ deviceId, protocols: ["RTSP"], syncedName });

describe("nest name sync", () => {
  it("never adopts Google's <null> placeholder", () => {
    // This is what SDM literally returns for a camera with no custom name and
    // no room — a camera here reported it for weeks.
    assert.equal(isUsableNestName("<null>"), false);
    assert.equal(isUsableNestName(""), false);
    assert.equal(isUsableNestName("   "), false);
    assert.equal(isUsableNestName(null), false);
    assert.equal(isUsableNestName("Entryway"), true);
  });

  it("adopts a real name in place of the setup placeholder", () => {
    const cams = [camera({ id: "a", name: "Nest Cam (unnamed)", nest: NEST("dev-a") })];
    const changes = planNestNameSync(cams, [{ deviceId: "dev-a", name: "Entryway" }]);
    assert.deepEqual(changes, [{ cameraId: "a", from: "Nest Cam (unnamed)", to: "Entryway" }]);
  });

  it("leaves a camera alone while Nest still has no name for it", () => {
    const cams = [camera({ id: "a", nest: NEST("dev-a") })];
    assert.deepEqual(planNestNameSync(cams, [{ deviceId: "dev-a", name: "<null>" }]), []);
  });

  it("does not revert a local rename once the Nest name has been adopted", () => {
    // The failure mode this whole design exists to avoid: copying on every
    // probe would undo a deliberate local name within fifteen minutes.
    const cams = [camera({ id: "a", name: "Front Door", nest: NEST("dev-a", "Entryway") })];
    assert.deepEqual(planNestNameSync(cams, [{ deviceId: "dev-a", name: "Entryway" }]), []);
  });

  it("follows Nest again when Nest itself changes", () => {
    const cams = [camera({ id: "a", name: "Front Door", nest: NEST("dev-a", "Entryway") })];
    const changes = planNestNameSync(cams, [{ deviceId: "dev-a", name: "Side Gate" }]);
    assert.deepEqual(changes, [{ cameraId: "a", from: "Front Door", to: "Side Gate" }]);
  });

  it("ignores cameras that are not Nest-backed", () => {
    const cams = [camera({ id: "a", name: "Garage", source: "rtsp", nest: undefined })];
    assert.deepEqual(planNestNameSync(cams, [{ deviceId: "dev-a", name: "Anything" }]), []);
  });

  it("records syncedName even when the name already matched, so it announces once", () => {
    const cams = [camera({ id: "a", name: "Entryway", nest: NEST("dev-a") })];
    const { cameras, changes } = applyNestNames(cams, [{ deviceId: "dev-a", name: "Entryway" }]);
    assert.deepEqual(changes, [], "no user-visible rename");
    assert.equal(cameras[0]?.nest?.syncedName, "Entryway", "but the baseline is recorded");
  });

  it("returns the same object when nothing changes, so config is not rewritten", () => {
    const cams = [camera({ id: "a", name: "Entryway", nest: NEST("dev-a", "Entryway") })];
    const { cameras } = applyNestNames(cams, [{ deviceId: "dev-a", name: "Entryway" }]);
    assert.equal(cameras[0], cams[0]);
  });

  it("refuses to create two cameras with the same name", () => {
    // Google reports both driveway cameras as "Driveway": each takes its name
    // from the room and neither has a custom name. Adopting that blindly
    // turned a usable "Driveway"/"Driveway 2" pair into two identical entries.
    // A stale name still identifies a camera; a duplicate does not.
    const cams = [
      camera({ id: "a", name: "Driveway", nest: NEST("dev-a", "Driveway") }),
      camera({ id: "b", name: "Driveway 2", nest: NEST("dev-b") }),
    ];
    const changes = planNestNameSync(cams, [
      { deviceId: "dev-a", name: "Driveway" },
      { deviceId: "dev-b", name: "Driveway" },
    ]);
    assert.deepEqual(changes, []);
  });

  it("still adopts once the colliding name is freed", () => {
    const cams = [
      camera({ id: "a", name: "Driveway", nest: NEST("dev-a", "Driveway") }),
      camera({ id: "b", name: "Driveway 2", nest: NEST("dev-b") }),
    ];
    const changes = planNestNameSync(cams, [
      { deviceId: "dev-a", name: "Driveway North" },
      { deviceId: "dev-b", name: "Driveway" },
    ]);
    assert.deepEqual(
      changes.map((c) => `${c.from}->${c.to}`),
      ["Driveway->Driveway North", "Driveway 2->Driveway"],
    );
  });

  it("renames several cameras in one pass", () => {
    const cams = [
      camera({ id: "a", name: "Nest Cam (unnamed)", nest: NEST("dev-a") }),
      camera({ id: "b", name: "Driveway", nest: NEST("dev-b", "Driveway") }),
      camera({ id: "c", name: "Driveway 2", nest: NEST("dev-c", "Driveway") }),
    ];
    const changes = planNestNameSync(cams, [
      { deviceId: "dev-a", name: "Entryway" },
      { deviceId: "dev-b", name: "Driveway North" },
      { deviceId: "dev-c", name: "Driveway South" },
    ]);
    assert.equal(changes.length, 3);
    assert.deepEqual(
      changes.map((c) => c.to),
      ["Entryway", "Driveway North", "Driveway South"],
    );
  });
});

import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { NodeConfig } from "@nightjar/shared";
import { NodeDb } from "./db.js";

/**
 * Where the database lives has exactly one source: DB_DIR.
 *
 * config.json used to carry a `paths.db` that nothing read. While packaging
 * the Mac app that cost real debugging time — the config named one directory,
 * the node indexed into another, and every symptom (recording fine, files on
 * disk, timeline empty) pointed away from the actual cause. These tests exist
 * so the two can never quietly diverge again.
 */
describe("database location", () => {
  it("comes from the constructor argument", () => {
    const dir = mkdtempSync(path.join(tmpdir(), "nightjar-dbloc-"));
    try {
      const db = new NodeDb(dir);
      assert.equal(db.directory, dir, "reports where it actually opened");
      db.db.close();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("falls back to DB_DIR when no directory is passed", () => {
    const dir = mkdtempSync(path.join(tmpdir(), "nightjar-dbloc-env-"));
    const previous = process.env.DB_DIR;
    process.env.DB_DIR = dir;
    try {
      const db = new NodeDb();
      assert.equal(db.directory, dir);
      db.db.close();
    } finally {
      if (previous === undefined) delete process.env.DB_DIR;
      else process.env.DB_DIR = previous;
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("config carries no database path to disagree with", () => {
    const parsed = NodeConfig.parse({});
    assert.equal(
      "db" in parsed.paths,
      false,
      "paths.db must not come back — it was authoritative-looking and inert",
    );
    assert.ok(parsed.paths.recordings, "recordings is still config-owned");
  });

  it("strips a stale paths.db left in an existing config file", () => {
    // Upgrading a node whose config.json still has the old key must drop it
    // rather than carry it forward for someone to trust later.
    const parsed = NodeConfig.parse({
      paths: { recordings: "/tmp/recordings", db: "/somewhere/stale" },
    });
    assert.equal("db" in parsed.paths, false);
    assert.equal(parsed.paths.recordings, "/tmp/recordings");
  });
});

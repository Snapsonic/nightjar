import { z } from "zod";
import { CameraConfig } from "./camera";

export const RetentionConfig = z.object({
  maxDays: z.number().int().min(1).max(365).default(14),
  /** Stop-recording safety margin: prune oldest when disk usage crosses this fraction. */
  diskHighWatermark: z.number().min(0.5).max(0.99).default(0.9),
});

export const CloudConfig = z.object({
  enabled: z.boolean().default(true),
  supabaseUrl: z.string().url().optional(),
  supabaseAnonKey: z.string().optional(),
});

/**
 * "Bring your own cloud" backup. Google Drive first: event clips + thumbnails
 * are copied into the user's own Drive under `folderName`. clientId/clientSecret
 * override the NIGHTJAR_GOOGLE_CLIENT_ID/SECRET env vars for self-hosters who
 * supply their own OAuth client.
 */
export const BackupConfig = z.object({
  gdrive: z
    .object({
      enabled: z.boolean().default(false),
      folderName: z.string().min(1).max(80).default("Nightjar"),
      clientId: z.string().optional(),
      clientSecret: z.string().optional(),
      /**
       * Opt-in: give every backed-up clip an "anyone with the link" reader
       * permission and publish the resulting Drive URL to the cloud
       * (event_clips.drive_url) so alerts can link to it. Off by default —
       * turning it on makes those clips readable by anyone who has the URL.
       */
      shareLinks: z.boolean().default(false),
    })
    .default({}),
});

/**
 * Node-level credentials for the Nest (Google Smart Device Management) camera
 * bridge: the user's own Device Access project id plus a standard "Web
 * application" OAuth client (authorization-code flow — SDM's sdm.service
 * scope does not support the device flow gdrive uses). All optional and
 * additive: configs without this block keep parsing. The refresh token
 * obtained by the connect wizard lives in ${CONFIG_DIR}/nest-token.json
 * (mode 0600), never in this file.
 */
export const NestConfig = z.object({
  /** Device Access project id (console.nest.google.com/device-access). */
  projectId: z.string().optional(),
  clientId: z.string().optional(),
  clientSecret: z.string().optional(),
});

export const NodeConfig = z.object({
  version: z.literal(1).default(1),
  nodeName: z.string().min(1).max(80).default("nightjar-node"),
  cameras: z.array(CameraConfig).default([]),
  retention: RetentionConfig.default({}),
  cloud: CloudConfig.default({}),
  backup: BackupConfig.default({}),
  nest: NestConfig.default({}),
  go2rtc: z
    .object({
      apiUrl: z.string().url().default("http://127.0.0.1:1984"),
    })
    .default({}),
  /**
   * Only `recordings` lives here, deliberately.
   *
   * There used to be a `db` alongside it. Nothing ever read it: the database
   * location comes from DB_DIR, decided by whoever launches the process, while
   * this file is written by the process itself. So config.json advertised a
   * database path that was inert, and a reader comparing it against reality
   * would conclude the node was using a database it was not — which is exactly
   * what happened while packaging the Mac app.
   *
   * Zod strips the stale key from existing configs on load, so the field
   * disappears the next time one is written. It is not honoured on the way
   * out either: making it authoritative now would silently relocate the
   * database of any deployment whose leftover value disagreed with DB_DIR.
   *
   * The split is also the right one. Where video is stored is a user choice
   * that changes on a running system; where the node's own state lives is a
   * property of the deployment, fixed before the config is even read.
   */
  paths: z
    .object({
      recordings: z.string().default("/recordings"),
    })
    .default({}),
});
export type NodeConfig = z.infer<typeof NodeConfig>;

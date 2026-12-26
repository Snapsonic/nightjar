import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import type { Database } from "./database.types";

export type { Database, Json } from "./database.types";
export type NightjarClient = SupabaseClient<Database>;

export function createNightjarClient(
  url: string,
  key: string,
  accessToken?: string,
): NightjarClient {
  return createClient<Database>(url, key, {
    auth: { persistSession: false, autoRefreshToken: false },
    // Not a static Authorization header: Realtime re-reads the token from this
    // callback after joining a channel. Without it, newer supabase-js versions
    // send the anon key instead and the server closes the private channel.
    ...(accessToken ? { accessToken: async () => accessToken } : {}),
  });
}

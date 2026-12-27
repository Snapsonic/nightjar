// Minimal Stripe REST client + webhook signature check. No SDK: Nightjar uses
// a handful of endpoints, and this keeps cold starts short.

const API_VERSION = "2025-03-31.basil";

export const stripeConfigured = () => Boolean(Deno.env.get("STRIPE_SECRET_KEY"));

type Params = Record<string, string | number | boolean | undefined>;

export class StripeError extends Error {
  constructor(message: string, readonly status: number, readonly code: string | null) {
    super(message);
  }
}

// deno-lint-ignore no-explicit-any
export async function stripe(method: "GET" | "POST", path: string, params: Params = {}, idempotencyKey?: string): Promise<any> {
  const form = new URLSearchParams();
  for (const [key, value] of Object.entries(params)) {
    if (value !== undefined) form.set(key, String(value));
  }
  // STRIPE_API_BASE exists for local tests against a fake Stripe.
  const base = Deno.env.get("STRIPE_API_BASE") ?? "https://api.stripe.com";
  const res = await fetch(`${base}/v1${path}${method === "GET" && form.size ? `?${form}` : ""}`, {
    method,
    headers: {
      Authorization: `Bearer ${Deno.env.get("STRIPE_SECRET_KEY")}`,
      "Stripe-Version": API_VERSION,
      ...(method === "POST" ? { "Content-Type": "application/x-www-form-urlencoded" } : {}),
      ...(idempotencyKey ? { "Idempotency-Key": idempotencyKey } : {}),
    },
    body: method === "POST" ? form : undefined,
  });
  const body = await res.json().catch(() => null);
  if (!res.ok) {
    throw new StripeError(
      `stripe ${method} ${path}: ${body?.error?.message ?? res.status}`, res.status, body?.error?.code ?? null,
    );
  }
  return body;
}

/** Verifies a Stripe-Signature header: HMAC-SHA256 over `${t}.${rawBody}`. */
export async function verifyStripeSignature(
  rawBody: string,
  header: string | null,
  secret: string,
  nowSec = Math.floor(Date.now() / 1000),
  toleranceSec = 300,
): Promise<boolean> {
  if (!header) return false;
  const parts = header.split(",").map((p) => p.trim().split("=", 2) as [string, string]);
  const t = Number(parts.find(([k]) => k === "t")?.[1]);
  if (!Number.isFinite(t) || Math.abs(nowSec - t) > toleranceSec) return false;
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["verify"],
  );
  const data = new TextEncoder().encode(`${t}.${rawBody}`);
  for (const [k, hex] of parts) {
    if (k !== "v1" || !/^[0-9a-f]{64}$/.test(hex ?? "")) continue;
    const sig = Uint8Array.from(hex.match(/../g)!, (b) => parseInt(b, 16));
    if (await crypto.subtle.verify("HMAC", key, sig, data)) return true; // constant-time
  }
  return false;
}

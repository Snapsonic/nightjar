#!/usr/bin/env node
// Creates everything Nightjar needs in a Stripe account: the Plus and Pro
// products and prices, the customer portal and the webhook. Safe to re-run.
//
//   STRIPE_SECRET_KEY=sk_test_... node scripts/stripe-setup.mjs <supabase-project-ref>
//
// Stores the resulting secrets in the Supabase project; prints no secrets.
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const key = process.env.STRIPE_SECRET_KEY;
const ref = process.argv[2];
if (!key || !/^[a-z]{20}$/.test(ref ?? "")) {
  console.error("usage: STRIPE_SECRET_KEY=sk_... node scripts/stripe-setup.mjs <supabase-project-ref>");
  process.exit(1);
}
const base = process.env.STRIPE_API_BASE ?? "https://api.stripe.com";

async function stripe(method, route, params = {}) {
  const form = new URLSearchParams(params);
  const res = await fetch(`${base}/v1${route}${method === "GET" ? `?${form}` : ""}`, {
    method,
    headers: { Authorization: `Bearer ${key}`, "Stripe-Version": "2025-03-31.basil" },
    body: method === "GET" ? undefined : form,
  });
  const body = await res.json();
  if (!res.ok) throw new Error(`${method} ${route}: ${body.error?.message}`);
  return body;
}

const prices = {};
for (const [id, plan, name, interval, cents] of [
  ["plus", "plus", "Nightjar Plus", "month", 499],
  ["plusYearly", "plus", "Nightjar Plus", "year", 3900],
  ["pro", "pro", "Nightjar Pro", "month", 999],
]) {
  const lookup = `nightjar_${plan}_${interval}ly`;
  let [price] = (await stripe("GET", "/prices", { "lookup_keys[]": lookup, active: "true" })).data;
  price ??= await stripe("POST", "/prices", {
    currency: "usd",
    unit_amount: String(cents),
    "recurring[interval]": interval,
    lookup_key: lookup,
    "metadata[nightjar_plan]": plan,
    // The yearly price belongs to the same product as the monthly one.
    ...(prices[plan] ? { product: prices[plan].product } : { "product_data[name]": name }),
  });
  prices[id] = price;
  console.log(`${name}: $${(price.unit_amount / 100).toFixed(2)}/${interval} (${price.id})`);
}

const portals = (await stripe("GET", "/billing_portal/configurations", { active: "true", limit: "100" })).data;
const existing = portals.find((c) => c.metadata?.nightjar === "1");
// Updated in place on a re-run, so new prices reach the portal.
const portal = await stripe("POST", `/billing_portal/configurations${existing ? `/${existing.id}` : ""}`, {
  "metadata[nightjar]": "1",
  "business_profile[privacy_policy_url]": "https://nightjar.ca/privacy",
  "business_profile[terms_of_service_url]": "https://nightjar.ca/terms",
  "features[invoice_history][enabled]": "true",
  "features[payment_method_update][enabled]": "true",
  "features[subscription_cancel][enabled]": "true",
  "features[subscription_cancel][mode]": "at_period_end",
  "features[subscription_update][enabled]": "true",
  "features[subscription_update][default_allowed_updates][0]": "price",
  "features[subscription_update][proration_behavior]": "always_invoice",
  "features[subscription_update][products][0][product]": prices.plus.product,
  "features[subscription_update][products][0][prices][0]": prices.plus.id,
  "features[subscription_update][products][0][prices][1]": prices.plusYearly.id,
  "features[subscription_update][products][1][product]": prices.pro.product,
  "features[subscription_update][products][1][prices][0]": prices.pro.id,
});
console.log(`Customer portal: ${portal.id}`);

// Stripe reveals a webhook's signing secret only at creation, so replace ours.
const url = `https://${ref}.supabase.co/functions/v1/stripe-webhook`;
const old = (await stripe("GET", "/webhook_endpoints", { limit: "100" })).data.filter((w) => w.url === url);
const hook = await stripe("POST", "/webhook_endpoints", {
  url,
  description: "Nightjar subscriptions",
  "enabled_events[0]": "checkout.session.completed",
  "enabled_events[1]": "customer.subscription.created",
  "enabled_events[2]": "customer.subscription.updated",
  "enabled_events[3]": "customer.subscription.deleted",
});

const dir = mkdtempSync(path.join(tmpdir(), "nightjar-stripe-"));
try {
  const file = path.join(dir, "secrets.env");
  writeFileSync(
    file,
    `STRIPE_SECRET_KEY=${key}\nSTRIPE_WEBHOOK_SECRET=${hook.secret}\nSTRIPE_PORTAL_CONFIG=${portal.id}\n`,
    { mode: 0o600 },
  );
  const out = spawnSync("npx", ["supabase", "secrets", "set", "--project-ref", ref, "--env-file", file], {
    stdio: ["ignore", "ignore", "inherit"],
  });
  if (out.status !== 0) {
    await stripe("DELETE", `/webhook_endpoints/${hook.id}`);
    throw new Error("could not store the secrets in Supabase; nothing was switched on");
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}
for (const w of old) await stripe("DELETE", `/webhook_endpoints/${w.id}`);
console.log(`Webhook: ${url}\nPaid plans are on (${key.includes("_live_") ? "LIVE" : "test"} mode).`);

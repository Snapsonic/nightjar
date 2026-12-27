#!/usr/bin/env node
// Creates everything Nightjar needs in a Stripe account: the Plus and Pro
// products and prices, the customer portal and the webhook. Safe to re-run.
//
//   node scripts/stripe-setup.mjs <supabase-project-ref>
//
// Asks for the Stripe secret key without showing it, then asks you to confirm.
//
// Stores the resulting secrets in the Supabase project; prints no secrets.
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const ref = process.argv[2];
if (!/^[a-z]{20}$/.test(ref ?? "")) {
  console.error("usage: node scripts/stripe-setup.mjs <supabase-project-ref>");
  process.exit(1);
}
if (!process.stdin.isTTY || !process.stdout.isTTY) {
  console.error("Run this yourself in a terminal: it asks for a key and a confirmation.");
  process.exit(1);
}

// Raw mode goes on before the question is shown, so a pasted key is never echoed.
function ask(question, hidden = false) {
  const { stdin, stdout } = process;
  return new Promise((resolve) => {
    let answer = "";
    stdin.setRawMode(true);
    stdin.setEncoding("utf8");
    const onData = (text) => {
      // Terminals wrap pasted text in these markers.
      for (const ch of text.replace(/\x1b\[20[01]~/g, "")) {
        if (ch === "\r" || ch === "\n") {
          stdin.off("data", onData);
          stdin.setRawMode(false);
          stdin.pause();
          stdout.write("\n");
          resolve(answer.trim());
          return;
        }
        if (ch === "\x03") {
          stdin.setRawMode(false);
          stdout.write("\nNothing was changed.\n");
          process.exit(130);
        }
        if (ch === "\x7f" || ch === "\b") {
          if (answer && !hidden) stdout.write("\b \b");
          answer = answer.slice(0, -1);
        } else if (ch >= " ") {
          answer += ch;
          if (!hidden) stdout.write(ch);
        }
      }
    };
    stdin.on("data", onData);
    stdin.resume();
    stdout.write(question);
  });
}

const key = await ask("Stripe secret key (hidden as you paste): ", true);
const mode = /^(sk|rk)_(test|live)_\w+$/.exec(key)?.[2];
if (!mode) {
  console.error("That isn't a Stripe secret key. It starts with sk_test_ or sk_live_ (not pk_).");
  process.exit(1);
}
console.log(
  mode === "live"
    ? "LIVE key: customers will be charged real money."
    : "Test key: no real money moves, but anyone can get a paid plan with Stripe's test card.",
);
if ((await ask(`Turn on ${mode} payments for Supabase project ${ref}? Type yes: `)) !== "yes") {
  console.log("Nothing was changed.");
  process.exit(0);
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

// Stripe needs a tax category to work out sales tax, and refuses checkouts
// without one when the account uses Managed Payments.
const TAX_CODE = "txcd_10103000"; // Software as a service, personal use

const prices = {};
// The last column is the fixed Canadian price; without one Stripe converts the
// US price and adds a fee.
for (const [id, plan, name, interval, cents, cadCents] of [
  ["plus", "plus", "Nightjar Plus", "month", 499, 699],
  ["plusYearly", "plus", "Nightjar Plus", "year", 3900, 5499],
  ["pro", "pro", "Nightjar Pro", "month", 999, 1399],
]) {
  const lookup = `nightjar_${plan}_${interval}ly`;
  let [price] = (await stripe("GET", "/prices", { "lookup_keys[]": lookup, active: "true" })).data;
  price ??= await stripe("POST", "/prices", {
    currency: "usd",
    unit_amount: String(cents),
    "recurring[interval]": interval,
    lookup_key: lookup,
    tax_behavior: "exclusive",
    "metadata[nightjar_plan]": plan,
    // The yearly price belongs to the same product as the monthly one.
    ...(prices[plan] ? { product: prices[plan].product } : { "product_data[name]": name }),
  });
  // Also repairs prices made by an earlier run of this script.
  if (price.tax_behavior === "unspecified") {
    price = await stripe("POST", `/prices/${price.id}`, { tax_behavior: "exclusive" });
  }
  await stripe("POST", `/prices/${price.id}`, {
    "currency_options[cad][unit_amount]": String(cadCents),
    "currency_options[cad][tax_behavior]": "exclusive",
  });
  await stripe("POST", `/products/${price.product}`, {
    tax_code: TAX_CODE,
    // Card statements say Nightjar even if the Stripe account belongs to another business.
    statement_descriptor: "NIGHTJAR",
  });
  prices[id] = price;
  console.log(`${name}: $${(price.unit_amount / 100).toFixed(2)}/${interval}, CA$${(cadCents / 100).toFixed(2)} in Canada (${price.id})`);
}

const portals = (await stripe("GET", "/billing_portal/configurations", { active: "true", limit: "100" })).data;
const existing = portals.find((c) => c.metadata?.nightjar === "1");
// Updated in place on a re-run, so new prices reach the portal.
const portal = await stripe("POST", `/billing_portal/configurations${existing ? `/${existing.id}` : ""}`, {
  "metadata[nightjar]": "1",
  // Stripe shows the account's own name and logo here; this line is all we can set.
  "business_profile[headline]": "Nightjar, a department of Snapsonic",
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
  "enabled_events[4]": "invoice.paid", // sends the receipt
});

const dir = mkdtempSync(path.join(tmpdir(), "nightjar-stripe-"));
try {
  const file = path.join(dir, "secrets.env");
  writeFileSync(
    file,
    `STRIPE_SECRET_KEY=${key}\nSTRIPE_WEBHOOK_SECRET=${hook.secret}\nSTRIPE_PORTAL_CONFIG=${portal.id}\n`,
    { mode: 0o600 },
  );
  // --yes: the person running this confirmed above.
  const out = spawnSync("npx", ["supabase", "secrets", "set", `--remote=${ref}`, "--env-file", file, "--yes"], {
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
console.log(`Webhook: ${url}\nPaid plans are on (${mode} mode).`);

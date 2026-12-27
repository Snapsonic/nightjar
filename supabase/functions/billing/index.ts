// Signed-in customers start a checkout or open Stripe's billing portal.
//   { action: "status" }                          -> { enabled }
//   { action: "checkout", plan: "plus" | "plus_yearly" | "pro" }  -> { url }
//   { action: "portal" }                          -> { url }
// Nothing here changes a plan: only the stripe-webhook function does that,
// once Stripe confirms the payment.
import { adminClient, callerClient, handleOptions, json } from "../_shared/util.ts";
import { stripe, stripeConfigured } from "../_shared/stripe.ts";

const settingsUrl = () => `${Deno.env.get("NIGHTJAR_APP_URL") ?? "https://app.nightjar.ca"}/settings`;

/** What a customer can buy -> the Stripe price's lookup key. */
const PRICES: Record<string, string> = {
  plus: "nightjar_plus_monthly",
  plus_yearly: "nightjar_plus_yearly",
  pro: "nightjar_pro_monthly",
};

/** Statuses where Stripe still has a live subscription to manage. */
const LIVE = new Set(["active", "trialing", "past_due", "unpaid", "paused"]);

Deno.serve(async (req) => {
  const options = handleOptions(req);
  if (options) return options;

  const { data: auth } = await callerClient(req).auth.getUser();
  const user = auth?.user;
  // Recorders sign in too; only people may manage billing.
  if (!user || user.app_metadata?.node_id) return json({ error: "Sign in to manage your plan." }, 401);

  const { action, plan } = await req.json().catch(() => ({}));
  if (action === "status") return json({ enabled: stripeConfigured() });
  if (!stripeConfigured()) return json({ error: "Paid plans aren't open yet." }, 503);

  const admin = adminClient();
  const { data: sub, error } = await admin
    .from("subscriptions")
    .select("status, stripe_customer_id, stripe_subscription_id")
    .eq("owner_id", user.id)
    .maybeSingle();
  if (error || !sub) {
    console.error("billing: subscription lookup failed", error?.message);
    return json({ error: "Could not load your plan. Try again." }, 500);
  }

  try {
    const openPortal = async () => {
      const session = await stripe("POST", "/billing_portal/sessions", {
        customer: sub.stripe_customer_id,
        return_url: settingsUrl(),
        configuration: Deno.env.get("STRIPE_PORTAL_CONFIG") || undefined,
      });
      return json({ url: session.url });
    };

    if (action === "portal") {
      if (!sub.stripe_customer_id) return json({ error: "You don't have a paid plan yet." }, 400);
      return await openPortal();
    }
    if (action !== "checkout" || typeof plan !== "string" || !Object.hasOwn(PRICES, plan)) {
      return json({ error: "Unknown request." }, 400);
    }

    // An existing subscriber changes plan in the portal; a second checkout
    // would bill them twice.
    if (sub.stripe_subscription_id && LIVE.has(sub.status)) return await openPortal();

    let customer = sub.stripe_customer_id as string | null;
    if (!customer) {
      const created = await stripe("POST", "/customers", {
        email: user.email,
        "metadata[owner_id]": user.id,
      }, `nightjar-customer-${user.id}`);
      customer = created.id as string;
      const { error: saveError } = await admin
        .from("subscriptions").update({ stripe_customer_id: customer }).eq("owner_id", user.id);
      if (saveError) throw new Error(`save customer: ${saveError.message}`);
    } else {
      // Payment may have finished moments ago, before its webhook arrived.
      const existing = await stripe("GET", "/subscriptions", { customer, status: "all", limit: 10 });
      if (existing.data.some((s: { status: string }) => LIVE.has(s.status))) return await openPortal();
      // Close checkouts left open in other tabs so only one can be paid.
      const open = await stripe("GET", "/checkout/sessions", { customer, status: "open", limit: 10 });
      for (const s of open.data) await stripe("POST", `/checkout/sessions/${s.id}/expire`);
    }

    const prices = await stripe("GET", "/prices", {
      "lookup_keys[]": PRICES[plan], active: true, limit: 1,
    });
    const price = prices.data[0]?.id;
    if (!price) throw new Error(`no active price for ${plan}`);

    const session = await stripe("POST", "/checkout/sessions", {
      mode: "subscription",
      customer,
      client_reference_id: user.id,
      "line_items[0][price]": price,
      "line_items[0][quantity]": 1,
      "subscription_data[metadata][owner_id]": user.id,
      // The Stripe account may belong to another business, so name ourselves.
      "branding_settings[display_name]": "Nightjar",
      "branding_settings[icon][type]": "url",
      "branding_settings[icon][url]": "https://app.nightjar.ca/icon-512.png",
      "custom_text[submit][message]": "Nightjar and Magpipe are both run by Snapsonic.",
      success_url: `${settingsUrl()}?billing=success`,
      cancel_url: settingsUrl(),
    });
    return json({ url: session.url });
  } catch (err) {
    console.error("billing:", err instanceof Error ? err.message : err);
    return json({ error: "Could not reach the payment provider. Try again in a minute." }, 502);
  }
});

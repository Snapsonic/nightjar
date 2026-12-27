// Signed-in customers buy, change and cancel their plan, and read invoices.
//   { action: "status" }                -> { enabled }
//   { action: "checkout", plan }        -> { url }   Stripe's checkout page
//   { action: "manage" }                -> { current, currency, prices, invoices }
//   { action: "preview", plan }         -> { dueNow, credit, currency, at }
//   { action: "change", plan, at }      -> { ok } or { url } if the bank must approve
//   { action: "cancel" | "resume" }     -> { ok }
//   { action: "card" }                  -> { url }   a Stripe page that saves a new card
//   { action: "portal" }                -> { url }   Stripe's full billing page
//   { action: "invoice", id }           -> the invoice
// A plan is "plus", "plus_yearly" or "pro".
//
// A plan only ever changes to what Stripe says it is: here for changes made in
// Nightjar, and in stripe-webhook for everything else (payments, renewals).
import { adminClient, appUrl, callerClient, handleOptions, json } from "../_shared/util.ts";
import { stripe, stripeConfigured, StripeError } from "../_shared/stripe.ts";
import { type NightjarSubscription, readSubscription, saveSubscription } from "../_shared/subscription.ts";

const settingsUrl = () => `${appUrl()}/settings`;

/** What a customer can buy -> the Stripe price's lookup key. */
const PRICES: Record<string, string> = {
  plus: "nightjar_plus_monthly",
  plus_yearly: "nightjar_plus_yearly",
  pro: "nightjar_pro_monthly",
};

/** The Stripe account may belong to another business, so checkout names us. */
const BRANDING = {
  "branding_settings[display_name]": "Nightjar",
  "branding_settings[icon][type]": "url",
  "branding_settings[icon][url]": "https://app.nightjar.ca/icon-512.png",
  "custom_text[submit][message]": "A department of Snapsonic",
};

/** Statuses where Stripe still has a live subscription to manage. */
const LIVE = new Set(["active", "trialing", "past_due", "unpaid", "paused"]);

/** Something the customer can act on; the message is shown to them. */
class CustomerError extends Error {
  constructor(message: string, readonly status = 400) {
    super(message);
  }
}

interface Account {
  status: string;
  stripe_customer_id: string | null;
  stripe_subscription_id: string | null;
}

// deno-lint-ignore no-explicit-any
type StripeObject = any;

/** The caller's own subscription, checked against what Stripe has on it. */
async function loadSubscription(
  account: Account, userId: string,
): Promise<{ sub: StripeObject; ours: NightjarSubscription }> {
  if (!account.stripe_subscription_id) throw new CustomerError("You don't have a paid plan yet.");
  const sub = await stripe("GET", `/subscriptions/${account.stripe_subscription_id}`);
  const ours = readSubscription(sub);
  // The key can reach every subscription in the Stripe account, so never act
  // on one that isn't this customer's.
  if (!ours || ours.owner !== userId || ours.customer !== account.stripe_customer_id) {
    throw new Error(`subscription ${sub.id} does not belong to ${userId}`);
  }
  if (!LIVE.has(sub.status)) throw new CustomerError("Your plan has ended. Refresh this page to choose a new one.", 409);
  return { sub, ours };
}

async function priceId(plan: unknown): Promise<string> {
  if (typeof plan !== "string" || !Object.hasOwn(PRICES, plan)) throw new CustomerError("Unknown plan.");
  const prices = await stripe("GET", "/prices", { "lookup_keys[]": PRICES[plan], active: true, limit: 1 });
  const id = prices.data[0]?.id;
  if (!id) throw new Error(`no active price for ${plan}`);
  return id;
}

/** Only a paid-up plan that will renew can be switched. */
function assertSwitchable(sub: StripeObject, ours: NightjarSubscription) {
  if (sub.status !== "active" && sub.status !== "trialing") {
    throw new CustomerError("Update your card before changing plans.", 409);
  }
  if (ours.ending) throw new CustomerError("Your plan is set to end. Keep it first, then change it.", 409);
}

Deno.serve(async (req) => {
  const options = handleOptions(req);
  if (options) return options;

  const { data: auth } = await callerClient(req).auth.getUser();
  const user = auth?.user;
  // Recorders sign in too; only people may manage billing.
  if (!user || user.app_metadata?.node_id) return json({ error: "Sign in to manage your plan." }, 401);

  const { action, plan, id, at } = await req.json().catch(() => ({}));
  if (action === "status") return json({ enabled: stripeConfigured() });
  if (!stripeConfigured()) return json({ error: "Paid plans aren't open yet." }, 503);

  const admin = adminClient();
  const { data: account, error } = await admin
    .from("subscriptions")
    .select("status, stripe_customer_id, stripe_subscription_id")
    .eq("owner_id", user.id)
    .maybeSingle();
  if (error || !account) {
    console.error("billing: subscription lookup failed", error?.message);
    return json({ error: "Could not load your plan. Try again." }, 500);
  }

  const openPortal = async (extra: Record<string, string> = {}) => {
    const session = await stripe("POST", "/billing_portal/sessions", {
      customer: account.stripe_customer_id,
      return_url: settingsUrl(),
      configuration: Deno.env.get("STRIPE_PORTAL_CONFIG") || undefined,
      ...extra,
    });
    return json({ url: session.url });
  };

  // Checkout ties the card to the subscription, but Stripe's portal changes the
  // customer's default card, which a tied card overrides. Move it across first
  // or a new card would never be charged.
  const untieCard = async (sub: StripeObject) => {
    const card = typeof sub.default_payment_method === "string"
      ? sub.default_payment_method : sub.default_payment_method?.id;
    if (!card) return;
    await stripe("POST", `/customers/${account.stripe_customer_id}`, {
      "invoice_settings[default_payment_method]": card,
    });
    await stripe("POST", `/subscriptions/${sub.id}`, { default_payment_method: "" });
  };

  try {
    switch (action) {
      case "manage": {
        if (!account.stripe_customer_id) throw new CustomerError("You don't have a paid plan yet.");
        const [sub, prices, invoices] = await Promise.all([
          account.stripe_subscription_id
            ? stripe("GET", `/subscriptions/${account.stripe_subscription_id}`) : null,
          stripe("GET", "/prices", {
            "lookup_keys[0]": PRICES.plus, "lookup_keys[1]": PRICES.plus_yearly, "lookup_keys[2]": PRICES.pro,
            active: true, "expand[]": "data.currency_options",
          }),
          stripe("GET", "/invoices", { customer: account.stripe_customer_id, limit: 24 }),
        ]);
        const ours = sub ? readSubscription(sub) : null;
        const currency = sub?.currency ?? "usd";
        const planOf = (key: string | null) =>
          Object.keys(PRICES).find((name) => PRICES[name] === key) ?? null;
        return json({
          current: ours?.owner === user.id ? planOf(ours.lookupKey) : null,
          currency,
          prices: Object.fromEntries(prices.data.flatMap((p: StripeObject) => {
            const amount = p.currency_options?.[currency]?.unit_amount;
            const name = planOf(p.lookup_key);
            return name && typeof amount === "number" ? [[name, amount]] : [];
          })),
          invoices: invoices.data
            .filter((i: StripeObject) => i.status === "paid" || i.status === "open")
            .map((i: StripeObject) => ({
              id: i.id, date: i.created, total: i.total, currency: i.currency, paid: i.status === "paid",
            })),
        });
      }

      case "invoice": {
        if (typeof id !== "string" || !/^in_\w+$/.test(id)) throw new CustomerError("Invoice not found.", 404);
        const inv = await stripe("GET", `/invoices/${id}`).catch((err) => {
          if (err instanceof StripeError && err.status === 404) return null;
          throw err;
        });
        const customer = typeof inv?.customer === "string" ? inv.customer : inv?.customer?.id;
        if (!inv || !customer || customer !== account.stripe_customer_id || inv.status === "draft") {
          throw new CustomerError("Invoice not found.", 404);
        }
        return json({
          number: inv.number ?? null,
          status: inv.status,
          date: inv.status_transitions?.paid_at ?? inv.created,
          email: inv.customer_email ?? null,
          currency: inv.currency,
          lines: inv.lines.data.map((l: StripeObject) => ({
            description: l.description ?? "Nightjar",
            amount: l.amount,
            from: l.period?.start ?? null,
            to: l.period?.end ?? null,
          })),
          subtotal: inv.subtotal,
          tax: (inv.total_taxes ?? []).reduce((sum: number, t: { amount: number }) => sum + t.amount, 0),
          total: inv.total,
          due: inv.amount_due,
          paid: inv.amount_paid,
        });
      }

      case "preview": {
        const { sub, ours } = await loadSubscription(account, user.id);
        assertSwitchable(sub, ours);
        const price = await priceId(plan);
        if (price === ours.priceId) throw new CustomerError("You're already on that plan.", 409);
        const now = Math.floor(Date.now() / 1000);
        const preview = await stripe("POST", "/invoices/create_preview", {
          customer: account.stripe_customer_id!,
          subscription: sub.id,
          "subscription_details[items][0][id]": ours.itemId,
          "subscription_details[items][0][price]": price,
          "subscription_details[proration_behavior]": "always_invoice",
          "subscription_details[proration_date]": now,
        });
        return json({
          dueNow: preview.amount_due,
          credit: Math.max(0, -preview.total),
          currency: preview.currency,
          at: now,
        });
      }

      case "change": {
        const { sub, ours } = await loadSubscription(account, user.id);
        assertSwitchable(sub, ours);
        const price = await priceId(plan);
        if (price === ours.priceId) {
          await saveSubscription(sub, ours);
          return json({ ok: true });
        }
        // Charge what the preview showed, as long as it was shown recently.
        const now = Math.floor(Date.now() / 1000);
        const quoted = Number.isInteger(at) && at <= now && at > now - 3600 ? at : undefined;
        if (quoted === undefined) throw new CustomerError("That price is out of date. Try again.", 409);
        let updated;
        try {
          updated = await stripe("POST", `/subscriptions/${sub.id}`, {
            "items[0][id]": ours.itemId,
            "items[0][price]": price,
            proration_behavior: "always_invoice",
            proration_date: quoted,
            // A failed payment leaves the plan as it was.
            payment_behavior: "error_if_incomplete",
          });
        } catch (err) {
          if (!(err instanceof StripeError) || err.status !== 402) throw err;
          if (/requires_action|authentication_required/.test(err.code ?? "")) {
            // The bank wants the customer's approval, which only Stripe's page can ask for.
            return await openPortal({
              "flow_data[type]": "subscription_update_confirm",
              "flow_data[subscription_update_confirm][subscription]": sub.id,
              "flow_data[subscription_update_confirm][items][0][id]": ours.itemId,
              "flow_data[subscription_update_confirm][items][0][price]": price,
              "flow_data[after_completion][type]": "redirect",
              "flow_data[after_completion][redirect][return_url]": settingsUrl(),
            });
          }
          throw new CustomerError("Your card was declined, so your plan hasn't changed. Change your card and try again.", 402);
        }
        await saveSubscription(updated, readSubscription(updated)!);
        return json({ ok: true });
      }

      case "cancel":
      case "resume": {
        const { sub, ours } = await loadSubscription(account, user.id);
        const updated = ours.ending === (action === "cancel")
          ? sub
          : await stripe("POST", `/subscriptions/${sub.id}`,
            action === "cancel" ? { cancel_at_period_end: true }
              : sub.cancel_at_period_end ? { cancel_at_period_end: false } : { cancel_at: "" });
        await saveSubscription(updated, readSubscription(updated)!);
        return json({ ok: true });
      }

      case "card": {
        const { sub } = await loadSubscription(account, user.id);
        // Checkout can save a card without charging it and, unlike the portal,
        // shows our name. stripe-webhook puts the saved card on the plan.
        const session = await stripe("POST", "/checkout/sessions", {
          mode: "setup",
          customer: account.stripe_customer_id!,
          currency: sub.currency,
          "payment_method_types[0]": "card",
          "payment_method_types[1]": "link",
          "metadata[nightjar_subscription]": sub.id,
          ...BRANDING,
          success_url: `${settingsUrl()}?billing=card`,
          cancel_url: settingsUrl(),
        });
        return json({ url: session.url });
      }

      // For a failed payment: there the customer can also pay what they owe.
      case "portal": {
        const { sub } = await loadSubscription(account, user.id);
        await untieCard(sub);
        return await openPortal();
      }

      case "checkout": {
        const price = await priceId(plan);
        // A second checkout would bill an existing subscriber twice.
        if (account.stripe_subscription_id && LIVE.has(account.status)) return json({ url: settingsUrl() });

        let customer = account.stripe_customer_id;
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
          if (existing.data.some((s: { status: string }) => LIVE.has(s.status))) {
            return json({ url: `${settingsUrl()}?billing=success` });
          }
          // Close checkouts left open in other tabs so only one can be paid.
          const open = await stripe("GET", "/checkout/sessions", { customer, status: "open", limit: 10 });
          for (const s of open.data) await stripe("POST", `/checkout/sessions/${s.id}/expire`);
        }

        const session = await stripe("POST", "/checkout/sessions", {
          mode: "subscription",
          customer,
          client_reference_id: user.id,
          "line_items[0][price]": price,
          "line_items[0][quantity]": 1,
          "subscription_data[metadata][owner_id]": user.id,
          ...BRANDING,
          success_url: `${settingsUrl()}?billing=success`,
          cancel_url: settingsUrl(),
        });
        return json({ url: session.url });
      }

      default:
        return json({ error: "Unknown request." }, 400);
    }
  } catch (err) {
    if (err instanceof CustomerError) return json({ error: err.message }, err.status);
    console.error("billing:", err instanceof Error ? err.message : err);
    return json({ error: "Could not reach the payment provider. Try again in a minute." }, 502);
  }
});

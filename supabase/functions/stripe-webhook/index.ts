// Stripe -> subscriptions. Stripe calls this whenever a subscription starts,
// renews, fails to pay, changes plan or ends. Authenticated by signature.
//
// The event is only a hint that something changed: the subscription is read
// back from Stripe, so late, repeated or out-of-order events all end in the
// same, current state. Any failure returns 500 and Stripe retries for days.
//
// A paid invoice sends the customer a receipt, and a newly saved card is put on
// the subscription; neither changes the plan.
import { adminClient, appUrl, json } from "../_shared/util.ts";
import { sendReceipt } from "../_shared/receipt.ts";
import { stripe, verifyStripeSignature } from "../_shared/stripe.ts";
import { readSubscription, saveSubscription } from "../_shared/subscription.ts";

Deno.serve(async (req) => {
  const secret = Deno.env.get("STRIPE_WEBHOOK_SECRET");
  if (!secret) return json({ error: "not configured" }, 503);
  const raw = await req.text();
  if (!(await verifyStripeSignature(raw, req.headers.get("stripe-signature"), secret))) {
    return json({ error: "bad signature" }, 400);
  }

  try {
    const event = JSON.parse(raw);
    const object = event.data?.object ?? {};
    const isInvoice = event.type === "invoice.paid";
    const subscriptionId = event.type === "checkout.session.completed"
      // "Change card" in Nightjar opens a checkout that only saves a card.
      ? object.subscription ?? object.metadata?.nightjar_subscription
      : isInvoice
      // Older Stripe API versions put it on the invoice itself.
      ? object.parent?.subscription_details?.subscription ?? object.subscription
      : String(event.type).startsWith("customer.subscription.") ? object.id : null;
    if (typeof subscriptionId !== "string") return json({ result: "ignored" });

    const sub = await stripe("GET", `/subscriptions/${encodeURIComponent(subscriptionId)}`);
    const ours = readSubscription(sub);
    if (!ours) return json({ result: "ignored" });

    if (event.type === "checkout.session.completed" && object.mode === "setup") {
      if (object.customer !== ours.customer) return json({ result: "ignored" });
      if (sub.status === "canceled" || sub.status === "incomplete_expired") return json({ result: "plan ended" });
      const setup = await stripe("GET", `/setup_intents/${object.setup_intent}`);
      if (typeof setup.payment_method !== "string") throw new Error(`no card on ${object.setup_intent}`);
      await stripe("POST", `/subscriptions/${sub.id}`, { default_payment_method: setup.payment_method });
      return json({ result: "card changed" });
    }

    if (isInvoice) {
      if (!(object.amount_paid > 0) || !object.customer_email) return json({ result: "no receipt" });
      // Stripe can send the same event twice. The customer record remembers the
      // latest receipt straight away; sendReceipt() catches older repeats, which
      // Postmark's search only shows after a short delay.
      const customer = await stripe("GET", `/customers/${ours.customer}`);
      if (customer.metadata?.nightjar_receipt === object.id) return json({ result: "receipt duplicate" });
      const { data: profile } = await adminClient()
        .from("profiles").select("timezone").eq("id", ours.owner).maybeSingle();
      const ending = ours.ending || sub.status === "canceled";
      const result = await sendReceipt(object.customer_email, object.id, {
        plan: ours.plan,
        first: object.billing_reason === "subscription_create",
        amount: object.amount_paid,
        tax: (object.total_taxes ?? []).reduce((sum: number, t: { amount: number }) => sum + t.amount, 0),
        currency: object.currency,
        paidAt: new Date((object.status_transitions?.paid_at ?? event.created) * 1000),
        renewsAt: ours.periodEnd && !ending ? new Date(ours.periodEnd * 1000) : null,
        number: object.number ?? null,
        url: `${appUrl()}/invoices/${object.id}`,
        timeZone: profile?.timezone ?? null,
      });
      // The receipt is out, so a failure here must not make Stripe retry.
      await stripe("POST", `/customers/${ours.customer}`, { "metadata[nightjar_receipt]": object.id })
        .catch((err) => console.error("stripe-webhook: receipt not recorded:", err.message));
      return json({ result: `receipt ${result}` });
    }

    const result = await saveSubscription(sub, ours);
    if (result === "no_account") console.error(`stripe-webhook: ${sub.id} belongs to a deleted account`);
    return json({ result });
  } catch (err) {
    console.error("stripe-webhook:", err instanceof Error ? err.message : err);
    return json({ error: "failed" }, 500);
  }
});

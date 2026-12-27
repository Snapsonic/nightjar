// Stripe -> subscriptions. Stripe calls this whenever a subscription starts,
// renews, fails to pay, changes plan or ends. Authenticated by signature.
//
// The event is only a hint that something changed: the subscription is read
// back from Stripe, so late, repeated or out-of-order events all end in the
// same, current state. Any failure returns 500 and Stripe retries for days.
//
// A paid invoice sends the customer a receipt; it never changes the plan.
import { adminClient, json } from "../_shared/util.ts";
import { sendReceipt } from "../_shared/receipt.ts";
import { stripe, verifyStripeSignature } from "../_shared/stripe.ts";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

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
      ? object.subscription
      : isInvoice
      // Older Stripe API versions put it on the invoice itself.
      ? object.parent?.subscription_details?.subscription ?? object.subscription
      : String(event.type).startsWith("customer.subscription.") ? object.id : null;
    if (typeof subscriptionId !== "string") return json({ result: "ignored" });

    const sub = await stripe("GET", `/subscriptions/${encodeURIComponent(subscriptionId)}`);
    const item = sub.items?.data?.[0];
    const plan = item?.price?.metadata?.nightjar_plan;
    const owner = sub.metadata?.owner_id;
    // The Stripe account may sell other things; those are not ours to handle.
    if ((plan !== "plus" && plan !== "pro") || !UUID.test(owner ?? "")) return json({ result: "ignored" });

    const periodEnd = item.current_period_end ?? sub.current_period_end;

    if (isInvoice) {
      if (!(object.amount_paid > 0) || !object.customer_email) return json({ result: "no receipt" });
      // Stripe can send the same event twice. The customer record remembers the
      // latest receipt straight away; sendReceipt() catches older repeats, which
      // Postmark's search only shows after a short delay.
      const customerId = typeof sub.customer === "string" ? sub.customer : sub.customer.id;
      const customer = await stripe("GET", `/customers/${customerId}`);
      if (customer.metadata?.nightjar_receipt === object.id) return json({ result: "receipt duplicate" });
      const { data: profile } = await adminClient()
        .from("profiles").select("timezone").eq("id", owner).maybeSingle();
      const ending = sub.cancel_at_period_end || sub.cancel_at || sub.status === "canceled";
      const result = await sendReceipt(object.customer_email, object.id, {
        plan,
        first: object.billing_reason === "subscription_create",
        amount: object.amount_paid,
        tax: (object.total_taxes ?? []).reduce((sum: number, t: { amount: number }) => sum + t.amount, 0),
        currency: object.currency,
        paidAt: new Date((object.status_transitions?.paid_at ?? event.created) * 1000),
        renewsAt: periodEnd && !ending ? new Date(periodEnd * 1000) : null,
        number: object.number ?? null,
        url: object.hosted_invoice_url ?? null,
        timeZone: profile?.timezone ?? null,
      });
      // The receipt is out, so a failure here must not make Stripe retry.
      await stripe("POST", `/customers/${customerId}`, { "metadata[nightjar_receipt]": object.id })
        .catch((err) => console.error("stripe-webhook: receipt not recorded:", err.message));
      return json({ result: `receipt ${result}` });
    }

    const { data, error } = await adminClient().rpc("apply_stripe_subscription", {
      p_owner: owner,
      p_customer: typeof sub.customer === "string" ? sub.customer : sub.customer.id,
      p_subscription: sub.id,
      p_plan: plan,
      p_status: sub.status,
      p_period_end: periodEnd ? new Date(periodEnd * 1000).toISOString() : null,
      p_cancel_at_period_end: Boolean(sub.cancel_at_period_end || sub.cancel_at),
    });
    if (error) throw new Error(error.message);
    if (data === "no_account") console.error(`stripe-webhook: ${sub.id} belongs to a deleted account`);
    return json({ result: data });
  } catch (err) {
    console.error("stripe-webhook:", err instanceof Error ? err.message : err);
    return json({ error: "failed" }, 500);
  }
});

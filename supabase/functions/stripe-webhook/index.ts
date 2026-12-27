// Stripe -> subscriptions. Stripe calls this whenever a subscription starts,
// renews, fails to pay, changes plan or ends. Authenticated by signature.
//
// The event is only a hint that something changed: the subscription is read
// back from Stripe, so late, repeated or out-of-order events all end in the
// same, current state. Any failure returns 500 and Stripe retries for days.
import { adminClient, json } from "../_shared/util.ts";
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
    const subscriptionId = event.type === "checkout.session.completed"
      ? object.subscription
      : String(event.type).startsWith("customer.subscription.") ? object.id : null;
    if (typeof subscriptionId !== "string") return json({ result: "ignored" });

    const sub = await stripe("GET", `/subscriptions/${encodeURIComponent(subscriptionId)}`);
    const item = sub.items?.data?.[0];
    const plan = item?.price?.metadata?.nightjar_plan;
    const owner = sub.metadata?.owner_id;
    // The Stripe account may sell other things; those are not ours to handle.
    if ((plan !== "plus" && plan !== "pro") || !UUID.test(owner ?? "")) return json({ result: "ignored" });

    const periodEnd = item.current_period_end ?? sub.current_period_end;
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

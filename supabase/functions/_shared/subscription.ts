// Reading a Stripe subscription as a Nightjar plan, and saving it.
import { adminClient } from "./util.ts";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export interface NightjarSubscription {
  owner: string;
  customer: string;
  plan: "plus" | "pro";
  itemId: string;
  priceId: string;
  /** Which of our prices it is on, such as nightjar_plus_yearly. */
  lookupKey: string | null;
  /** Unix seconds. */
  periodEnd: number | null;
  ending: boolean;
}

/** Null when it isn't ours: the Stripe account may sell other things too. */
// deno-lint-ignore no-explicit-any
export function readSubscription(sub: any): NightjarSubscription | null {
  const item = sub.items?.data?.[0];
  const plan = item?.price?.metadata?.nightjar_plan;
  const owner = sub.metadata?.owner_id;
  if ((plan !== "plus" && plan !== "pro") || !UUID.test(owner ?? "")) return null;
  return {
    owner,
    customer: typeof sub.customer === "string" ? sub.customer : sub.customer.id,
    plan,
    itemId: item.id,
    priceId: item.price.id,
    lookupKey: item.price.lookup_key ?? null,
    periodEnd: item.current_period_end ?? sub.current_period_end ?? null,
    ending: Boolean(sub.cancel_at_period_end || sub.cancel_at),
  };
}

/** Copies Stripe's current state of a subscription into the account's plan. */
// deno-lint-ignore no-explicit-any
export async function saveSubscription(sub: any, ours: NightjarSubscription): Promise<string> {
  const { data, error } = await adminClient().rpc("apply_stripe_subscription", {
    p_owner: ours.owner,
    p_customer: ours.customer,
    p_subscription: sub.id,
    p_plan: ours.plan,
    p_status: sub.status,
    p_period_end: ours.periodEnd ? new Date(ours.periodEnd * 1000).toISOString() : null,
    p_cancel_at_period_end: ours.ending,
  });
  if (error) throw new Error(error.message);
  return data;
}

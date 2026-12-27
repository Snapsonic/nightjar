"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useCallback, useEffect, useState } from "react";
import { z } from "zod";
import { callEdgeFunction } from "@/lib/edge";
import { formatMoney } from "@/lib/money";

const PLANS = {
  plus: { name: "Plus", label: "Plus, paid monthly", per: "a month", keeps: "30 days, up to 50 GB" },
  plus_yearly: { name: "Plus", label: "Plus, paid yearly", per: "a year", keeps: "30 days, up to 50 GB" },
  pro: { name: "Pro", label: "Pro, paid monthly", per: "a month", keeps: "60 days, up to 100 GB" },
} as const;
type PlanId = keyof typeof PLANS;
const PLAN_IDS = Object.keys(PLANS) as PlanId[];

const manageSchema = z.object({
  current: z.enum(["plus", "plus_yearly", "pro"]).nullable(),
  currency: z.string(),
  prices: z.record(z.string(), z.number()),
  invoices: z.array(
    z.object({ id: z.string(), date: z.number(), total: z.number(), currency: z.string(), paid: z.boolean() }),
  ),
});
const previewSchema = z.object({
  dueNow: z.number(),
  credit: z.number(),
  currency: z.string(),
  at: z.number(),
});
const doneSchema = z.object({ ok: z.literal(true).optional(), url: z.string().url().optional() });

type Step =
  | { name: "idle" }
  | { name: "choose" }
  | { name: "confirm"; plan: PlanId; quote: z.infer<typeof previewSchema> }
  | { name: "cancel" };

const formatInvoiceDate = (seconds: number) =>
  new Date(seconds * 1000).toLocaleDateString("en-US", { year: "numeric", month: "long", day: "numeric" });

const secondary =
  "rounded-lg border border-night-500 px-4 py-2 text-sm font-medium text-fog-100 transition-colors hover:border-ember-500 disabled:opacity-60";
const primary =
  "rounded-lg bg-ember-500 px-4 py-2 text-sm font-semibold text-night-950 transition-colors hover:bg-ember-400 disabled:opacity-60";

export interface ManagePlanProps {
  /** Stripe still has a subscription that can be changed or cancelled. */
  live: boolean;
  /** The last payment failed. */
  pastDue: boolean;
  ending: boolean;
  /** Already formatted. */
  periodEnd: string | null;
  /** Just back from saving a new card. */
  cardSaved: boolean;
}

/** Everything a paying customer can do with their plan, without leaving Nightjar. */
export function ManagePlan({ live, pastDue, ending, periodEnd, cardSaved }: ManagePlanProps) {
  const router = useRouter();
  const [info, setInfo] = useState<z.infer<typeof manageSchema> | null>(null);
  const [step, setStep] = useState<Step>({ name: "idle" });
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(
    cardSaved ? "Your new card is saved. It will be used from your next payment." : null,
  );

  const load = useCallback(
    () => callEdgeFunction("billing", { action: "manage" }, manageSchema).then(setInfo),
    [],
  );
  useEffect(() => {
    load().catch((err) => setError(err instanceof Error ? err.message : "Could not load your billing details."));
  }, [load]);

  async function run(key: string, work: () => Promise<void>) {
    setBusy(key);
    setError(null);
    setNotice(null);
    try {
      await work();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Something went wrong. Try again.");
    }
    setBusy(null);
  }

  /** Sends one change, then shows the account as it now stands. */
  const act = (key: string, body: Record<string, unknown>, done: string) =>
    run(key, async () => {
      const { url } = await callEdgeFunction("billing", body, doneSchema);
      if (url) {
        window.location.assign(url);
        return;
      }
      router.refresh();
      // The change went through; an out-of-date list isn't worth an error.
      await load().catch(() => undefined);
      setStep({ name: "idle" });
      setNotice(done);
    });

  const openStripe = (action: "card" | "portal") =>
    run(action, async () => {
      const { url } = await callEdgeFunction("billing", { action }, z.object({ url: z.string().url() }));
      window.location.assign(url);
    });

  const price = (plan: PlanId) => {
    const amount = info?.prices[plan];
    return info && amount !== undefined ? `${formatMoney(amount, info.currency)} ${PLANS[plan].per}` : null;
  };
  const current = info?.current ?? null;

  return (
    <div className="mt-4">
      {live && current && price(current) && (
        <p className="text-sm text-fog-300">
          {PLANS[current].label}: {price(current)}
        </p>
      )}

      {live && step.name === "idle" && (
        <div className="mt-4 flex flex-wrap gap-2">
          {pastDue ? (
            <button type="button" disabled={busy !== null} onClick={() => openStripe("portal")} className={primary}>
              {busy === "portal" ? "Opening…" : "Update your card"}
            </button>
          ) : (
            <>
              {ending ? (
                <button
                  type="button"
                  disabled={busy !== null}
                  onClick={() => act("resume", { action: "resume" }, "Your plan will keep renewing.")}
                  className={primary}
                >
                  {busy === "resume" ? "Saving…" : "Keep my plan"}
                </button>
              ) : (
                <button
                  type="button"
                  disabled={busy !== null || !info}
                  onClick={() => {
                    setNotice(null);
                    setStep({ name: "choose" });
                  }}
                  className={secondary}
                >
                  Change plan
                </button>
              )}
              <button type="button" disabled={busy !== null} onClick={() => openStripe("card")} className={secondary}>
                {busy === "card" ? "Opening…" : "Change card"}
              </button>
            </>
          )}
          {!ending && (
            <button
              type="button"
              disabled={busy !== null}
              onClick={() => {
                setNotice(null);
                setStep({ name: "cancel" });
              }}
              className={secondary}
            >
              Cancel plan
            </button>
          )}
        </div>
      )}

      {step.name === "choose" && info && (
        <div className="mt-4 rounded-xl border border-night-500 bg-night-900 p-4">
          <h3 className="text-sm font-semibold text-fog-100">Change plan</h3>
          <ul className="mt-2 divide-y divide-night-600">
            {PLAN_IDS.filter((id) => id !== current && price(id)).map((id) => (
              <li key={id} className="flex flex-wrap items-center justify-between gap-3 py-3">
                <div>
                  <p className="text-sm text-fog-100">
                    {PLANS[id].label}: {price(id)}
                  </p>
                  <p className="mt-0.5 text-xs text-fog-400">Clips kept {PLANS[id].keeps}</p>
                </div>
                <button
                  type="button"
                  disabled={busy !== null}
                  onClick={() =>
                    run(id, async () => {
                      const quote = await callEdgeFunction("billing", { action: "preview", plan: id }, previewSchema);
                      setStep({ name: "confirm", plan: id, quote });
                    })
                  }
                  className={secondary}
                >
                  {busy === id ? "Checking…" : "Choose"}
                </button>
              </li>
            ))}
          </ul>
          <button type="button" disabled={busy !== null} onClick={() => setStep({ name: "idle" })} className={`mt-2 ${secondary}`}>
            Back
          </button>
        </div>
      )}

      {step.name === "confirm" && (
        <div className="mt-4 rounded-xl border border-night-500 bg-night-900 p-4">
          <h3 className="text-sm font-semibold text-fog-100">Switch to {PLANS[step.plan].label}?</h3>
          <p className="mt-2 text-sm leading-relaxed text-fog-300">
            {step.quote.dueNow > 0
              ? `Your card will be charged ${formatMoney(step.quote.dueNow, step.quote.currency)} today. That takes off what's left of your current plan.`
              : step.quote.credit > 0
                ? `Nothing to pay today. The ${formatMoney(step.quote.credit, step.quote.currency)} left on your current plan goes toward your next payments.`
                : "Nothing to pay today."}{" "}
            After that it&apos;s {price(step.plan)}.
          </p>
          {current === "pro" && (
            <p className="mt-2 text-sm leading-relaxed text-fog-300">
              Clips older than 30 days will be deleted soon after you switch.
            </p>
          )}
          <div className="mt-4 flex flex-wrap gap-2">
            <button
              type="button"
              disabled={busy !== null}
              onClick={() =>
                act("change", { action: "change", plan: step.plan, at: step.quote.at }, `You're now on ${PLANS[step.plan].label}.`)
              }
              className={primary}
            >
              {busy === "change"
                ? "Switching…"
                : step.quote.dueNow > 0
                  ? `Pay ${formatMoney(step.quote.dueNow, step.quote.currency)} and switch`
                  : "Switch plan"}
            </button>
            <button type="button" disabled={busy !== null} onClick={() => setStep({ name: "choose" })} className={secondary}>
              Back
            </button>
          </div>
        </div>
      )}

      {step.name === "cancel" && (
        <div className="mt-4 rounded-xl border border-night-500 bg-night-900 p-4">
          <h3 className="text-sm font-semibold text-fog-100">Cancel your plan?</h3>
          <p className="mt-2 text-sm leading-relaxed text-fog-300">
            {periodEnd ? `You keep your plan until ${periodEnd}, and it won't renew.` : "Your plan won't renew."} You
            then have 14 days to download anything you want before clips older than 3 days are deleted.
          </p>
          <div className="mt-4 flex flex-wrap gap-2">
            <button
              type="button"
              disabled={busy !== null}
              onClick={() => act("cancel", { action: "cancel" }, "Your plan is cancelled and won't renew.")}
              className={primary}
            >
              {busy === "cancel" ? "Cancelling…" : "Cancel plan"}
            </button>
            <button type="button" disabled={busy !== null} onClick={() => setStep({ name: "idle" })} className={secondary}>
              Keep my plan
            </button>
          </div>
        </div>
      )}

      {notice && (
        <p role="status" className="mt-3 text-sm text-ember-300">
          {notice}
        </p>
      )}
      {error && (
        <p role="alert" className="mt-3 text-sm text-danger">
          {error}
        </p>
      )}

      {info && info.invoices.length > 0 && (
        <div className="mt-6">
          <h3 className="text-sm font-semibold text-fog-100">Invoices</h3>
          <ul className="mt-1 divide-y divide-night-600">
            {info.invoices.map((invoice) => (
              <li key={invoice.id} className="flex items-center justify-between gap-4 py-2.5 text-sm">
                <Link
                  href={`/invoices/${invoice.id}`}
                  className="text-fog-200 underline decoration-night-500 underline-offset-4 hover:text-ember-300"
                >
                  {formatInvoiceDate(invoice.date)}
                </Link>
                <span className="text-fog-300 tabular-nums">
                  {invoice.total < 0
                    ? `${formatMoney(-invoice.total, invoice.currency)} credit`
                    : formatMoney(invoice.total, invoice.currency)}
                  {!invoice.paid && ", not paid"}
                </span>
              </li>
            ))}
          </ul>
        </div>
      )}
    </div>
  );
}

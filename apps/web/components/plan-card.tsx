"use client";

import { useRouter } from "next/navigation";
import { useEffect, useState } from "react";
import { z } from "zod";
import { callEdgeFunction } from "@/lib/edge";

type Plan = "free" | "plus" | "pro";

export interface PlanCardProps {
  /** The plan the account is entitled to now (paid during a grace period). */
  plan: Plan;
  status: string;
  hasBilling: boolean;
  graceUntil: string | null;
  periodEnd: string | null;
  cancelAtPeriodEnd: boolean;
  usedBytes: number | null;
  limitBytes: number | null;
  /** Just back from a completed checkout. */
  justPaid: boolean;
}

const PLAN_STYLES: Record<Plan, string> = {
  free: "border-night-500 bg-night-800 text-fog-300",
  plus: "border-ember-500/40 bg-ember-500/10 text-ember-300",
  pro: "border-ember-400/60 bg-ember-500/20 text-ember-200",
};

const PAID_PLANS = [
  { id: "plus", name: "Plus", price: "US$4.99/month", yearly: "US$39", days: 30, storage: "50 GB" },
  { id: "pro", name: "Pro", price: "US$9.99/month", yearly: null, days: 60, storage: "100 GB" },
] as const;

// Fixed locale and zone so the server and browser render the same text.
const formatDate = (iso: string) =>
  new Date(iso).toLocaleDateString("en-CA", {
    year: "numeric",
    month: "long",
    day: "numeric",
    timeZone: "UTC",
  });

const formatGb = (bytes: number) => `${(bytes / 1e9).toFixed(bytes < 1e10 ? 1 : 0)} GB`;

export function PlanCard(props: PlanCardProps) {
  const { plan, status, hasBilling, graceUntil, periodEnd, cancelAtPeriodEnd } = props;
  const router = useRouter();
  const [enabled, setEnabled] = useState<boolean | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const paid = status === "active" || status === "trialing";
  const lapsed = !paid && plan !== "free" && graceUntil !== null;
  const ended = status === "canceled";
  const canBuy = !hasBilling || ended;
  const confirming = props.justPaid && plan === "free";

  useEffect(() => {
    callEdgeFunction("billing", { action: "status" }, z.object({ enabled: z.boolean() }))
      .then((res) => setEnabled(res.enabled))
      .catch(() => setEnabled(false));
  }, []);

  // Stripe's confirmation usually lands a second or two after the redirect.
  useEffect(() => {
    if (!confirming) return;
    let tries = 0;
    const timer = setInterval(() => {
      tries += 1;
      router.refresh();
      if (tries >= 10) clearInterval(timer);
    }, 2000);
    return () => clearInterval(timer);
  }, [confirming, router]);

  async function open(key: string, body: Record<string, string>) {
    setBusy(key);
    setError(null);
    try {
      const { url } = await callEdgeFunction("billing", body, z.object({ url: z.string().url() }));
      window.location.assign(url);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Something went wrong. Try again.");
      setBusy(null);
    }
  }

  const { usedBytes, limitBytes } = props;
  const percent =
    usedBytes !== null && limitBytes ? Math.min(100, Math.round((usedBytes / limitBytes) * 100)) : null;

  return (
    <section className="rounded-2xl border border-night-600 bg-night-850 p-6">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 className="text-sm font-semibold text-fog-100">Plan</h2>
          <p className="mt-1 text-xs text-fog-500">
            Your plan sets how long event clips stay in the cloud. Recording on your own disk
            isn&apos;t affected.
          </p>
        </div>
        <span
          className={`rounded-full border px-3 py-1 text-xs font-semibold uppercase tracking-wider ${PLAN_STYLES[plan]}`}
        >
          {plan}
        </span>
      </div>

      {confirming && (
        <p role="status" className="mt-4 text-sm text-ember-300">
          Payment received. Your plan will update here in a few seconds.
        </p>
      )}
      {lapsed && (
        <p role="alert" className="mt-4 rounded-lg border border-danger/30 bg-danger/10 px-3 py-2 text-sm text-danger">
          {ended
            ? `Your plan has ended. Clips older than 3 days will be deleted after ${formatDate(graceUntil)}.`
            : `Your last payment didn't go through. Update your card by ${formatDate(graceUntil)} to keep clips older than 3 days.`}
        </p>
      )}
      {paid && cancelAtPeriodEnd && periodEnd && (
        <p className="mt-4 text-sm text-fog-300">Your plan ends on {formatDate(periodEnd)}.</p>
      )}
      {paid && !cancelAtPeriodEnd && hasBilling && periodEnd && (
        <p className="mt-4 text-sm text-fog-300">Renews on {formatDate(periodEnd)}.</p>
      )}

      {percent !== null && usedBytes !== null && limitBytes !== null && (
        <div className="mt-4">
          <div className="flex justify-between text-xs text-fog-400">
            <span>Cloud storage</span>
            <span>
              {formatGb(usedBytes)} of {formatGb(limitBytes)}
            </span>
          </div>
          <div
            role="progressbar"
            aria-label="Cloud storage used"
            aria-valuenow={percent}
            aria-valuemin={0}
            aria-valuemax={100}
            className="mt-1.5 h-1.5 overflow-hidden rounded-full bg-night-700"
          >
            <div
              className={`h-full rounded-full ${percent >= 90 ? "bg-danger" : "bg-ember-500"}`}
              style={{ width: `${percent}%` }}
            />
          </div>
          {percent >= 100 && (
            <p className="mt-2 text-xs text-danger">
              Your cloud storage is full, so new clips aren&apos;t being uploaded. You still get
              alerts, and your recorder is still saving video to its own disk.
            </p>
          )}
        </div>
      )}

      {canBuy && enabled && !confirming && (
        <div className="mt-5 grid gap-3 sm:grid-cols-2">
          {PAID_PLANS.map((p) => (
            <div key={p.id} className="rounded-xl border border-night-500 bg-night-900 p-4">
              <p className="text-sm font-semibold text-fog-100">{p.name}</p>
              <p className="mt-0.5 text-sm text-fog-300">{p.price}</p>
              <p className="mt-2 text-xs leading-relaxed text-fog-500">
                Clips kept {p.days} days, up to {p.storage}
              </p>
              <button
                type="button"
                disabled={busy !== null}
                onClick={() => open(p.id, { action: "checkout", plan: p.id })}
                className="mt-3 w-full rounded-lg bg-ember-500 px-4 py-2 text-sm font-semibold text-night-950 transition-colors hover:bg-ember-400 disabled:opacity-60"
              >
                {busy === p.id ? "Opening checkout…" : `Choose ${p.name}`}
              </button>
              {p.yearly && (
                <button
                  type="button"
                  disabled={busy !== null}
                  onClick={() => open(`${p.id}_yearly`, { action: "checkout", plan: `${p.id}_yearly` })}
                  className="mt-2 w-full rounded-lg border border-night-500 px-4 py-2 text-sm font-medium text-fog-100 transition-colors hover:border-ember-500 disabled:opacity-60"
                >
                  {busy === `${p.id}_yearly` ? "Opening checkout…" : `Pay ${p.yearly} a year instead`}
                </button>
              )}
            </div>
          ))}
        </div>
      )}
      {!canBuy && enabled && (
        <button
          type="button"
          disabled={busy !== null}
          onClick={() => open("portal", { action: "portal" })}
          className="mt-4 rounded-lg border border-night-500 px-4 py-2 text-sm font-medium text-fog-100 transition-colors hover:border-ember-500 disabled:opacity-60"
        >
          {busy === "portal" ? "Opening…" : lapsed ? "Update your card" : "Manage plan"}
        </button>
      )}
      {enabled === false && plan === "free" && (
        <p className="mt-4 text-xs text-fog-500">Paid plans aren&apos;t open yet.</p>
      )}
      {error && (
        <p role="alert" className="mt-3 text-xs text-danger">
          {error}
        </p>
      )}
    </section>
  );
}

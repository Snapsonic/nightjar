"use client";

import Link from "next/link";
import { useEffect, useState } from "react";
import { z } from "zod";
import { NightjarGlyph } from "@/components/wordmark";
import { callEdgeFunction } from "@/lib/edge";
import { formatMoney } from "@/lib/money";

const invoiceSchema = z.object({
  number: z.string().nullable(),
  status: z.string(),
  date: z.number(),
  email: z.string().nullable(),
  currency: z.string(),
  lines: z.array(
    z.object({
      description: z.string(),
      amount: z.number(),
      from: z.number().nullable(),
      to: z.number().nullable(),
    }),
  ),
  subtotal: z.number(),
  tax: z.number(),
  total: z.number(),
  due: z.number(),
  paid: z.number(),
});
type Invoice = z.infer<typeof invoiceSchema>;

const formatDate = (seconds: number) =>
  new Date(seconds * 1000).toLocaleDateString("en-US", { year: "numeric", month: "long", day: "numeric" });

function Row({ label, value, strong = false }: { label: string; value: string; strong?: boolean }) {
  return (
    <div className={`flex justify-between gap-6 py-1.5 ${strong ? "font-semibold text-neutral-950" : "text-neutral-600"}`}>
      <dt>{label}</dt>
      <dd className="tabular-nums">{value}</dd>
    </div>
  );
}

export function InvoiceView({ id }: { id: string }) {
  const [invoice, setInvoice] = useState<Invoice | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let current = true;
    callEdgeFunction("billing", { action: "invoice", id }, invoiceSchema)
      .then((data) => current && setInvoice(data))
      .catch((err) => current && setError(err instanceof Error ? err.message : "Could not load this invoice."));
    return () => {
      current = false;
    };
  }, [id]);

  // Browsers suggest the page title as the PDF's file name.
  useEffect(() => {
    if (invoice?.number) document.title = `Nightjar invoice ${invoice.number}`;
  }, [invoice]);

  const money = (amount: number) => formatMoney(amount, invoice?.currency ?? "usd");
  const creditUsed = invoice ? Math.max(0, invoice.total) - invoice.due : 0;

  return (
    <div className="mx-auto max-w-2xl print:max-w-none">
      <div className="mb-5 flex items-center justify-between gap-4 print:hidden">
        <Link href="/settings" className="text-sm text-fog-400 underline-offset-2 hover:text-ember-300 hover:underline">
          Back to settings
        </Link>
        {invoice && (
          <button
            type="button"
            onClick={() => window.print()}
            className="rounded-lg bg-ember-500 px-4 py-2 text-sm font-semibold text-night-950 transition-colors hover:bg-ember-400"
          >
            Print or save as PDF
          </button>
        )}
      </div>

      {error && (
        <p role="alert" className="rounded-xl border border-danger/30 bg-danger/10 px-4 py-3 text-sm text-danger">
          {error === "Invoice not found."
            ? "We couldn't find that invoice on this account. If you have more than one account, sign in with the email the receipt was sent to."
            : error}
        </p>
      )}
      {!invoice && !error && <p className="text-sm text-fog-400">Loading invoice…</p>}

      {invoice && (
        <article className="rounded-xl bg-white p-6 text-sm text-neutral-800 sm:p-10 print:rounded-none print:p-0">
          <header className="flex flex-wrap items-start justify-between gap-6">
            <div className="flex items-center gap-3">
              <NightjarGlyph className="h-10 w-10 shrink-0 print:[print-color-adjust:exact]" />
              <div>
                <p className="text-lg font-semibold tracking-tight text-neutral-950">Nightjar</p>
                <p className="text-neutral-600">A department of Snapsonic</p>
              </div>
            </div>
            <div className="sm:text-right">
              <h1 className="text-lg font-semibold tracking-tight text-neutral-950">Invoice</h1>
              {invoice.number && <p className="text-neutral-600">{invoice.number}</p>}
            </div>
          </header>

          <dl className="mt-8 grid gap-5 sm:grid-cols-3">
            <div>
              <dt className="text-neutral-600">Billed to</dt>
              <dd className="mt-0.5 font-medium break-words text-neutral-950">{invoice.email ?? "Your account"}</dd>
            </div>
            <div>
              <dt className="text-neutral-600">{invoice.status === "paid" ? "Paid on" : "Date"}</dt>
              <dd className="mt-0.5 font-medium text-neutral-950">{formatDate(invoice.date)}</dd>
            </div>
            <div>
              <dt className="text-neutral-600">Status</dt>
              <dd className="mt-0.5 font-medium text-neutral-950">{invoice.status === "paid" ? "Paid" : "Not paid"}</dd>
            </div>
          </dl>

          <table className="mt-8 w-full">
            <thead>
              <tr className="border-b border-neutral-300 text-left text-neutral-600">
                <th scope="col" className="pb-2 font-normal">Description</th>
                <th scope="col" className="pb-2 text-right font-normal">Amount</th>
              </tr>
            </thead>
            <tbody>
              {invoice.lines.map((line, i) => (
                <tr key={i} className="border-b border-neutral-200 align-top">
                  <td className="py-3 pr-6">
                    <p className="font-medium text-neutral-950">{line.description}</p>
                    {line.from !== null && line.to !== null && (
                      <p className="mt-0.5 text-neutral-600">
                        {formatDate(line.from)} to {formatDate(line.to)}
                      </p>
                    )}
                  </td>
                  <td className="py-3 text-right whitespace-nowrap tabular-nums">{money(line.amount)}</td>
                </tr>
              ))}
            </tbody>
          </table>

          <dl className="mt-4 ml-auto max-w-xs">
            <Row label="Subtotal" value={money(invoice.subtotal)} />
            {invoice.tax !== 0 && <Row label="Tax" value={money(invoice.tax)} />}
            <Row label="Total" value={money(invoice.total)} strong />
            {creditUsed > 0 && <Row label="Paid with credit" value={money(creditUsed)} />}
            {invoice.total < 0 ? (
              <Row label="Added to your credit" value={money(-invoice.total)} strong />
            ) : (
              <Row
                label={invoice.status === "paid" ? "Amount paid" : "Amount due"}
                value={money(invoice.status === "paid" ? invoice.paid : invoice.due)}
                strong
              />
            )}
          </dl>

          <p className="mt-10 text-neutral-600">Questions about this invoice? Email hello@nightjar.ca.</p>
        </article>
      )}
    </div>
  );
}

// The receipt a customer gets for each paid Nightjar invoice, sent through
// Postmark. Same look as scripts/build-email-templates.mjs.

export interface ReceiptData {
  plan: string;
  first: boolean;
  /** Smallest currency unit, as Stripe reports it. */
  amount: number;
  tax: number;
  currency: string;
  paidAt: Date;
  /** Null when the plan is set to end instead of renewing. */
  renewsAt: Date | null;
  number: string | null;
  url: string | null;
  timeZone: string | null;
}

const escapeHtml = (value: string) =>
  value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

/** 699, "cad" -> "$6.99 CAD" */
export function formatMoney(amount: number, currency: string): string {
  const code = currency.toUpperCase();
  const format = new Intl.NumberFormat("en-US", { style: "currency", currency: code, currencyDisplay: "narrowSymbol" });
  const digits = format.resolvedOptions().maximumFractionDigits ?? 2;
  return `${format.format(amount / 10 ** digits)} ${code}`;
}

export function formatDate(date: Date, timeZone: string | null): string {
  const options = { year: "numeric", month: "long", day: "numeric" } as const;
  try {
    return new Intl.DateTimeFormat("en-US", { ...options, timeZone: timeZone ?? "UTC" }).format(date);
  } catch {
    return new Intl.DateTimeFormat("en-US", { ...options, timeZone: "UTC" }).format(date);
  }
}

export function buildReceipt(data: ReceiptData): { subject: string; html: string; text: string } {
  const plan = `Nightjar ${data.plan === "pro" ? "Pro" : "Plus"}`;
  const paid = formatMoney(data.amount, data.currency);
  const title = data.first ? `You're on ${plan}` : `Your ${plan} receipt`;
  const intro = data.first ? "Thanks for subscribing. Here's your receipt." : "Thanks, your payment went through.";
  const rows: [string, string][] = [
    ["Plan", plan],
    ["Paid", paid],
    ...(data.tax > 0 ? [["Includes tax of", formatMoney(data.tax, data.currency)] as [string, string]] : []),
    ["Date", formatDate(data.paidAt, data.timeZone)],
    ...(data.renewsAt ? [["Next payment", formatDate(data.renewsAt, data.timeZone)] as [string, string]] : []),
    ...(data.number ? [["Invoice", data.number] as [string, string]] : []),
  ];
  const settings = "https://app.nightjar.ca/settings";
  const font = "-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif";
  const cell = `padding:10px 0;border-top:1px solid #dfe2e7;font-family:${font};font-size:15px;line-height:1.4;`;

  const html = `<!DOCTYPE html>
<html lang="en">
  <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="color-scheme" content="light dark">
    <meta name="supported-color-schemes" content="light dark">
    <title>${title}</title>
    <style>
      @media (prefers-color-scheme: dark) {
        .page { background-color: #0b0c0f !important; }
        .card { background-color: #1b1e25 !important; }
        .ink { color: #edebe5 !important; }
        .soft { color: #adb2bc !important; }
        .line { border-color: #384050 !important; }
      }
    </style>
  </head>
  <body class="page" style="margin:0;padding:0;background-color:#eef0f3;">
    <table class="page" role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background-color:#eef0f3;">
      <tr>
        <td align="center" style="padding:32px 16px;">
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:480px;">
            <tr>
              <td style="padding:0 4px 16px;font-family:${font};">
                <img src="https://app.nightjar.ca/icon-192.png" width="32" height="32" alt="" style="display:inline-block;vertical-align:middle;border:0;border-radius:8px;">
                <span class="ink" style="padding-left:8px;font-size:17px;font-weight:600;vertical-align:middle;color:#14161b;">Nightjar</span>
              </td>
            </tr>
            <tr>
              <td class="card" style="padding:32px;border-radius:12px;background-color:#ffffff;font-family:${font};">
                <h1 class="ink" style="margin:0;font-size:24px;line-height:1.25;font-weight:700;color:#14161b;">${title}</h1>
                <p class="ink" style="margin:12px 0 24px;font-size:16px;line-height:1.5;color:#14161b;">${intro}</p>
                <table width="100%" cellpadding="0" cellspacing="0" border="0">${rows.map(([label, value]) => `
                  <tr>
                    <td class="soft line" style="${cell}color:#5d636f;">${label}</td>
                    <td class="ink line" align="right" style="${cell}font-weight:600;color:#14161b;">${escapeHtml(value)}</td>
                  </tr>`).join("")}
                </table>${data.url ? `
                <table role="presentation" cellpadding="0" cellspacing="0" border="0" style="margin-top:24px;">
                  <tr>
                    <td bgcolor="#f0ab3c" style="border-radius:8px;background-color:#f0ab3c;">
                      <a href="${escapeHtml(data.url)}" target="_blank" style="display:inline-block;padding:13px 26px;font-family:${font};font-size:16px;line-height:1.25;font-weight:600;color:#14161b;text-decoration:none;">View invoice</a>
                    </td>
                  </tr>
                </table>` : ""}
              </td>
            </tr>
            <tr>
              <td class="soft" style="padding:20px 4px 0;font-family:${font};font-size:13px;line-height:1.5;color:#5d636f;">Nightjar is a department of Snapsonic. <a class="soft" href="${settings}" target="_blank" style="color:#5d636f;text-decoration:underline;">Change or cancel your plan</a></td>
            </tr>
          </table>
        </td>
      </tr>
    </table>
  </body>
</html>`;

  const text = [
    title,
    "",
    intro,
    "",
    ...rows.map(([label, value]) => `${label}: ${value}`),
    "",
    ...(data.url ? [`View invoice: ${data.url}`] : []),
    `Change or cancel your plan: ${settings}`,
    "",
    "Nightjar is a department of Snapsonic.",
  ].join("\n");
  return { subject: data.first ? `You're on ${plan}: your receipt` : title, html, text };
}

/**
 * Sends one receipt per invoice. Stripe can deliver the same event twice, so
 * this first asks Postmark whether it already sent one for this invoice.
 */
export async function sendReceipt(to: string, invoiceId: string, data: ReceiptData): Promise<"sent" | "duplicate" | "skipped"> {
  const token = Deno.env.get("POSTMARK_API_KEY");
  if (!token) return "skipped";
  const base = Deno.env.get("POSTMARK_API_BASE") ?? "https://api.postmarkapp.com";
  const headers = { "Content-Type": "application/json", Accept: "application/json", "X-Postmark-Server-Token": token };

  const search = await fetch(
    `${base}/messages/outbound?count=1&offset=0&metadata_invoice=${encodeURIComponent(invoiceId)}`,
    { headers, signal: AbortSignal.timeout(8_000) },
  );
  if (!search.ok) throw new Error(`Postmark search ${search.status}`);
  if ((await search.json()).TotalCount > 0) return "duplicate";

  const { subject, html, text } = buildReceipt(data);
  const res = await fetch(`${base}/email`, {
    method: "POST",
    headers,
    body: JSON.stringify({
      From: Deno.env.get("NIGHTJAR_BILLING_FROM") ?? "Nightjar <hello@nightjar.ca>",
      To: to,
      Subject: subject,
      HtmlBody: html,
      TextBody: text,
      Metadata: { invoice: invoiceId },
      MessageStream: "outbound",
    }),
    signal: AbortSignal.timeout(8_000),
  });
  if (res.ok) return "sent";
  const detail = (await res.text()).slice(0, 300);
  // 422: Postmark won't accept this address (it bounced before, say). Asking
  // Stripe to retry would not help.
  if (res.status === 422) {
    console.error(`receipt for ${invoiceId} refused: ${detail}`);
    return "skipped";
  }
  throw new Error(`Postmark ${res.status}: ${detail}`);
}

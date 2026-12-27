/** 699, "cad" -> "$6.99 CAD". Amounts are in the smallest unit, as Stripe reports them. */
export function formatMoney(amount: number, currency: string): string {
  const code = currency.toUpperCase();
  const format = new Intl.NumberFormat("en-US", {
    style: "currency",
    currency: code,
    currencyDisplay: "narrowSymbol",
  });
  const digits = format.resolvedOptions().maximumFractionDigits ?? 2;
  return `${format.format(amount / 10 ** digits)} ${code}`;
}

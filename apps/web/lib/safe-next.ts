/** Holds where to go after a magic link, which can't carry it in its own URL. */
export const NEXT_COOKIE = "nightjar_next";

/** A path on this site to return to after signing in; anything else becomes "/". */
export function safeNext(value: string | null | undefined): string {
  if (!value) return "/";
  try {
    const url = new URL(value, "https://nightjar.invalid");
    if (!value.startsWith("/") || url.origin !== "https://nightjar.invalid") return "/";
    return `${url.pathname}${url.search}`;
  } catch {
    return "/";
  }
}

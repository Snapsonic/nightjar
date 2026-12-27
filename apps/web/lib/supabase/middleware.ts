import { createServerClient } from "@supabase/ssr";
import { NextResponse, type NextRequest } from "next/server";
import type { Database } from "@nightjar/db";
import { getSupabaseEnv } from "@/lib/env";
import { safeNext } from "@/lib/safe-next";

/** Paths reachable without a session. /s/<token> is the public clip-share page. */
function isPublicPath(pathname: string): boolean {
  return (
    pathname.startsWith("/login") || pathname.startsWith("/auth") || pathname.startsWith("/s/")
  );
}

/**
 * Refreshes the Supabase session cookie on every request and enforces the
 * signed-in/signed-out redirects. Standard @supabase/ssr middleware pattern.
 */
export async function updateSession(request: NextRequest): Promise<NextResponse> {
  let supabaseResponse = NextResponse.next({ request });
  const { url, anonKey } = getSupabaseEnv();

  const supabase = createServerClient<Database>(url, anonKey, {
    cookies: {
      getAll() {
        return request.cookies.getAll();
      },
      setAll(cookiesToSet) {
        for (const { name, value } of cookiesToSet) {
          request.cookies.set(name, value);
        }
        supabaseResponse = NextResponse.next({ request });
        for (const { name, value, options } of cookiesToSet) {
          supabaseResponse.cookies.set(name, value, options);
        }
      },
    },
  });

  // IMPORTANT: do not run code between createServerClient and auth.getUser() —
  // it can cause hard-to-debug session desync.
  const {
    data: { user },
  } = await supabase.auth.getUser();

  const { pathname } = request.nextUrl;

  if (!user && !isPublicPath(pathname)) {
    const redirectUrl = request.nextUrl.clone();
    redirectUrl.pathname = "/login";
    redirectUrl.search = "";
    // So a link in an email still opens the right page after signing in.
    if (pathname !== "/") redirectUrl.searchParams.set("next", `${pathname}${request.nextUrl.search}`);
    return NextResponse.redirect(redirectUrl);
  }

  if (user && pathname.startsWith("/login")) {
    return NextResponse.redirect(new URL(safeNext(request.nextUrl.searchParams.get("next")), request.url));
  }

  return supabaseResponse;
}

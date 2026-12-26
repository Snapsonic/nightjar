import type { NextRequest } from "next/server";
import { updateSession } from "@/lib/supabase/middleware";

export async function middleware(request: NextRequest) {
  return updateSession(request);
}

export const config = {
  matcher: [
    /*
     * Match all request paths except static assets and images. The manifest and
     * service worker must never redirect to /login: browsers reject both then,
     * which breaks installing the app and push alerts.
     */
    "/((?!_next/static|_next/image|favicon.ico|icon.svg|manifest.webmanifest$|sw.js$|.*\\.(?:svg|png|jpg|jpeg|gif|webp|ico)$).*)",
  ],
};

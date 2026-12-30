import { cookies } from "next/headers";
import { NextResponse } from "next/server";
import {
  ADMIN_OIDC_COOKIE,
  ADMIN_SESSION_COOKIE,
  adminSessionCookieOptions,
  finishAdminMasSignIn,
} from "@/lib/admin-mas-auth";

const headers = {
  "cache-control": "private, no-store",
  "referrer-policy": "no-referrer",
  "x-content-type-options": "nosniff",
};

function clearTransaction(response: NextResponse) {
  response.cookies.set(ADMIN_OIDC_COOKIE, "", { path: "/admin/auth/callback", maxAge: 0 });
  return response;
}

export async function GET(request: Request) {
  const jar = await cookies();
  const result = await finishAdminMasSignIn(new URL(request.url), jar.get(ADMIN_OIDC_COOKIE)?.value);
  if (!result) {
    console.warn("atum_admin_sign_in_failed", {});
    return clearTransaction(new NextResponse(null, { status: 404, headers }));
  }
  const response = NextResponse.redirect(new URL("/admin/dashboard", request.url), { headers });
  response.cookies.set(ADMIN_SESSION_COOKIE, result.session, adminSessionCookieOptions);
  return clearTransaction(response);
}

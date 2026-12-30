"use server";

import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import {
  ADMIN_OIDC_COOKIE,
  ADMIN_SESSION_COOKIE,
  adminOidcCookieOptions,
  beginAdminMasSignIn,
} from "@/lib/admin-mas-auth";

async function start(switchAccount: boolean): Promise<never> {
  const jar = await cookies();
  if (switchAccount) jar.set(ADMIN_SESSION_COOKIE, "", { path: "/admin", maxAge: 0 });
  const authorization = await beginAdminMasSignIn(switchAccount);
  if (!authorization) redirect("/admin/sign-in?error=unavailable");
  jar.set(ADMIN_OIDC_COOKIE, authorization.transaction, adminOidcCookieOptions);
  redirect(authorization.url.toString());
}

export async function beginAdminSignIn(): Promise<never> {
  return start(false);
}

export async function signOutAdmin(): Promise<never> {
  const jar = await cookies();
  jar.set(ADMIN_SESSION_COOKIE, "", { path: "/admin", maxAge: 0 });
  jar.set(ADMIN_OIDC_COOKIE, "", { path: "/admin/auth/callback", maxAge: 0 });
  redirect("/admin/sign-in");
}

export async function switchAdminAccount(): Promise<never> {
  return start(true);
}

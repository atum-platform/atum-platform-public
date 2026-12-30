import { cookies } from "next/headers";
import { isAdminUser } from "@/lib/admin";
import { ADMIN_SESSION_COOKIE, validateAdminMasSessionCookie } from "@/lib/admin-mas-auth";
import { createClient } from "@/lib/supabase/server";

export interface AdminViewer {
  label: string;
}

/**
 * The owner console's one gate, rechecked on every request: a sealed MAS admin session whose
 * principal is still allow-listed (ATUM_ADMIN_PRINCIPAL_IDS), or the legacy Supabase session
 * in ATUM_ADMIN_USER_IDS. The two lists are never compared or merged. Null means a 404.
 */
export async function admittedAdmin(): Promise<AdminViewer | null> {
  const jar = await cookies();
  const mas = await validateAdminMasSessionCookie(jar.get(ADMIN_SESSION_COOKIE)?.value);
  if (mas) return { label: `Atum account · ${mas.principal.slice(0, 8)}` };

  // Keep the old dashboard path working independently. Principal IDs are never
  // compared with this legacy auth-user list, and the two envs are not merged.
  const auth = await createClient();
  if (!auth) return null;
  const { data: { user } } = await auth.auth.getUser();
  return user && isAdminUser(user.id) ? { label: `Legacy owner · ${user.id.slice(0, 8)}` } : null;
}

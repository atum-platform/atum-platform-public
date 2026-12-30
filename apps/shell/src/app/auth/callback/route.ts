import { NextResponse, type NextRequest } from "next/server";
import { ensureIdentity } from "@/lib/identity";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { postAuthDestination, postAuthContinuation } from "@/lib/claims/auth-continuation";

export async function GET(request: NextRequest) {
  const code = request.nextUrl.searchParams.get("code");
  const destination = request.nextUrl.clone();

  if (code) {
    const supabase = await createClient();
    const { error } = supabase ? await supabase.auth.exchangeCodeForSession(code) : { error: new Error("Supabase is not configured") };
    if (!error) {
      const { data: { user } } = await supabase!.auth.getUser();
      const service = createServiceRoleClient();
      if (user && service) await ensureIdentity(user, service);
      const invite = request.nextUrl.searchParams.get("invite");
      const next = postAuthContinuation(request.nextUrl.searchParams.get("next"));
      destination.pathname = postAuthDestination(invite, next);
      destination.search = "";
      return NextResponse.redirect(destination);
    }
  }

  destination.pathname = "/login";
  destination.search = "";
  destination.searchParams.set("error", "auth_callback");
  const next = postAuthContinuation(request.nextUrl.searchParams.get("next"));
  if (next !== "/") destination.searchParams.set("next", next);
  return NextResponse.redirect(destination);
}

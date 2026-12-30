import { notFound } from "next/navigation";
import { AdminPersonUnavailableView, AdminPersonView } from "@/components/admin-person";
import type { AdminRpcClient } from "@/lib/admin-dashboard";
import { admittedAdmin } from "@/lib/admin-gate";
import { adminMasReader } from "@/lib/admin-mas-auth";
import { loadAdminPerson, parsePersonCursor } from "@/lib/admin-people";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { signOutAdmin, switchAdminAccount } from "@/app/admin/sign-in/actions";

export const dynamic = "force-dynamic";
export const metadata = { title: "Person · Atum owner" };

// Same gate as /admin/dashboard, rechecked per request. Denied, unknown or non-human ids all
// get the same content-free 404; a database failure shows "unavailable" without its error text.
export default async function AdminPersonPage({ params, searchParams }: {
  params: Promise<{ id: string }>;
  searchParams: Promise<Record<string, string | string[] | undefined>>;
}) {
  const actor = await admittedAdmin();
  if (!actor) notFound();
  const service = createServiceRoleClient();
  if (!service) notFound();

  const { id } = await params;
  const cursor = parsePersonCursor(await searchParams);
  const data = await loadAdminPerson(service as unknown as AdminRpcClient, id.toLowerCase(), adminMasReader(), cursor);
  if (!data.ok && data.reason === "not_found") notFound();
  if (!data.ok) return <AdminPersonUnavailableView accountLabel={actor.label} signOutAction={signOutAdmin} switchAccountAction={switchAdminAccount} />;

  const base = `/admin/people/${data.person.id}`;
  const next = data.detail.next;
  const olderHref = next ? `${base}?${new URLSearchParams({ before_at: next.before_at, before_key: next.before_key })}` : null;
  return <AdminPersonView data={data} accountLabel={actor.label} now={Date.now()} olderHref={olderHref}
    newestHref={cursor ? base : null} signOutAction={signOutAdmin} switchAccountAction={switchAdminAccount} />;
}

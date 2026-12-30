import { notFound, redirect } from "next/navigation";
import { admittedAdmin } from "@/lib/admin-gate";

export const dynamic = "force-dynamic";

// /admin lands on Mission control. The gate runs first so a stranger gets the
// same content-free 404 as every other console page, never a redirect hint.
export default async function AdminLandingPage() {
  if (!(await admittedAdmin())) notFound();
  redirect("/admin/mission-control");
}

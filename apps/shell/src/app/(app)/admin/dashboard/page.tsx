import { notFound, redirect } from "next/navigation";
import { admittedAdmin } from "@/lib/admin-gate";

export const dynamic = "force-dynamic";

// Overview was split across People (sign-ups), Money and System. Old links land on
// System; the gate runs first so a stranger still gets the content-free 404.
export default async function AdminDashboardPage() {
  if (!(await admittedAdmin())) notFound();
  redirect("/admin/system");
}

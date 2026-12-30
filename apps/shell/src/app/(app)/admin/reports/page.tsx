import { notFound, redirect } from "next/navigation";
import { admittedAdmin } from "@/lib/admin-gate";

export const dynamic = "force-dynamic";

// Reports moved to People › Reports behind the console gate (admittedAdmin), which ends
// the second sign-in the old Supabase-session check caused. Strangers get the 404.
export default async function ReportsPage() {
  if (!(await admittedAdmin())) notFound();
  redirect("/admin/people?tab=reports");
}

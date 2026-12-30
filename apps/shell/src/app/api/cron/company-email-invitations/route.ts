import "server-only";

import { NextResponse } from "next/server";

import { isAuthorizedCronRequest } from "@/lib/cron-auth";
import {
  INVITE_MAIL_OPERATOR_ERRORS, runCompanyEmailInvitationSender, runContactEmailInvitationSender,
} from "@/lib/company-email-invitation-sender-runtime";

export const runtime = "nodejs";
export const maxDuration = 60;

export function GET(request: Request) { return POST(request); }
export async function POST(request: Request) {
  if (!isAuthorizedCronRequest(request)) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  // Operator kill switch: queued mail stays queued (and expires with its invite) while paused.
  if ((process.env.ATUM_COMPANY_INVITE_MAIL_PAUSED ?? "").trim() === "true") return NextResponse.json({ paused: true });
  try {
    const run = runCompanyEmailInvitationSender();
    if (run === null) return NextResponse.json({ configured: false });
    const company = await run;
    // Personal contact invitations (0558) ride the same sweep, switch and pause.
    const contact = await runContactEmailInvitationSender();
    const result = contact === null ? company : Object.fromEntries(Object.entries(company)
      .map(([key, value]) => [key, value + contact[key as keyof typeof contact]])) as typeof company;
    console.info("company email invitation sweep", result);
    if (result.deferred > 0) {
      // Operator-visible: queued mail is intact but cannot be opened (wrong or rotated key, damaged row).
      console.error("company email invitation sweep deferred rows", { error: "invite_mail_unreadable", deferred: result.deferred });
      return NextResponse.json({ error: "invite_mail_unreadable", ...result }, { status: 503 });
    }
    return NextResponse.json(result);
  } catch (error) {
    const code = INVITE_MAIL_OPERATOR_ERRORS.find((known) => error instanceof Error && error.message === known);
    console.error("company email invitation sweep failed", code ? { error: code } : undefined);
    return NextResponse.json({ error: code ?? "invite_mail_unavailable" }, { status: 503 });
  }
}

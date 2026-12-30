import "server-only";

import { NextResponse } from "next/server";
import { runCompanyS2SessionWithdrawal } from "@/lib/company-s2-session-withdrawal-runtime";
import { isAuthorizedCronRequest } from "@/lib/cron-auth";

export const runtime = "nodejs";
export const maxDuration = 60;

const closedErrors = new Set([
  "s2_withdrawal_not_configured", "s2_withdrawal_store_unavailable", "s2_withdrawal_claim_invalid",
]);

function unavailable() {
  return NextResponse.json({ error: "s2_withdrawal_unavailable" }, { status: 503 });
}

export function GET(request: Request) { return POST(request); }

export async function POST(request: Request) {
  if (!isAuthorizedCronRequest(request)) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  // Withdrawal must keep working when the issuance switch is off.
  if (process.env.ATUM_COMPANY_S2_SESSION_WITHDRAWAL_ENABLED !== "true") {
    return NextResponse.json({ disabled: true });
  }
  try {
    const result = await runCompanyS2SessionWithdrawal();
    console.info("company_s2_session_withdrawal", result);
    return result.circuitOpen ? unavailable() : NextResponse.json(result);
  } catch (error) {
    const code = error instanceof Error && closedErrors.has(error.message) ? error.message : "s2_withdrawal_internal";
    console.warn("company_s2_session_withdrawal", { code });
    return unavailable();
  }
}

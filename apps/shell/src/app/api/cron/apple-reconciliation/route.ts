import "server-only";

import { NextResponse } from "next/server";

import { isAuthorizedCronRequest } from "@/lib/cron-auth";
import { MatrixAuthorityError } from "@/lib/matrix-authority";
import { runAppleReconciliationJob } from "@/lib/matrix-domain-server";
import type { AppleReconciliationOptions } from "@/lib/apple-reconciliation";

export const runtime = "nodejs";
export const maxDuration = 60;
/** Leave headroom under maxDuration; unfinished work is reported incomplete and retried. */
const BUDGET_MS = 50_000;

type Plan = Omit<AppleReconciliationOptions, "rpc" | "serverEnvironment">;
const keys = new Set(["historyStart", "historyEnd", "onlyFailures", "history", "transactions", "limit"]);

/** Operator body: a closed, bounded JSON object. Absent body runs the scheduled defaults. */
async function operatorPlan(request: Request): Promise<Plan | null> {
  const text = await request.text();
  if (text.length === 0) return {};
  if (text.length > 4096 || request.headers.get("content-type")?.split(";")[0]?.trim() !== "application/json") return null;
  let value: unknown;
  try { value = JSON.parse(text); } catch { return null; }
  if (value === null || typeof value !== "object" || Array.isArray(value)) return null;
  const input = value as Record<string, unknown>;
  if (Object.keys(input).some((key) => !keys.has(key))) return null;
  const int = (v: unknown): v is number | undefined => v === undefined || Number.isSafeInteger(v);
  const bool = (v: unknown) => v === undefined || typeof v === "boolean";
  if (!int(input.historyStart) || !int(input.historyEnd) || !int(input.limit) || !bool(input.onlyFailures)
    || !bool(input.history) || !bool(input.transactions)) return null;
  return {
    history: input.history === false ? false : {
      ...(input.historyStart === undefined ? {} : { startDate: input.historyStart }),
      ...(input.historyEnd === undefined ? {} : { endDate: input.historyEnd }),
      onlyFailures: input.onlyFailures === true,
    },
    transactions: input.transactions === false ? false : input.limit === undefined ? {} : { limit: input.limit },
  };
}

async function handle(request: Request) {
  if (!isAuthorizedCronRequest(request)) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  if (new URL(request.url).search) return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  if (process.env.ATUM_APPLE_RECONCILIATION_ENABLED !== "true") {
    return request.method === "GET" ? NextResponse.json({ skipped: "disabled" })
      : NextResponse.json({ error: "apple_reconciliation_disabled" }, { status: 503 });
  }
  let plan: Plan | null = {};
  if (request.method === "POST") {
    plan = await operatorPlan(request);
    if (plan === null) return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  }
  try {
    const report = await runAppleReconciliationJob({ ...plan, deadline: Date.now() + BUDGET_MS });
    // Counts and Apple's numeric error codes only: no IDs, tokens, payloads or key material.
    console.info(JSON.stringify({ event: "atum_apple_reconciliation", ...report }));
    return NextResponse.json(report, { status: report.ok ? 200 : 503 });
  } catch (error) {
    if (error instanceof MatrixAuthorityError && error.status === 400)
      return NextResponse.json({ error: "invalid_request" }, { status: 400 });
    console.error(JSON.stringify({ event: "atum_apple_reconciliation_unavailable" }));
    return NextResponse.json({ error: "apple_reconciliation_unavailable" }, { status: 503 });
  }
}

export function GET(request: Request) {
  return handle(request);
}

export function POST(request: Request) {
  return handle(request);
}

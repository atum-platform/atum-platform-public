import "server-only";

import { NextResponse } from "next/server";

import { BodyTooLargeError, MAX_BODY_BYTES, readBodyLimited } from "@/lib/sns-message-verifier";
import { runSesFeedback } from "@/lib/ses-feedback-runtime";

export const runtime = "nodejs";
export const maxDuration = 30;

const headers = { "cache-control": "no-store" };

/**
 * Amazon SNS -> SES bounce/complaint feedback. No session, no bearer: the request is authentic only if
 * its SNS signature verifies for the one configured topic (apps/shell/src/lib/sns-message-verifier.ts).
 * SNS posts `text/plain`. The body is read with a byte counter that aborts at the cap, whatever
 * Content-Length says (or omits). Logs carry the closed outcome only.
 */
export async function POST(request: Request) {
  let raw: string;
  try {
    raw = await readBodyLimited(request.body, request.headers.get("content-length"), MAX_BODY_BYTES);
  } catch (error) {
    if (error instanceof BodyTooLargeError) return NextResponse.json({ error: "invalid" }, { status: 413, headers });
    return NextResponse.json({ error: "invalid" }, { status: 400, headers });
  }
  const result = await runSesFeedback(raw, request.headers.get("x-amz-sns-message-type"));
  if (result.outcome !== "recorded" && result.outcome !== "duplicate" && result.outcome !== "ignored") {
    // Operator signal: closed values only, never a header, a body field or an address.
    console.warn("ses feedback", { outcome: result.outcome });
  }
  return NextResponse.json(result.body, { status: result.status, headers });
}

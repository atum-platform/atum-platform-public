import "server-only";

import { createHmac } from "node:crypto";

import { NextResponse } from "next/server";

import { authorizeDesktop, desktopNoStoreHeaders, sharedDeviceCredential, uuidPattern } from "@/lib/desktop-http";
import { isManagedAccessAlias } from "@/lib/managed-model-edge";
import { consumeManagedReservation } from "@/lib/rate-limit";
import { authorizeManagedExecution, ManagedTrainingError, managedExecutionErrorStatus } from "@/lib/managed-training";
import { createServiceRoleClient } from "@/lib/supabase/service";

import { reserveManagedTurn } from "@/lib/managed-completion";

export const runtime = "nodejs";
export const maxDuration = 30;

function digestDeviceSecret(kind: string, value: string): string {
  const pepper = process.env.ATUM_DEVICE_SECRET_PEPPER;
  if (!pepper || pepper.length < 32) throw new Error("provider_unavailable");
  return `\\x${createHmac("sha256", pepper).update(`${kind}\0${value}`, "utf8").digest("hex")}`;
}

export async function POST(request: Request) {
  const authorization = await authorizeDesktop(request);
  if (authorization.response) return authorization.response;
  const service = createServiceRoleClient();
  if (!service) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503, headers: desktopNoStoreHeaders });
  const limit = await consumeManagedReservation(service, authorization.userId).catch(() => null);
  if (!limit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503, headers: desktopNoStoreHeaders });
  if (!limit.allowed) return NextResponse.json({ error: "rate_limited" }, {
    status: 429, headers: { ...desktopNoStoreHeaders, "retry-after": String(limit.retryAfterSeconds) },
  });
  const supplied = await request.json().catch(() => null);
  if (!supplied || typeof supplied !== "object" || Array.isArray(supplied)
      || Object.keys(supplied).some(key=>!["model","request_id","shared_job_id","lease_token"].includes(key)) || !isManagedAccessAlias((supplied as { model?: unknown }).model)) {
    return NextResponse.json({ error: "invalid_managed_model" }, { status: 400, headers: desktopNoStoreHeaders });
  }
  if (typeof supplied.request_id !== "string" || !uuidPattern.test(supplied.request_id)) {
    return NextResponse.json({ error: "invalid_request" }, { status: 400, headers: desktopNoStoreHeaders });
  }
  try {
    await authorizeManagedExecution(service.schema("atum") as any, authorization.userId, request);
  } catch (error) {
    const code = error instanceof ManagedTrainingError ? error.message : "training_unavailable";
    return NextResponse.json({ error: code }, { status: managedExecutionErrorStatus(code),
      headers: desktopNoStoreHeaders });
  }
  const targetAlias = (supplied as { model: "binh-minh" | "nguyet-thuc" | "nhat-thuc" }).model;
  let result: { data: any; error: { message: string; code?: string } | null };
  if (supplied.shared_job_id !== undefined || supplied.lease_token !== undefined) {
    if (typeof supplied.shared_job_id !== "string" || !uuidPattern.test(supplied.shared_job_id)
      || typeof supplied.lease_token !== "string" || !uuidPattern.test(supplied.lease_token)) {
      return NextResponse.json({ error: "invalid_request" }, { status: 400, headers: desktopNoStoreHeaders });
    }
    let credential: string;
    try { credential = digestDeviceSecret("device-credential", sharedDeviceCredential(request)); }
    catch { return NextResponse.json({ error: "unauthorized" }, { status: 401, headers: desktopNoStoreHeaders }); }
    result = await (service.schema("atum") as any).rpc("reserve_shared_group_model_request", {
      actor: authorization.userId, credential, job_id: supplied.shared_job_id,
      lease: supplied.lease_token, model_alias: targetAlias, request_id: supplied.request_id,
    });
  } else {
    const reserved = await reserveManagedTurn({
      service, request, userId: authorization.userId, token: authorization.token,
      alias: targetAlias, requestId: supplied.request_id,
    });
    if (reserved.response) return reserved.response;
    return NextResponse.json(reserved.data, { status: 201, headers: desktopNoStoreHeaders });
  }
  const { data, error } = result;
  if (error) {
    const code = error.message === "insufficient_protons" ? "insufficient_protons"
      : error.message === "authentication_required" ? "authentication_expired"
      : error.message === "owner_managed_kill_switch" ? "managed_model_disabled"
      : error.message === "owner_managed_denied" ? "denied"
      : error.message === "managed_request_cancelled" || error.message === "managed_request_conflict" ? error.message
      : error.message === "funding_required" || error.message === "model_reserved" ? error.message
      : error.code === "42501" || error.code === "28000" ? "denied"
      : "managed_model_unavailable";
    const status = code === "insufficient_protons" ? 402 : code === "authentication_expired" ? 401
      : code === "denied" || code === "funding_required" || code === "model_reserved" ? 403
      : code === "managed_request_cancelled" || code === "managed_request_conflict" ? 409 : 503;
    return NextResponse.json({ error: code }, { status, headers: desktopNoStoreHeaders });
  }
  if (data?.state === "reconciliation_pending") {
    return NextResponse.json({ error: "reconciliation_pending" }, { status: 409, headers: desktopNoStoreHeaders });
  }
  return NextResponse.json(data, { status: 201, headers: desktopNoStoreHeaders });
}


export async function DELETE(request: Request) {
  const authorization = await authorizeDesktop(request);
  if (authorization.response) return authorization.response;
  const body = await request.json().catch(() => null);
  if (!body || typeof body !== "object" || Array.isArray(body)
      || Object.keys(body).some(key => !["reservation_id", "request_id"].includes(key))
      || (body.reservation_id === undefined && body.request_id === undefined)
      || [body.reservation_id, body.request_id].some(value => value !== undefined && (typeof value !== "string" || !uuidPattern.test(value)))) {
    return NextResponse.json({ error: "invalid_request" }, { status: 400, headers: desktopNoStoreHeaders });
  }
  const service = createServiceRoleClient();
  if (!service) return NextResponse.json({ error: "managed_model_unavailable" }, { status: 503, headers: desktopNoStoreHeaders });
  const { data, error } = await (service.schema("atum") as any).rpc("cancel_managed_turn", {
    target_subject_id: authorization.userId, target_reservation_id: body.reservation_id ?? null,
    target_request_id: body.request_id ?? null,
  });
  if (error) return NextResponse.json({ error: "managed_model_unavailable" }, { status: 503, headers: desktopNoStoreHeaders });
  return NextResponse.json(data, { status: 200, headers: desktopNoStoreHeaders });
}

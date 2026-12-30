import "server-only";

import { NextResponse } from "next/server";
import { AppLaunchRedeemRequestSchema } from "@atum/protocol";

import {
  LAUNCH_RESPONSE_HEADERS,
  launchCodeHash,
  launchCodePending,
  launchRedeemOutcome,
  launchRequestDigest,
  type AppLaunchRedeemError,
} from "@/lib/app-launch";
import { authenticateInboundApp, type AuthenticatedApp, type AuthenticatedDatabaseApp } from "@/lib/app-credential-auth";
import { readBearer, readClaimJson } from "@/lib/claims/server";
import { consumeAppLaunchRedeem } from "@/lib/rate-limit";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";

type AppLaunchRedeemRequest = ReturnType<typeof AppLaunchRedeemRequestSchema.parse>;

/** Only a database-issued credential row carries launch authority; env and legacy maps never do. */
function isDatabaseApp(app: AuthenticatedApp | null): app is AuthenticatedDatabaseApp {
  return app !== null && app.source === "database"
    && typeof (app as AuthenticatedDatabaseApp).appUuid === "string"
    && typeof (app as AuthenticatedDatabaseApp).credentialId === "string";
}

const STATUS: Record<AppLaunchRedeemError, number> = {
  launch_code_invalid: 404,
  app_credential_invalid: 401,
  app_version_incompatible: 409,
  temporarily_unavailable: 503,
};

function fail(error: AppLaunchRedeemError, retryAfterSeconds?: number) {
  const headers: Record<string, string> = { ...LAUNCH_RESPONSE_HEADERS };
  if (retryAfterSeconds !== undefined) headers["retry-after"] = String(retryAfterSeconds);
  return NextResponse.json({ error }, { status: STATUS[error] ?? 503, headers });
}

/**
 * atum.app-launch-redeem/1. The app presents its own database-issued
 * credential carrying `launch.redeem`; legacy and environment credential maps
 * never acquire launch authority. The row is looked up by the code hash and
 * the authenticated app id; the signed envelope binds everything else.
 */
export async function POST(request: Request) {
  const service = createServiceRoleClient();
  if (!service) return fail("temporarily_unavailable");

  const app = await authenticateInboundApp(service, readBearer(request), "launch.redeem");
  if (!isDatabaseApp(app)) return fail("app_credential_invalid");

  const json = await readClaimJson(request);
  const parsed = json === null ? null : AppLaunchRedeemRequestSchema.safeParse(json);
  const body = parsed?.success ? (parsed.data as AppLaunchRedeemRequest) : null;
  const codeHash = body ? launchCodeHash(body.code) : undefined;

  // Only a code the database reports as waiting for its signature draws on
  // the pending ceilings (per code, per credential, per app); everything
  // else, including malformed requests, spends the general budgets. The probe
  // failing reads as "not pending".
  const pending = codeHash ? await launchCodePending(service, app.appUuid, codeHash).catch(() => false) : false;
  const limit = await consumeAppLaunchRedeem(
    service, app.credentialId, app.appUuid, pending && codeHash ? { codeHash } : null,
  ).catch(() => null);
  if (!limit) return fail("temporarily_unavailable");
  if (!limit.allowed) return fail("temporarily_unavailable", limit.retryAfterSeconds);
  if (!body || !codeHash) return fail("launch_code_invalid");

  const { data, error } = await service.schema("atum").rpc("redeem_app_launch_code", {
    target_app_id: app.appUuid,
    candidate_code_hash: codeHash,
    stable_idempotency_key: body.idempotency_key,
    canonical_request_digest: launchRequestDigest("launch.redeem", {
      app_id: app.appUuid,
      code_hash: codeHash,
    }),
  });
  const outcome = launchRedeemOutcome(data, error);
  if (outcome.status === "pending") return fail("temporarily_unavailable", 1);
  if (outcome.status === "invalid") return fail("launch_code_invalid");
  if (outcome.status === "unavailable") return fail("temporarily_unavailable");
  return NextResponse.json(outcome.wire, { status: 200, headers: LAUNCH_RESPONSE_HEADERS });
}

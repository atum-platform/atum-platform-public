import "server-only";

import { NextResponse } from "next/server";

import { expireAppLaunchCodes, purgeTerminalAppLaunchRows } from "@/lib/app-launch";
import { roomVerifierCanary } from "@/lib/app-bots/room-verifier-canary";
import { purgeAppBotStartRequests } from "@/lib/app-bots/start-retention";
import { isAuthorizedCronRequest } from "@/lib/cron-auth";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const maxDuration = 30;

export function GET(request: Request) {
  return POST(request);
}

/**
 * Bounded launch-code expiry sweep. Redemption observes expiry synchronously,
 * so this only terminalises rows nobody came back for and retires launch keys
 * whose verification overlap has ended; it can never touch a redeemed row.
 */
export async function POST(request: Request) {
  if (!isAuthorizedCronRequest(request)) {
    return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  }
  // This is one GET-only Synapse read through the same dedicated credential
  // and tunnel rule as Start chat. Its helper emits only a closed alert code,
  // independently of database-maintenance availability.
  const canaryPromise = roomVerifierCanary().catch(() => {
    console.warn("atum_room_verifier_canary", { code: "unavailable" });
    return { code: "unavailable" as const };
  });
  const service = createServiceRoleClient();
  if (!service) {
    await canaryPromise;
    return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  }
  try {
    const metrics = await expireAppLaunchCodes(service);
    // Retention is best-effort behind expiry: a purge failure is reported, not
    // allowed to hide the expiry result. Run the independent purges concurrently
    // alongside the already-in-flight room verifier canary.
    const [verifierCanary, retention, startRetention, intakeRetention] = await Promise.all([
      canaryPromise,
      purgeTerminalAppLaunchRows(service).catch(() => ({ error: "app_launch_purge_unavailable" as const })),
      purgeAppBotStartRequests(service).catch(() => ({ error: "app_bot_start_purge_unavailable" as const })),
      // Intake expiry is enforced on reads. The sweep removes expired retry material.
      (async () => {
        const { data, error } = await service.schema("atum").rpc("prune_app_intake_sessions");
        if (error || !Number.isInteger(data) || Number(data) < 0) throw new Error("app_intake_purge_unavailable");
        return { purged: Number(data) };
      })().catch(() => ({ error: "app_intake_purge_unavailable" as const })),
    ]);
    console.info("app launch expiry sweep", { ...metrics, retention, startRetention, intakeRetention, verifierCanary });
    return NextResponse.json({ launch_expiry: metrics, launch_retention: retention,
      app_bot_start_retention: startRetention, app_intake_retention: intakeRetention, room_verifier_canary: verifierCanary });
  } catch {
    await canaryPromise;
    console.error("app launch expiry sweep failed");
    return NextResponse.json({ error: "launch_expiry_unavailable" }, { status: 503 });
  }
}

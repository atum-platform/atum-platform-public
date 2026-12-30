import "server-only";

import { runAppSubmissionCleanup } from "@/lib/app-submissions/cleanup";
import { intakeJson } from "@/lib/app-submissions/http";
import { isAuthorizedCronRequest } from "@/lib/cron-auth";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 60;

async function handle(request: Request) {
  if (!isAuthorizedCronRequest(request)) {
    return intakeJson({ error: "unauthorized" }, 401);
  }
  const service = createServiceRoleClient();
  if (!service) return intakeJson({ error: "temporarily_unavailable" }, 503);
  try {
    const result = await runAppSubmissionCleanup(service);
    console.info("app submission quarantine cleanup", result);
    return intakeJson(result);
  } catch {
    console.error("app submission quarantine cleanup failed");
    return intakeJson({ error: "temporarily_unavailable" }, 503);
  }
}

export function GET(request: Request) {
  return handle(request);
}

export function POST(request: Request) {
  return handle(request);
}

import "server-only";

import { NextResponse } from "next/server";

import { isAuthorizedCronRequest } from "@/lib/cron-auth";
import {
  claimAddressedRoomJobs,
  claimPrivateAdvisorySpecialistJobs,
  claimSpecialistTurnJobs,
  processAddressedRoomJob,
  processPrivateAdvisorySpecialistJob,
  processSpecialistTurnJob,
} from "@/lib/specialists/dispatch";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const maxDuration = 180;

// Vercel Cron invokes scheduled paths with GET and an `Authorization: Bearer
// $CRON_SECRET` header, so the scheduled sweep is exposed under both verbs.
// Existing POST callers are unchanged.
export function GET(request: Request) {
  return POST(request);
}

export async function POST(request: Request) {
  if (!isAuthorizedCronRequest(request)) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const service = createServiceRoleClient();
  if (!service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });

  try {
    const [jobs, roomJobs, advisoryJobs] = await Promise.all([
      claimSpecialistTurnJobs(service, 3),
      claimAddressedRoomJobs(service, 3),
      claimPrivateAdvisorySpecialistJobs(service, 3),
    ]);
    const results = await Promise.all(jobs.map(async (job) => ({
      id: job.id,
      state: await processSpecialistTurnJob(service, job),
    })).concat(roomJobs.map(async (job) => ({
      id: job.id,
      state: await processAddressedRoomJob(service, job),
    }))).concat(advisoryJobs.map(async (job) => ({
      id: job.id,
      state: await processPrivateAdvisorySpecialistJob(service, job),
    }))));
    console.info("specialist turn sweep", {
      claimed: jobs.length + roomJobs.length + advisoryJobs.length,
      completed: results.filter((result) => result.state === "completed").length,
      failed: results.filter((result) => result.state === "failed").length,
    });
    return NextResponse.json({ claimed: jobs.length + roomJobs.length + advisoryJobs.length, results });
  } catch {
    return NextResponse.json({ error: "dispatch_unavailable" }, { status: 503 });
  }
}

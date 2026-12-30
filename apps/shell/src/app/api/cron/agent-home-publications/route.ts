import "server-only";

import { NextResponse } from "next/server";
import { runAgentHomePublicationSweep, runAgentSweepPublicationSweep } from "@/lib/agent-home-publication-runtime";
import { isAuthorizedCronRequest } from "@/lib/cron-auth";

import { runTeamSpaceScheduledPosts } from "@/lib/team-space-scheduled-worker";

export const runtime = "nodejs";
export const maxDuration = 60;

export function GET(request: Request) {
  return POST(request);
}

export async function POST(request: Request) {
  if (!isAuthorizedCronRequest(request)) {
    return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  }
  const [publication, scheduled] = await Promise.allSettled([recoverPublications(), runTeamSpaceScheduledPosts()]);
  if (scheduled.status === "rejected") {
    console.error("Team Space scheduled post sweep failed");
    return NextResponse.json({ error: "scheduled_posts_unavailable" }, { status: 503 });
  }
  if (scheduled.value) console.info("Team Space scheduled post sweep", scheduled.value);
  return publication.status === "fulfilled" ? publication.value
    : NextResponse.json({ error: "publication_unavailable" }, { status: 503 });
}

async function recoverPublications() {
  if (process.env.ATUM_AGENT_HOME_PUBLICATION_ENABLED !== "true") {
    try {
      // The general rollout flag stays authoritative for ordinary rows. Settled sweep offers keep
      // their own durable recovery so a retry deadline is not stranded while the flag is off.
      const sweep = await runAgentSweepPublicationSweep();
      console.info("agent sweep publication recovery", sweep);
      return NextResponse.json({ disabled: true, sweep });
    } catch {
      console.error("agent sweep publication recovery failed");
      return NextResponse.json({ error: "publication_unavailable" }, { status: 503 });
    }
  }
  try {
    const result = await runAgentHomePublicationSweep();
    console.info("agent home publication sweep", result);
    return NextResponse.json(result);
  } catch {
    console.error("agent home publication sweep failed");
    return NextResponse.json({ error: "publication_unavailable" }, { status: 503 });
  }
}

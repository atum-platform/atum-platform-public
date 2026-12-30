import { loadMissionControlActivity, queryLimit } from "@/lib/admin-mission-control";
import { missionControlClient, privateHeaders, unavailable } from "../access";

export const dynamic = "force-dynamic";

export async function GET(request: Request) {
  const client = await missionControlClient();
  if (client instanceof Response) return client;
  const params = new URL(request.url).searchParams;
  const since = params.get("since");
  if (since !== null && (since.length > 40 || !Number.isFinite(Date.parse(since)))) {
    return Response.json({ error: "invalid_since" }, { status: 400, headers: privateHeaders });
  }
  const activity = await loadMissionControlActivity(client, since ? new Date(since).toISOString() : null, queryLimit(params.get("limit"), 50));
  return activity ? Response.json(activity, { headers: privateHeaders }) : unavailable();
}

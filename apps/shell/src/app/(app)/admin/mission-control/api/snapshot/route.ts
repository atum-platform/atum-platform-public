import { loadMissionControl, parseMissionControlQuery } from "@/lib/admin-mission-control";
import { missionControlClient, privateHeaders } from "../access";

export const dynamic = "force-dynamic";

export async function GET(request: Request) {
  const client = await missionControlClient();
  if (client instanceof Response) return client;
  const query = parseMissionControlQuery(new URL(request.url).searchParams);
  return Response.json(await loadMissionControl(client, query), { headers: privateHeaders });
}

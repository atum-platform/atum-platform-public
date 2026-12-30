import { loadMissionControlPeople, parseMissionControlQuery } from "@/lib/admin-mission-control";
import { missionControlClient, privateHeaders, unavailable } from "../access";

export const dynamic = "force-dynamic";

export async function GET(request: Request) {
  const client = await missionControlClient();
  if (client instanceof Response) return client;
  const query = parseMissionControlQuery(new URL(request.url).searchParams);
  const { people, emailPartial } = await loadMissionControlPeople(client, query);
  if (!people) return unavailable();
  return Response.json(people, {
    headers: emailPartial ? { ...privateHeaders, "X-Atum-Admin-Partial": "email" } : privateHeaders,
  });
}

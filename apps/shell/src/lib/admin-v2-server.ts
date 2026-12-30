// Server side of the owner console v2: the one gate plus the frame every page needs.
import { notFound } from "next/navigation";
import type { AdminRpcClient } from "@/lib/admin-dashboard";
import { admittedAdmin, type AdminViewer } from "@/lib/admin-gate";
import { loadMissionControl } from "@/lib/admin-mission-control";
import type { McQuery } from "@/lib/admin-mission-control-view";
import { consoleFrame, type ConsoleFrame, type V2Snapshot } from "@/lib/admin-v2-adapter";
import { createServiceRoleClient } from "@/lib/supabase/service";

export interface OpenConsole {
  actor: AdminViewer;
  service: AdminRpcClient;
  raw: NonNullable<ReturnType<typeof createServiceRoleClient>>;
}

/** Same gate as every console page, rechecked per request; anyone else gets a content-free 404. */
export async function openConsole(): Promise<OpenConsole> {
  const actor = await admittedAdmin();
  if (!actor) notFound();
  const service = createServiceRoleClient();
  if (!service) notFound();
  return { actor, service: service as unknown as AdminRpcClient, raw: service };
}

export const DEFAULT_QUERY: McQuery = { filter: "all", search: "", sort: "last_active", cursor: null };

/** The Mission control snapshot doubles as the frame: rail counts, watchdog line, data checks. */
export async function loadFrame(service: AdminRpcClient, query: McQuery = DEFAULT_QUERY): Promise<{ snapshot: V2Snapshot; frame: ConsoleFrame }> {
  const snapshot = await loadMissionControl(service, query);
  return { snapshot, frame: consoleFrame(snapshot) };
}

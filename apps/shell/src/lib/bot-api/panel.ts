import "server-only";
import { createHash } from "node:crypto";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { launchCodeHash } from "@/lib/app-launch";
import type { ParsedBotToken } from "./security";
import { BotApiHttpError } from "./errors";

export async function botPanelMethod(method: "redeemLaunch" | "getLinkAttempt" | "completeLink" | "reportBinding" | "authorizeLaunch", token: ParsedBotToken, body: Record<string, unknown>) {
  const service = createServiceRoleClient();
  if (!service) throw new BotApiHttpError(503, "Service Unavailable");
  const auth = { p_key: token.keyId, p_digest: token.digest };
  const call = method === "redeemLaunch" ? { name: "bot_panel_redeem", args: {
    ...auth, p_hash: launchCodeHash(String(body.code)), p_idempotency: body.idempotency_key,
    p_request_digest: createHash("sha256").update(JSON.stringify(body)).digest("hex"),
    p_version: body.app_version_id, p_audience: body.audience, p_route: body.route_id ?? null,
  } } : method === "completeLink" ? { name: "bot_panel_complete_link", args: { ...auth, p_receipt: body } }
    : method === "reportBinding" ? { name: "bot_panel_report_binding", args: {
      ...auth, p_user: body.user_id, p_state: body.state, p_report_id: body.report_id, p_report_seq: body.report_seq,
    } }
    : method === "getLinkAttempt" ? { name: "bot_panel_link_attempt", args: { ...auth, p_user: body.user_id } }
    : { name: "bot_panel_authorize", args: { ...auth, p_launch: body.launch_id } };
  const { data, error } = await service.schema("atum").rpc(call.name, call.args);
  if (error) {
    if (error.message === "bot_api_report_seq_conflict") throw new BotApiHttpError(409, "Conflict: report_seq_conflict");
    if (error.message === "bot_api_not_found") throw new BotApiHttpError(400, "Bad Request: chat not found");
    if (error.message.includes("signature_pending")) throw new BotApiHttpError(503, "Service Unavailable: signature pending", 1);
    if (error.message.includes("unauthorized")) throw new BotApiHttpError(401, "Unauthorized");
    if (["bot_api_invalid", "bot_api_idempotency_conflict", "bot_api_stale_epoch"].some(code => error.message.includes(code))) {
      throw new BotApiHttpError(400, "Bad Request: invalid panel operation");
    }
    throw new BotApiHttpError(503, "Service Unavailable: panel authority unavailable");
  }
  return data;
}

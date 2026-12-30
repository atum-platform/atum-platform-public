import { z } from "zod";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";

const uuid = z.string().regex(/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u);
const dispatch = { dispatchId: uuid };
const assignment = {
  ...dispatch,
  operation: z.literal("assign"),
  cardRevision: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  agentId: uuid,
  category: z.string().regex(/^[a-z][a-z0-9_-]{0,47}$/u),
};
const HumanCommand = z.discriminatedUnion("operation", [
  z.strictObject(assignment),
  z.strictObject({ ...dispatch, operation: z.literal("revoke") }),
]);
const native = { ...dispatch, nativeTaskId: z.string().regex(/^t_[a-z0-9]{6,32}$/u) };
export const BoardExecutionHostCommand = z.discriminatedUnion("operation", [
  z.strictObject({ ...assignment, cardId: uuid }),
  z.strictObject({ operation: z.literal("poll") }),
  z.strictObject({ operation: z.literal("mount"), channelId: uuid.optional() }),
  z.strictObject({ operation: z.literal("capability") }),
  z.strictObject({ ...dispatch, operation: z.literal("inspect") }),
  z.strictObject({ ...native, operation: z.literal("enqueue") }),
  z.strictObject({ ...native, operation: z.literal("claim") }),
  z.strictObject({ ...native, operation: z.literal("check") }),
  z.strictObject({ ...native, operation: z.literal("receipt"), outcome: z.enum(["succeeded", "failed"]),
    summary: z.string().min(1).max(16000).nullable() }),
]);

export async function companyBoardExecutionHuman(
  rpc: Rpc, actor: string, company: string, card: string | undefined,
  enabled: boolean, method: string, body?: unknown,
) {
  if (card === undefined && method === "GET") {
    if (!enabled) return { assignToAgent: false, categories: [], agentIds: [] };
    return rpc("company_board_execution_capability", { p_actor: actor, p_company: company });
  }
  if (!card || !uuid.safeParse(card).success) throw new MatrixAuthorityError(400);
  if (!enabled) throw new MatrixAuthorityError(503);
  const input = method === "GET" ? { operation: "list" } : HumanCommand.safeParse(body);
  if ("success" in input && !input.success) throw new MatrixAuthorityError(400);
  return rpc("company_board_execution_human", {
    p_actor: actor, p_company: company, p_card: card, p_input: "success" in input ? input.data : input,
  });
}

import { z } from "zod";

/** Frozen by `spec/agent-source-gates/v1`. */
export const AGENT_SOURCE_GATES_PROFILE = "atum.agent-source-gates/1" as const;
export const AGENT_SOURCE_GATES_MAX_ROUTE_BYTES = 4_096;

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const revision = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);

export const AgentSourceGateMapSchema = z.object({
  google: z.boolean(),
  folders: z.boolean(),
  messages: z.boolean(),
  browser: z.boolean(),
  location: z.boolean(),
  team_spaces: z.boolean(),
}).strict();
export type AgentSourceGateMap = z.infer<typeof AgentSourceGateMapSchema>;

export const AgentSourceGateSnapshotSchema = z.object({
  profile: z.literal(AGENT_SOURCE_GATES_PROFILE),
  revision,
  gates: AgentSourceGateMapSchema,
}).strict();
export type AgentSourceGateSnapshot = z.infer<typeof AgentSourceGateSnapshotSchema>;

export const AgentSourceGateWriteSchema = z.object({
  profile: z.literal(AGENT_SOURCE_GATES_PROFILE),
  requestId: uuid,
  expectedRevision: revision,
  gates: AgentSourceGateMapSchema,
}).strict();
export type AgentSourceGateWrite = z.infer<typeof AgentSourceGateWriteSchema>;

export const AgentSourceGateWriteConflictSchema = z.object({
  profile: z.literal(AGENT_SOURCE_GATES_PROFILE),
  error: z.literal("revision_conflict"),
  current: AgentSourceGateSnapshotSchema,
}).strict();
export type AgentSourceGateWriteConflict = z.infer<typeof AgentSourceGateWriteConflictSchema>;

export const AgentSourceGateWriteResultSchema = z.union([
  AgentSourceGateSnapshotSchema,
  AgentSourceGateWriteConflictSchema,
]);
export type AgentSourceGateWriteResult = z.infer<typeof AgentSourceGateWriteResultSchema>;

import { z } from "zod";
import { AgentSourceGateMapSchema } from "@atum/protocol";

const revision = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const snapshot = z.object({ profile: z.literal("atum.agent-source-gates/2"), revision,
  gates: AgentSourceGateMapSchema }).strict();
export const AgentSourceGateWriteV2Schema = z.object({
  profile: z.literal("atum.agent-source-gates/2"), requestId: uuid, expectedRevision: revision,
  gates: AgentSourceGateMapSchema, mode: z.enum(["set", "narrow"]), mergeId: uuid.optional(),
}).strict().refine(input => input.mergeId === undefined || input.mode === "narrow");
export const AgentSourceGateWriteV2ResultSchema = z.union([snapshot,
  z.object({ profile: z.literal("atum.agent-source-gates/2"), error: z.literal("revision_conflict"),
    current: snapshot }).strict()]);

const narrowingDevice = z.object({ deviceId: z.string().regex(/^[!-~]{1,255}$/u).nullable(),
  deviceServiceId: uuid.nullable(), deviceName: z.string().min(1).max(64).nullable(),
  narrowedAt: revision }).strict();
const devices = z.array(narrowingDevice);
export const AgentSourceGateReadV2Schema = snapshot.extend({
  authority: z.enum(["legacy", "account"]),
  narrowingDevices: z.object({ google: devices, folders: devices, messages: devices,
    browser: devices, location: devices, team_spaces: devices }).strict(),
}).strict();

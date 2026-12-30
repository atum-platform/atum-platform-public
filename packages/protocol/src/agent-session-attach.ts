import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

import {
  AgentGrantAckSchema,
  AgentSessionRefusalStatusSchema,
  AgentSessionStateSchema,
  AgentSessionTransportErrorCodeSchema,
} from "./agent-session.js";
import { dateTimeSchema, uuidSchema } from "./internal-schemas.js";

export const AGENT_SESSION_ATTACH_PROFILE = "atum.agent-session-attach/1" as const;
export const AgentSessionAttachProfileSchema = z.literal(AGENT_SESSION_ATTACH_PROFILE);

const POSTGRES_INTEGER_MAX = 2_147_483_647;
const machineIdSchema = z.string().min(1).check(utf16Max(200))
  .regex(/^[A-Za-z0-9][A-Za-z0-9._:-]*$/, "machine ids must be bounded opaque identifiers");
const scalarBoundedString = (minimum: number, maximum: number) => z.string().refine((value) => {
  const length = Array.from(value).length;
  const containsUnpairedSurrogate = Array.from(value).some((scalar) => {
    const codePoint = scalar.codePointAt(0)!;
    return codePoint >= 0xd800 && codePoint <= 0xdfff;
  });
  return !containsUnpairedSurrogate && length >= minimum && length <= maximum;
}, `must contain ${minimum}..${maximum} Unicode scalar values`);
const byteBoundedString = (minimum: number, maximum: number) => z.string().refine((value) => {
  const length = new TextEncoder().encode(value).length;
  return length >= minimum && length <= maximum;
}, `must contain ${minimum}..${maximum} UTF-8 bytes`);
const postgresPositiveIntegerSchema = z.number().int().min(1).max(POSTGRES_INTEGER_MAX);
const postgresNonnegativeIntegerSchema = z.number().int().min(0).max(POSTGRES_INTEGER_MAX);
const clientVersionSchema = scalarBoundedString(1, 100).regex(/^\S+$/u);
const sessionLeaseTokenSchema = byteBoundedString(16, 512)
  .regex(/^[\x21-\x7e]+$/, "lease tokens must be bounded opaque ASCII");

const PendingOwnerRequestBaseSchema = z.object({
  request_id: uuidSchema,
  sequence: postgresPositiveIntegerSchema,
  conversation_id: uuidSchema,
  message_id: uuidSchema,
  requested_at: dateTimeSchema,
  locale: scalarBoundedString(2, 35),
  delivery_count: postgresPositiveIntegerSchema,
});

export const PendingOwnerRequestSchema = z.discriminatedUnion("state", [
  PendingOwnerRequestBaseSchema.extend({
    state: z.literal("pending"),
    text: byteBoundedString(1, 16_384),
  }).strict(),
  PendingOwnerRequestBaseSchema.extend({
    state: z.literal("recalled"),
  }).strict(),
]);

const PendingOwnerRequestListSchema = z.array(PendingOwnerRequestSchema).max(20)
  .superRefine((requests, context) => {
    requests.forEach((request, index) => {
      if (index > 0 && request.sequence <= requests[index - 1]!.sequence) {
        context.addIssue({
          code: "custom",
          path: [index, "sequence"],
          message: "owner requests must be strictly ascending by sequence",
        });
      }
    });
  });

export const AgentSessionClaimSchema = z.object({
  profile: AgentSessionAttachProfileSchema,
  boot_id: machineIdSchema,
  client_version: clientVersionSchema,
  claim_key: machineIdSchema,
}).strict();

const AgentSessionClaimedStateSchema = z.object({
  session_id: uuidSchema,
  session_state: AgentSessionStateSchema,
  session_lease_token: sessionLeaseTokenSchema,
  session_lease_fence: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  lease_expires_at: dateTimeSchema,
  hard_expires_at: dateTimeSchema,
  next_heartbeat_seconds: z.number().int().min(1).max(300),
  locale: scalarBoundedString(2, 35),
  origin_conversation_id: uuidSchema,
  accepted_through_sequence: z.number().int().min(0).max(20_000),
  closed_through_request_sequence: postgresNonnegativeIntegerSchema,
}).strict();

export const AgentSessionClaimResultSchema = z.discriminatedUnion("result", [
  z.object({
    profile: AgentSessionAttachProfileSchema,
    result: z.literal("none"),
    next_poll_seconds: z.number().int().min(1).max(60),
  }).strict(),
  z.object({
    profile: AgentSessionAttachProfileSchema,
    result: z.literal("claimed"),
    replayed: z.boolean(),
    session: AgentSessionClaimedStateSchema,
    requests: PendingOwnerRequestListSchema,
    grants: z.array(AgentGrantAckSchema).max(64),
  }).strict(),
]);

const RequestSequenceListSchema = z.array(postgresPositiveIntegerSchema).max(20)
  .superRefine((sequences, context) => {
    sequences.forEach((sequence, index) => {
      if (index > 0 && sequence <= sequences[index - 1]!) {
        context.addIssue({
          code: "custom",
          path: [index],
          message: "request sequences must be unique and strictly ascending",
        });
      }
    });
  });

export const AgentSessionHeartbeatSchema = z.object({
  profile: AgentSessionAttachProfileSchema,
  boot_id: machineIdSchema,
  session_lease_token: sessionLeaseTokenSchema,
  session_lease_fence: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  sent_at: dateTimeSchema,
  acknowledged_request_sequences: RequestSequenceListSchema.optional(),
  completed_request_sequences: RequestSequenceListSchema.optional(),
}).strict();

export const AgentSessionHeartbeatAckSchema = z.object({
  profile: AgentSessionAttachProfileSchema,
  status: z.literal("ok"),
  session_id: uuidSchema,
  session_state: AgentSessionStateSchema,
  accepted_through_sequence: z.number().int().min(0).max(20_000),
  replayed: z.boolean(),
  lease_expires_at: dateTimeSchema,
  hard_expires_at: dateTimeSchema,
  next_heartbeat_seconds: z.number().int().min(1).max(300),
  grants: z.array(AgentGrantAckSchema).max(64),
  requests: PendingOwnerRequestListSchema,
  closed_through_request_sequence: postgresNonnegativeIntegerSchema,
  open_request_count: postgresNonnegativeIntegerSchema,
}).strict();

export const AgentSessionAttachRefusalSchema = z.object({
  profile: AgentSessionAttachProfileSchema,
  status: AgentSessionRefusalStatusSchema,
  session_id: uuidSchema,
  session_state: AgentSessionStateSchema,
  terminal_reason: scalarBoundedString(1, 100).optional(),
  accepted_through_sequence: z.number().int().min(0).max(20_000).optional(),
  retry_after_seconds: z.number().int().min(1).max(86_400).optional(),
}).strict();

export const AgentSessionAttachErrorSchema = z.object({
  profile: AgentSessionAttachProfileSchema,
  code: AgentSessionTransportErrorCodeSchema,
  retryable: z.boolean(),
  retry_after_seconds: z.number().int().min(1).max(86_400).optional(),
}).strict();

export const AgentSessionHeartbeatResponseSchema = z.union([
  AgentSessionHeartbeatAckSchema,
  AgentSessionAttachRefusalSchema,
  AgentSessionAttachErrorSchema,
]);

export const AgentSessionClaimResponseSchema = z.union([
  AgentSessionClaimResultSchema,
  AgentSessionAttachRefusalSchema,
  AgentSessionAttachErrorSchema,
]);

export type PendingOwnerRequest = z.infer<typeof PendingOwnerRequestSchema>;
export type AgentSessionClaim = z.infer<typeof AgentSessionClaimSchema>;
export type AgentSessionClaimResult = z.infer<typeof AgentSessionClaimResultSchema>;
export type AgentSessionClaimResponse = z.infer<typeof AgentSessionClaimResponseSchema>;
export type AgentSessionHeartbeat = z.infer<typeof AgentSessionHeartbeatSchema>;
export type AgentSessionHeartbeatAck = z.infer<typeof AgentSessionHeartbeatAckSchema>;
export type AgentSessionAttachRefusal = z.infer<typeof AgentSessionAttachRefusalSchema>;
export type AgentSessionAttachError = z.infer<typeof AgentSessionAttachErrorSchema>;

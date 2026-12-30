import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

import { ResourcePresentationIntentSchema } from "@atum-platform/specialist-protocol";
import { canonicalJson, parsePreservedJsonFrame } from "./host-fs.js";
import { dateTimeSchema, sha256Schema, uuidSchema } from "./internal-schemas.js";

const deviceBoundedMachineIdSchema = z.string().trim().min(1).check(utf16Max(200))
  .regex(/^[A-Za-z0-9][A-Za-z0-9._:-]*$/, "machine ids must be bounded opaque identifiers");
const deviceTextSchema = (maximum: number) => z.string().trim().min(1).check(utf16Max(maximum))
  .refine((value) => !/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Cs}\p{Co}]/u.test(value),
    "device text cannot contain control or invisible direction characters");

export const DeviceResourceRefSchema = z.object({
  kind: z.enum(["artifact", "document", "image", "file"]),
  resource_id: deviceBoundedMachineIdSchema,
  type: z.string().trim().min(1).check(utf16Max(100)),
  title: deviceTextSchema(500),
  status: z.literal("ready"),
  presentation: ResourcePresentationIntentSchema.optional(),
}).strict();

export const DeviceTransportErrorCodeSchema = z.enum([
  "invalid_request", "unauthorized", "revoked", "not_found", "policy_denied",
  "action_expired", "pairing_expired", "pairing_consumed", "idempotency_conflict",
  "lease_conflict", "reconciliation_required", "rate_limited", "update_required",
  "provider_unavailable",
]);

export const AGENT_SESSION_PROFILE = "atum.agent-session/1" as const;
export const AGENT_GRANT_SIGNING_DOMAIN = "atum.agent-grant.v1\0" as const;
export const AGENT_GRANT_DELIVERY_PROFILE = "atum.agent-grant-delivery/1" as const;

const machineIdSchema = z.string().trim().min(1).check(utf16Max(200))
  .regex(/^[A-Za-z0-9][A-Za-z0-9._:-]*$/, "machine ids must be bounded opaque identifiers");
const byteBoundedString = (minimum: number, maximum: number) => z.string().refine((value) => {
  const length = new TextEncoder().encode(value).length;
  return length >= minimum && length <= maximum;
}, `must contain ${minimum}..${maximum} UTF-8 bytes`);
const scalarBoundedString = (minimum: number, maximum: number) => z.string().refine((value) => {
  const length = Array.from(value).length;
  return length >= minimum && length <= maximum;
}, `must contain ${minimum}..${maximum} Unicode scalar values`);
const text = (maximum: number) => scalarBoundedString(1, maximum);

export const AgentSessionProfileSchema = z.literal(AGENT_SESSION_PROFILE);
export const AgentSessionStateSchema = z.enum([
  "running", "waiting_approval", "completed", "interrupted", "expired", "revoked", "failed",
]);
export const AgentGrantStateSchema = z.enum([
  "proposed", "approved", "declined", "expired", "cancelled", "revoked", "consumed",
]);

export const AgentSessionAuthoritySchema = z.object({
  profile: AgentSessionProfileSchema,
  boot_id: machineIdSchema,
  session_lease_token: z.string().check(utf16Min(16)).check(utf16Max(512)),
  session_lease_fence: z.number().int().positive(),
}).strict();

export const AgentGrantEffectSchema = z.object({
  statement: scalarBoundedString(0, 500).optional(),
  items: z.array(z.object({ label: text(40), value: text(120) }).strict()).max(12).optional(),
  paths: z.array(text(1_024)).max(32).optional(),
}).strict();

export const AgentGrantProposeSchema = AgentSessionAuthoritySchema.extend({
  proposal_key: machineIdSchema,
  request_id: uuidSchema.optional(),
  label: text(160),
  command: byteBoundedString(1, 65_536),
  command_medium: text(40),
  effect: AgentGrantEffectSchema,
  effect_measured: z.boolean(),
  claimed_domain: text(40).optional(),
  reversible: z.boolean(),
  cancellable: z.boolean(),
  requested_expires_in_seconds: z.number().int().positive().max(600).optional(),
}).strict().superRefine((value, context) => {
  if (value.effect_measured && (value.effect.items?.length ?? 0) + (value.effect.paths?.length ?? 0) === 0) {
    context.addIssue({ code: "custom", path: ["effect"], message: "a measured effect requires items or paths" });
  }
});

export const AgentGrantProposeResponseSchema = z.object({
  profile: AgentSessionProfileSchema,
  grant_id: uuidSchema,
  // Idempotent replay reports the durable state reached by the original grant.
  state: AgentGrantStateSchema,
  expires_at: dateTimeSchema,
  replayed: z.boolean(),
}).strict();

const RECEIPT_EFFECT_MAX_DEPTH = 32;
function validBoundedReceiptEffect(value: Record<string, unknown>): boolean {
  const stack: Array<{ value: unknown; depth: number }> = [{ value, depth: 0 }];
  const seen = new WeakSet<object>();
  while (stack.length > 0) {
    const current = stack.pop()!;
    if (current.value === null || typeof current.value === "string" || typeof current.value === "boolean") continue;
    if (typeof current.value === "number") {
      if (!Number.isSafeInteger(current.value)) return false;
      continue;
    }
    if (typeof current.value !== "object" || current.depth > RECEIPT_EFFECT_MAX_DEPTH) return false;
    if (seen.has(current.value)) return false;
    seen.add(current.value);
    if (!Array.isArray(current.value) && Object.getPrototypeOf(current.value) !== Object.prototype) return false;
    const children = Array.isArray(current.value) ? current.value : Object.values(current.value);
    for (const child of children) stack.push({ value: child, depth: current.depth + 1 });
  }
  try { return new TextEncoder().encode(canonicalJson(value)).length <= 8_192; }
  catch { return false; }
}
const receiptEffectSchema = z.record(z.string(), z.unknown()).refine(
  validBoundedReceiptEffect,
  `receipt effect must be JSON at depth <=${RECEIPT_EFFECT_MAX_DEPTH} and <=8192 canonical UTF-8 bytes`,
);

export const AgentReceiptSchema = z.object({
  receipt_key: machineIdSchema,
  sequence: z.number().int().positive().max(20_000),
  request_id: uuidSchema.optional(),
  operation: text(160),
  outcome: z.enum(["succeeded", "partial", "failed", "skipped"]),
  detail: scalarBoundedString(0, 500).optional(),
  // P6 intentionally permits arbitrary measured receipt facts, bounded by canonical bytes.
  effect: receiptEffectSchema,
  resource_refs: z.array(DeviceResourceRefSchema).max(16),
  grant_id: uuidSchema.optional(),
  started_at: dateTimeSchema,
  completed_at: dateTimeSchema,
}).strict();

export const AgentReceiptBatchSchema = AgentSessionAuthoritySchema.extend({
  sent_at: dateTimeSchema,
  receipts: z.array(AgentReceiptSchema).min(1).max(32),
}).strict().superRefine((value, context) => {
  validateReceiptSeries(value.receipts, context);
});

function validateReceiptSeries(
  receipts: readonly z.infer<typeof AgentReceiptSchema>[],
  context: z.RefinementCtx,
): void {
  const keys = new Set<string>();
  receipts.forEach((receipt, index) => {
    if (keys.has(receipt.receipt_key)) context.addIssue({ code: "custom", path: ["receipts", index, "receipt_key"], message: "receipt keys must be unique" });
    keys.add(receipt.receipt_key);
    if (index > 0 && receipt.sequence !== receipts[index - 1]!.sequence + 1) {
      context.addIssue({ code: "custom", path: ["receipts", index, "sequence"], message: "receipt sequences must be contiguous ascending" });
    }
  });
}

export const AgentSessionSettleSchema = AgentSessionAuthoritySchema.extend({
  outcome: z.enum(["completed", "failed", "interrupted"]),
  message: scalarBoundedString(0, 500),
  sent_at: dateTimeSchema,
  receipts: z.array(AgentReceiptSchema).max(32).optional(),
}).strict().superRefine((value, context) => {
  if (value.receipts) validateReceiptSeries(value.receipts, context);
});

export const GrantRequestSchema = z.object({
  protocol: z.literal(0),
  grant_id: uuidSchema,
  session_id: uuidSchema,
  request_id: uuidSchema,
  session_lease_fence: z.number().int().positive(),
  subject: z.object({ installation_id: uuidSchema }).strict(),
  command: byteBoundedString(1, 65_536),
  command_medium: text(40),
  effect: AgentGrantEffectSchema,
  effect_measured: z.boolean(),
  reversible: z.boolean(),
  cancellable: z.boolean(),
  claimed_domain: text(40).optional(),
  approved_at: dateTimeSchema,
  expires_at: dateTimeSchema,
  request_fingerprint: sha256Schema,
}).strict().superRefine((value, context) => {
  if (value.effect_measured && (value.effect.items?.length ?? 0) + (value.effect.paths?.length ?? 0) === 0) {
    context.addIssue({ code: "custom", path: ["effect"], message: "a measured effect requires items or paths" });
  }
});

export const SignedAgentGrantSchema = z.object({
  grant_request: GrantRequestSchema,
  // Exact opaque UTF-8 bytes authenticated by grant_request_signature.
  // Consumers must verify this string before parsing it as JSON.
  grant_request_canonical: byteBoundedString(1, 131_072),
  grant_request_key_id: z.string().regex(/^[!-~]{1,128}$/),
  grant_request_signature: z.string().regex(/^[A-Za-z0-9_-]{86}$/),
}).strict().superRefine(validateSignedGrantCanonicalBinding);

function validateSignedGrantCanonicalBinding(
  value: { grant_request: z.infer<typeof GrantRequestSchema>; grant_request_canonical: string },
  context: z.RefinementCtx,
): void {
  if (serializeAgentGrantRequest(value.grant_request) !== value.grant_request_canonical) {
    context.addIssue({ code: "custom", path: ["grant_request_canonical"], message: "grant request payload disagrees with canonical bytes" });
  }
}

const AgentGrantAckBaseSchema = z.object({
  grant_id: uuidSchema,
  state: AgentGrantStateSchema,
  expires_at: dateTimeSchema,
  grant_request: GrantRequestSchema.optional(),
}).strict();
const AgentGrantAckSignedSchema = z.object({
  grant_id: uuidSchema,
  state: AgentGrantStateSchema,
  expires_at: dateTimeSchema,
  grant_request: GrantRequestSchema,
  grant_request_canonical: byteBoundedString(1, 131_072),
  grant_request_key_id: z.string().regex(/^[!-~]{1,128}$/),
  grant_request_signature: z.string().regex(/^[A-Za-z0-9_-]{86}$/),
}).strict().superRefine(validateSignedGrantCanonicalBinding);
export const AgentGrantAckSchema = z.union([AgentGrantAckSignedSchema, AgentGrantAckBaseSchema]);

export const AgentSessionAckSchema = z.object({
  profile: AgentSessionProfileSchema,
  status: z.literal("ok"),
  session_id: uuidSchema,
  session_state: AgentSessionStateSchema,
  accepted_through_sequence: z.number().int().nonnegative().max(20_000),
  replayed: z.boolean(),
  lease_expires_at: dateTimeSchema,
  hard_expires_at: dateTimeSchema,
  next_heartbeat_seconds: z.number().int().positive().max(300),
  grants: z.array(AgentGrantAckSchema).max(64),
}).strict();

export const AgentSessionErrorCodeSchema = z.enum([
  "session_terminated", "session_not_live", "sequence_conflict", "receipt_budget_exhausted",
  "request_not_in_session", "grant_unsigned",
]);
export const AgentSessionRefusalStatusSchema = z.union([
  z.enum(["session_terminated", "session_not_live", "receipt_budget_exhausted", "grant_expired"]),
  z.literal("rate_limited"),
]);
export const AgentSessionRefusalSchema = z.object({
  profile: AgentSessionProfileSchema,
  status: AgentSessionRefusalStatusSchema,
  session_id: uuidSchema,
  session_state: AgentSessionStateSchema,
  terminal_reason: text(100).optional(),
  accepted_through_sequence: z.number().int().nonnegative().max(20_000).optional(),
  retry_after_seconds: z.number().int().positive().max(86_400).optional(),
}).strict();

// A distinct schema carries the route context the generic refusal envelope cannot infer.
export const AgentSessionReportRefusalSchema = AgentSessionRefusalSchema.extend({
  accepted_through_sequence: z.number().int().nonnegative().max(20_000),
}).strict();

export const AgentSessionResponseSchema = z.union([AgentSessionAckSchema, AgentSessionRefusalSchema]);
export const AgentSessionReportResponseSchema = z.union([AgentSessionAckSchema, AgentSessionReportRefusalSchema]);
export const AgentSessionTransportErrorCodeSchema = z.union([
  AgentSessionErrorCodeSchema,
  DeviceTransportErrorCodeSchema,
]);

export function serializeAgentGrantRequest(value: unknown): string {
  return canonicalJson(GrantRequestSchema.parse(value));
}

export function agentGrantSigningInput(canonical: string): Uint8Array {
  return new TextEncoder().encode(`${AGENT_GRANT_SIGNING_DOMAIN}${canonical}`);
}

function agentGrantSigningInputBytes(canonical: Uint8Array): Uint8Array {
  const domain = new TextEncoder().encode(AGENT_GRANT_SIGNING_DOMAIN);
  const signingInput = new Uint8Array(domain.length + canonical.length);
  signingInput.set(domain);
  signingInput.set(canonical, domain.length);
  return signingInput;
}

const canonicalBase64urlSchema = z.string().check(utf16Min(2)).check(utf16Max(174_763))
  .regex(/^[A-Za-z0-9_-]+$/, "must be unpadded base64url");

export const AgentGrantDeliverySchema = z.object({
  profile: z.literal(AGENT_GRANT_DELIVERY_PROFILE),
  grant_id: uuidSchema,
  grant_request_canonical_base64url: canonicalBase64urlSchema,
  grant_request_key_id: z.string().regex(/^[!-~]{1,128}$/),
  grant_request_signature: z.string().regex(/^[A-Za-z0-9_-]{86}$/),
}).strict();

function decodeCanonicalBase64url(value: string): Uint8Array {
  const padding = "=".repeat((4 - value.length % 4) % 4);
  const base64 = value.replace(/-/gu, "+").replace(/_/gu, "/") + padding;
  let binary: string;
  try { binary = atob(base64); }
  catch { throw new SyntaxError("invalid grant request base64url"); }
  const bytes = Uint8Array.from(binary, (character) => character.charCodeAt(0));
  let binaryRoundTrip = "";
  for (let offset = 0; offset < bytes.length; offset += 0x8000) {
    binaryRoundTrip += String.fromCharCode(...bytes.subarray(offset, offset + 0x8000));
  }
  const roundTrip = btoa(binaryRoundTrip)
    .replace(/\+/gu, "-").replace(/\//gu, "_").replace(/=+$/u, "");
  if (roundTrip !== value) throw new SyntaxError("noncanonical grant request base64url");
  if (bytes.length === 0 || bytes.length > 131_072) throw new RangeError("grant request canonical bytes out of bounds");
  return bytes;
}

export type ParsedAgentGrantDelivery = z.infer<typeof AgentGrantDeliverySchema> & {
  grant_request_canonical: string;
  grant_request: z.infer<typeof GrantRequestSchema>;
};

/** Verify the exact PostgreSQL-authored bytes before inspecting their JSON. */
export function parseAgentGrantDelivery(
  input: unknown,
  verify: (signingInput: Uint8Array, signature: string, keyId: string) => boolean,
): ParsedAgentGrantDelivery {
  const envelope = AgentGrantDeliverySchema.parse(input);
  const bytes = decodeCanonicalBase64url(envelope.grant_request_canonical_base64url);
  if (!verify(agentGrantSigningInputBytes(bytes), envelope.grant_request_signature, envelope.grant_request_key_id)) {
    throw new Error("agent grant signature verification failed");
  }
  const canonical = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  const grantRequest = GrantRequestSchema.parse(parsePreservedJsonFrame(bytes));
  if (grantRequest.grant_id !== envelope.grant_id) throw new Error("grant delivery id disagrees with signed bytes");
  return { ...envelope, grant_request_canonical: canonical, grant_request: grantRequest };
}

export function parseSignedAgentGrant(
  input: unknown,
  verify: (signingInput: Uint8Array, signature: string, keyId: string) => boolean,
): z.infer<typeof SignedAgentGrantSchema> {
  const envelope = SignedAgentGrantSchema.parse(input);
  if (!verify(agentGrantSigningInput(envelope.grant_request_canonical), envelope.grant_request_signature, envelope.grant_request_key_id)) {
    throw new Error("agent grant signature verification failed");
  }
  const parsed = GrantRequestSchema.parse(JSON.parse(envelope.grant_request_canonical));
  if (serializeAgentGrantRequest(parsed) !== envelope.grant_request_canonical) throw new Error("grant request canonical bytes disagree");
  if (serializeAgentGrantRequest(envelope.grant_request) !== envelope.grant_request_canonical) throw new Error("grant request payload disagrees with signed bytes");
  return envelope;
}

export type AgentSessionAuthority = z.infer<typeof AgentSessionAuthoritySchema>;
export type AgentGrantPropose = z.infer<typeof AgentGrantProposeSchema>;
export type AgentGrantProposeResponse = z.infer<typeof AgentGrantProposeResponseSchema>;
export type AgentReceipt = z.infer<typeof AgentReceiptSchema>;
export type AgentReceiptBatch = z.infer<typeof AgentReceiptBatchSchema>;
export type AgentSessionSettle = z.infer<typeof AgentSessionSettleSchema>;
export type GrantRequest = z.infer<typeof GrantRequestSchema>;
export type SignedAgentGrant = z.infer<typeof SignedAgentGrantSchema>;
export type AgentSessionAck = z.infer<typeof AgentSessionAckSchema>;
export type AgentSessionRefusal = z.infer<typeof AgentSessionRefusalSchema>;

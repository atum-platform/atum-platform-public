import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

import { HostPairingSnapshotSchema, canonicalJson, parseCanonicalFrame } from "./host-fs.js";

export const HOST_STATUS_PROFILE = "atum.host-status/1" as const;

/**
 * Host-status frames carry only fixed vocabulary, UUIDs, and one bounded opaque
 * revision token. 1 KiB leaves headroom over the largest valid canonical frame
 * while keeping this page-world control channel substantially tighter than the
 * content-bearing host-FS channel.
 */
export const HOST_STATUS_MAXIMUM_FRAME_BYTES = 1_024 as const;

const uuidSchema = z.string().regex(
  /^(?!00000000-0000-0000-0000-000000000000$)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u,
);
const opaqueTokenSchema = z.string().check(utf16Min(8)).check(utf16Max(256)).regex(/^[A-Za-z0-9_-]+$/u);

export const HostStatusSnapshotSchema = HostPairingSnapshotSchema.safeExtend({
  status_revision: opaqueTokenSchema,
}).strict();

const hostStatusBase = {
  profile: z.literal(HOST_STATUS_PROFILE),
  message_id: uuidSchema,
};

const hostStatusQueryMessageSchema = z.object({
  ...hostStatusBase,
  direction: z.literal("web_to_native"),
  type: z.literal("host.status.query"),
  payload: z.object({}).strict(),
}).strict();

const hostStatusMessageSchema = z.object({
  ...hostStatusBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.status"),
  payload: HostStatusSnapshotSchema.safeExtend({
    request_id: uuidSchema,
  }).strict(),
}).strict();

const hostStatusChangedMessageSchema = z.object({
  ...hostStatusBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.status.changed"),
  payload: HostStatusSnapshotSchema,
}).strict();

export const HostStatusMessageSchema = z.discriminatedUnion("type", [
  hostStatusQueryMessageSchema,
  hostStatusMessageSchema,
  hostStatusChangedMessageSchema,
]);

export type HostStatusSnapshot = z.infer<typeof HostStatusSnapshotSchema>;
export type HostStatusMessage = z.infer<typeof HostStatusMessageSchema>;

function assertBoundedFrame(bytes: string | Uint8Array): void {
  const byteLength = typeof bytes === "string"
    ? new TextEncoder().encode(bytes).byteLength
    : bytes.byteLength;
  if (byteLength > HOST_STATUS_MAXIMUM_FRAME_BYTES) {
    throw new RangeError(`host-status frame exceeds ${HOST_STATUS_MAXIMUM_FRAME_BYTES} bytes`);
  }
}

export function serializeHostStatusMessage(message: z.input<typeof HostStatusMessageSchema>): string {
  const bytes = canonicalJson(HostStatusMessageSchema.parse(message));
  assertBoundedFrame(bytes);
  return bytes;
}

export function parseHostStatusMessage(bytes: string | Uint8Array): HostStatusMessage {
  assertBoundedFrame(bytes);
  return HostStatusMessageSchema.parse(parseCanonicalFrame(bytes));
}

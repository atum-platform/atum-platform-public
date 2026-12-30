import { JsonFrameScanner, parsePreservedJsonFrame } from "@atum-platform/app-protocol";
import { canonicalJson } from "@atum-platform/specialist-protocol";
import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

export const HOST_FS_PROFILE = "atum.host-fs/1" as const;
export const APP_IFRAME_PROFILE = "atum.app-iframe/1" as const;

const uuidSchema = z.string().regex(/^(?!00000000-0000-0000-0000-000000000000$)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
const rfc3339Pattern = /^(\d{4})-(\d{2})-(\d{2})T([01]\d|2[0-3]):([0-5]\d):([0-5]\d)(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/;
const dateTimeSchema = z.string().regex(rfc3339Pattern).refine((value) => {
  const match = rfc3339Pattern.exec(value);
  if (!match) return false;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  return month >= 1 && month <= 12 && day >= 1
    && day <= new Date(Date.UTC(year, month, 0)).getUTCDate()
    && !Number.isNaN(Date.parse(value));
}, "timestamp must be a valid RFC 3339 calendar instant");
const opaqueTokenSchema = z.string().check(utf16Min(8)).check(utf16Max(256)).regex(/^[A-Za-z0-9_-]+$/);
const hostFsHandleSchema = z.string().check(utf16Min(10)).check(utf16Max(256)).regex(/^h_[A-Za-z0-9_-]{8,254}$/);
const safeIntegerSchema = z.number().int().safe();
const nonnegativeIntegerSchema = safeIntegerSchema.nonnegative();
const unicodeScalarLength = (value: string): number => [...value].length;
const scalarBoundedString = (minimum: number, maximum: number) => z.string()
  .refine((value) => unicodeScalarLength(value) >= minimum && unicodeScalarLength(value) <= maximum,
    `must contain ${minimum}..${maximum} Unicode scalar values`);
const entryNameSchema = scalarBoundedString(1, 255)
  .refine((value) => value !== "." && value !== "..", "entry names cannot be dot segments")
  .refine((value) => !/[\x00-\x1f\x7f/\\]/u.test(value), "entry names cannot contain separators or controls");

export const AppWorkspaceToolIdSchema = z.enum(["viewer", "files"]);
export const HostWorkspaceToolIdSchema = z.literal("local_files");
export const WorkspaceToolIdSchema = z.union([AppWorkspaceToolIdSchema, HostWorkspaceToolIdSchema]);

export const HostPairingSnapshotSchema = z.object({
  pairing: z.enum(["unpaired", "paired", "revoked"]),
  availability: z.enum(["online", "offline"]),
}).strict().superRefine((value, context) => {
  if (value.pairing !== "paired" && value.availability !== "offline") {
    context.addIssue({
      code: "custom",
      path: ["availability"],
      message: "only a paired device can be online",
    });
  }
});

export type AppWorkspaceToolId = z.infer<typeof AppWorkspaceToolIdSchema>;
export type HostWorkspaceToolId = z.infer<typeof HostWorkspaceToolIdSchema>;
export type WorkspaceToolId = z.infer<typeof WorkspaceToolIdSchema>;
export type HostPairingSnapshot = z.infer<typeof HostPairingSnapshotSchema>;

/**
 * The app and host inputs are intentionally separate trust domains. Unknown app
 * claims are discarded, and the app cannot add or remove `local_files`.
 */
export function workspaceToolsForContext(
  appToolClaims: readonly string[],
  hostSnapshotInput: HostPairingSnapshot,
): readonly WorkspaceToolId[] {
  const hostSnapshot = HostPairingSnapshotSchema.parse(hostSnapshotInput);
  const appTools = new Set<AppWorkspaceToolId>();
  for (const claim of appToolClaims) {
    const parsed = AppWorkspaceToolIdSchema.safeParse(claim);
    if (parsed.success) appTools.add(parsed.data);
  }
  const tools: WorkspaceToolId[] = [...appTools];
  if (hostSnapshot.pairing === "paired") tools.push("local_files");
  return tools;
}

export const HostFsEntrySchema = z.object({
  handle: hostFsHandleSchema,
  parent_handle: hostFsHandleSchema.nullable(),
  name: entryNameSchema,
  kind: z.enum(["directory", "file", "symlink"]),
  size_bytes: nonnegativeIntegerSchema.nullable(),
  modified_at: dateTimeSchema,
  readable: z.boolean(),
}).strict();

const hostFsBase = {
  profile: z.literal(HOST_FS_PROFILE),
  message_id: uuidSchema,
};

const enumerateMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("web_to_native"),
  type: z.literal("host.fs.enumerate"),
  payload: z.object({
    parent_handle: hostFsHandleSchema.nullable(),
    cursor: opaqueTokenSchema.nullable(),
  }).strict(),
}).strict();

const enumeratedMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.fs.enumerated"),
  payload: z.object({
    request_id: uuidSchema,
    parent_handle: hostFsHandleSchema.nullable(),
    revision: opaqueTokenSchema,
    entries: z.array(HostFsEntrySchema).max(1_000),
    next_cursor: opaqueTokenSchema.nullable(),
  }).strict(),
}).strict();

const readMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("web_to_native"),
  type: z.literal("host.fs.read"),
  payload: z.object({
    file_handle: hostFsHandleSchema,
    offset_bytes: nonnegativeIntegerSchema,
    length_bytes: safeIntegerSchema.positive().max(1_048_576),
  }).strict(),
}).strict();

const contentMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.fs.content"),
  payload: z.object({
    request_id: uuidSchema,
    file_handle: hostFsHandleSchema,
    offset_bytes: nonnegativeIntegerSchema,
    content_base64: z.string().check(utf16Max(1_398_104)).regex(/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/),
    eof: z.boolean(),
    revision: opaqueTokenSchema,
    mime_type: scalarBoundedString(1, 255),
  }).strict(),
}).strict();

const watchMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("web_to_native"),
  type: z.literal("host.fs.watch"),
  payload: z.object({
    root_handle: hostFsHandleSchema.nullable(),
    since_revision: opaqueTokenSchema.nullable(),
  }).strict(),
}).strict();

const watchingMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.fs.watching"),
  payload: z.object({
    request_id: uuidSchema,
    subscription_id: opaqueTokenSchema,
    revision: opaqueTokenSchema,
  }).strict(),
}).strict();

const changedMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.fs.changed"),
  payload: z.object({
    subscription_id: opaqueTokenSchema,
    revision: opaqueTokenSchema,
    change: z.enum(["created", "updated", "removed", "resync_required"]),
    entry: HostFsEntrySchema.nullable(),
    removed_handle: hostFsHandleSchema.nullable(),
  }).strict().superRefine((value, context) => {
    if (value.change === "removed" && value.removed_handle === null) {
      context.addIssue({ code: "custom", path: ["removed_handle"], message: "removed changes require a handle" });
    }
    if (value.change === "removed" && value.entry !== null) {
      context.addIssue({ code: "custom", path: ["entry"], message: "removed changes cannot carry an entry" });
    }
    if ((value.change === "created" || value.change === "updated") && value.entry === null) {
      context.addIssue({ code: "custom", path: ["entry"], message: `${value.change} changes require an entry` });
    }
    if ((value.change === "created" || value.change === "updated") && value.removed_handle !== null) {
      context.addIssue({ code: "custom", path: ["removed_handle"], message: `${value.change} changes cannot remove a handle` });
    }
    if (value.change === "resync_required" && (value.entry !== null || value.removed_handle !== null)) {
      context.addIssue({ code: "custom", message: "resync_required cannot carry entry authority" });
    }
  }),
}).strict();

const unwatchMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("web_to_native"),
  type: z.literal("host.fs.unwatch"),
  payload: z.object({ subscription_id: opaqueTokenSchema }).strict(),
}).strict();

const unwatchedMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.fs.unwatched"),
  payload: z.object({ request_id: uuidSchema, subscription_id: opaqueTokenSchema }).strict(),
}).strict();

const selectMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("web_to_native"),
  type: z.literal("host.fs.select"),
  payload: z.object({ handles: z.array(hostFsHandleSchema).max(256) }).strict()
    .superRefine((value, context) => {
      if (new Set(value.handles).size !== value.handles.length) {
        context.addIssue({ code: "custom", path: ["handles"], message: "selection handles must be unique" });
      }
    }),
}).strict();

const selectedMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.fs.selected"),
  payload: z.object({
    request_id: uuidSchema,
    selection_ref: opaqueTokenSchema,
    entries: z.array(HostFsEntrySchema).max(256),
  }).strict(),
}).strict();

const errorMessageSchema = z.object({
  ...hostFsBase,
  direction: z.literal("native_to_web"),
  type: z.literal("host.fs.error"),
  payload: z.object({
    request_id: uuidSchema,
    code: z.enum([
      "invalid_handle",
      "not_found",
      "not_readable",
      "not_directory",
      "not_file",
      "tcc_denied",
      "device_offline",
      "stale_revision",
      "payload_too_large",
      "internal_error",
    ]),
    retryable: z.boolean(),
  }).strict(),
}).strict();

export const HostFsMessageSchema = z.discriminatedUnion("type", [
  enumerateMessageSchema,
  enumeratedMessageSchema,
  readMessageSchema,
  contentMessageSchema,
  watchMessageSchema,
  watchingMessageSchema,
  changedMessageSchema,
  unwatchMessageSchema,
  unwatchedMessageSchema,
  selectMessageSchema,
  selectedMessageSchema,
  errorMessageSchema,
]);

export type HostFsEntry = z.infer<typeof HostFsEntrySchema>;
export type HostFsMessage = z.infer<typeof HostFsMessageSchema>;

export { canonicalJson, JsonFrameScanner, parsePreservedJsonFrame };

/** Strictly parse the canonical JSON frame shared by every cross-language protocol pack. */
export function parseCanonicalFrame(bytes: string | Uint8Array): unknown {
  const text = typeof bytes === "string" ? bytes : new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  const parsed = parsePreservedJsonFrame(bytes);
  if (canonicalJson(parsed) !== text) throw new SyntaxError("frame is not canonical JSON");
  return parsed;
}

export function serializeHostFsMessage(message: z.input<typeof HostFsMessageSchema>): string {
  return canonicalJson(HostFsMessageSchema.parse(message));
}

export function parseHostFsMessage(bytes: string | Uint8Array): HostFsMessage {
  return HostFsMessageSchema.parse(parseCanonicalFrame(bytes));
}

const appIframeBase = { profile: z.literal(APP_IFRAME_PROFILE), message_id: uuidSchema };
const appReadyMessageSchema = z.object({
  ...appIframeBase,
  direction: z.literal("app_to_host"),
  type: z.literal("app.ready"),
  payload: z.object({ height: nonnegativeIntegerSchema.max(10_000) }).strict(),
}).strict();
const hostAppearanceMessageSchema = z.object({
  ...appIframeBase,
  direction: z.literal("host_to_app"),
  type: z.literal("host.appearance"),
  payload: z.object({ theme: z.enum(["light", "dark"]), locale: z.enum(["vi", "en"]) }).strict(),
}).strict();

export const AppIframeBridgeMessageSchema = z.discriminatedUnion("type", [
  appReadyMessageSchema,
  hostAppearanceMessageSchema,
]);

export type AppIframeBridgeMessage = z.infer<typeof AppIframeBridgeMessageSchema>;

export function serializeAppIframeBridgeMessage(message: z.input<typeof AppIframeBridgeMessageSchema>): string {
  return canonicalJson(AppIframeBridgeMessageSchema.parse(message));
}

export function parseAppIframeBridgeMessage(bytes: string | Uint8Array): AppIframeBridgeMessage {
  return AppIframeBridgeMessageSchema.parse(parseCanonicalFrame(bytes));
}

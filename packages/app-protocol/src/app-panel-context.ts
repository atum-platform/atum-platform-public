import { z } from "zod";

/**
 * `atum.panel-context/1` (spec/bot-api/v1.7): which panel page a person had
 * open when they sent a message to an app's bot. It is a hint supplied by the
 * person's device. It proves nothing about identity, ownership or permission,
 * and `entity` is the app's own page speaking through that device.
 */
export const ATUM_PANEL_CONTEXT_MAX_BYTES = 512;
export const ATUM_PANEL_CONTEXT_PATH_MAX_BYTES = 160;
export const ATUM_PANEL_CONTEXT_LABEL_MAX_SCALARS = 48;

const encoder = new TextEncoder();
const fits = (value: unknown): boolean =>
  encoder.encode(JSON.stringify(value)).length <= ATUM_PANEL_CONTEXT_MAX_BYTES;
const loneSurrogate = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/;

const routeId = z.string().regex(/^[a-z][a-z0-9_-]{0,63}$/);
/** Pathname only: no query, fragment, percent-encoding or dot segment. */
const path = z.string()
  .regex(/^\/(?:[A-Za-z0-9._~-]{1,64}(?:\/[A-Za-z0-9._~-]{1,64}){0,7})?$/)
  .refine(value => value.length <= ATUM_PANEL_CONTEXT_PATH_MAX_BYTES, { message: "path is too long" })
  .refine(value => !value.split("/").some(segment => segment === "." || segment === ".."), { message: "dot segment" });
const label = z.string().refine(value => {
  const scalars = [...value].length;
  return scalars >= 1 && scalars <= ATUM_PANEL_CONTEXT_LABEL_MAX_SCALARS
    && !loneSurrogate.test(value)
    && value.normalize("NFC") === value
    && !/[\p{Cc}\p{Cf}\u2028\u2029<>]/u.test(value)
    && !value.includes("://")
    // An unbroken run this long is token-shaped, never a title.
    && !/[A-Za-z0-9_-]{32,}/.test(value);
}, { message: "invalid label" });

export const AtumPanelContextEntitySchema = z.strictObject({
  kind: z.string().regex(/^[a-z][a-z0-9_]{0,31}$/),
  id: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$/),
  label: z.exactOptional(label),
});

/** The public `message.atum_panel_context` value. */
export const AtumPanelContextSchema = z.strictObject({
  surface: z.literal("panel"),
  route_id: routeId,
  path: z.exactOptional(path),
  entity: z.exactOptional(AtumPanelContextEntitySchema),
})
  .refine(value => value.entity === undefined || value.path !== undefined, { message: "entity requires a path" })
  .refine(fits, { message: "panel context is too large" });

/**
 * `atum.panel/1` guest message of type `context`, posted by a panel page to its
 * own top window. Omitting `entity` clears the focus. The nonce names one
 * document generation; it authenticates nobody.
 */
export const AppPanelGuestContextMessageSchema = z.strictObject({
  profile: z.literal("atum.panel/1"),
  type: z.literal("context"),
  nonce: z.string().regex(/^[A-Za-z0-9_-]{16,128}$/),
  context: z.strictObject({ path, entity: z.exactOptional(AtumPanelContextEntitySchema) }),
}).refine(fits, { message: "panel context message is too large" });

/**
 * Pure reader. Returns a rebuilt value, or null for anything invalid: a context
 * that breaks one rule is dropped whole, never repaired. The message carrying
 * it stays valid.
 */
export function parseAtumPanelContext(value: unknown): AtumPanelContext | null {
  const parsed = AtumPanelContextSchema.safeParse(value);
  return parsed.success ? parsed.data : null;
}

export type AtumPanelContextEntity = z.infer<typeof AtumPanelContextEntitySchema>;
export type AtumPanelContext = z.infer<typeof AtumPanelContextSchema>;
export type AppPanelGuestContextMessage = z.infer<typeof AppPanelGuestContextMessageSchema>;

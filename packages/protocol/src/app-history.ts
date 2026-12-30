import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

import { AppLocalizedCopySchema } from "./app-catalog.js";

export const APP_HISTORY_PROFILE = "atum.app-history/1" as const;
export const APP_HISTORY_PROVIDER_PROFILE = "atum.app-history-provider/1" as const;
export const APP_HISTORY_REQUEST_PROFILE = "atum.app-history-request/1" as const;

const opaque = z.string().trim().min(1).check(utf16Max(2_048));
const sourceId = z.string().regex(/^[a-z][a-z0-9_-]{0,63}$/u);
const occurredAt = z.string().regex(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z$/u)
  .refine((value) => Number.isFinite(Date.parse(value)), "invalid UTC timestamp");

export const MatrixAppHistoryReadRequestSchema = z.object({
  app_version_id: z.string().uuid(),
  cursor: opaque.nullable().default(null),
  limit: z.number().int().min(1).max(20).default(20),
}).strict();

export const AppHistoryProviderRequestSchema = z.object({
  profile: z.literal(APP_HISTORY_REQUEST_PROFILE),
  subject_id: z.string().regex(/^ps_[A-Za-z0-9_-]{43}$/u),
  app_version_id: z.string().uuid(),
  link_epoch: z.number().int().positive().max(2_147_483_647),
  cursor: opaque.nullable(),
  limit: z.number().int().min(1).max(20),
}).strict();

export const AppHistoryProviderEntrySchema = z.object({
  id: opaque,
  revision: z.number().int().positive().max(2_147_483_647),
  occurred_at: occurredAt,
  role: z.enum(["owner", "app"]),
  source_id: sourceId,
  text: z.string().min(1).check(utf16Max(12_000)),
}).strict();

export const AppHistoryProviderResponseSchema = z.object({
  profile: z.literal(APP_HISTORY_PROVIDER_PROFILE),
  app_version_id: z.string().uuid(),
  entries: z.array(AppHistoryProviderEntrySchema).max(20),
  next_cursor: opaque.nullable(),
  has_more: z.boolean(),
}).strict().superRefine((page, context) => {
  if (new Set(page.entries.map((entry) => entry.id)).size !== page.entries.length)
    context.addIssue({ code: "custom", path: ["entries"], message: "history ids must be unique" });
  if (page.has_more !== (page.next_cursor !== null))
    context.addIssue({ code: "custom", path: ["next_cursor"], message: "cursor and has_more must agree" });
});

export const AppHistoryEntrySchema = AppHistoryProviderEntrySchema.omit({ source_id: true }).extend({
  source: z.object({ id: sourceId, label: AppLocalizedCopySchema }).strict(),
}).strict();

export const AppHistoryResponseSchema = z.object({
  profile: z.literal(APP_HISTORY_PROFILE),
  app: z.object({ id: z.string().uuid(), app_version_id: z.string().uuid() }).strict(),
  entries: z.array(AppHistoryEntrySchema).max(20),
  next_cursor: opaque.nullable(),
  has_more: z.boolean(),
  freshness_ms: z.number().int().nonnegative().max(86_400_000),
}).strict().superRefine((page, context) => {
  if (new Set(page.entries.map((entry) => entry.id)).size !== page.entries.length)
    context.addIssue({ code: "custom", path: ["entries"], message: "history ids must be unique" });
  if (page.has_more !== (page.next_cursor !== null))
    context.addIssue({ code: "custom", path: ["next_cursor"], message: "cursor and has_more must agree" });
});

export type AppHistoryResponse = z.infer<typeof AppHistoryResponseSchema>;

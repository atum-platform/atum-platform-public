import { z } from "zod";
import { utf16Max } from "../utf16-string-bounds.ts";

export const ACCOUNT_CONNECTIONS_PROFILE = "atum.account-connections/1" as const;
export const ACCOUNT_PLAN_PROVIDERS = ["codex", "claude", "antigravity"] as const;
export const ACCOUNT_PLAN_MODELS_MAX = 16;

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const observedAt = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const status = z.enum(["connected", "needs_attention", "not_connected"]);
const plan = z.enum(ACCOUNT_PLAN_PROVIDERS);
const label = (max: number) => z.string().min(1).check(utf16Max(max)).regex(/^[^@\p{Cc}]+$/u);

const model = z.object({ id: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/u), displayName: label(200) }).strict();
const reportedModel = model.extend({
  displayName: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9 ._()\/+:-]{0,119}$/u),
}).strict();

export const AccountPlanModelsSchema = z.array(reportedModel).max(ACCOUNT_PLAN_MODELS_MAX)
  .refine(models => new Set(models.map(entry => entry.id)).size === models.length, "unique model IDs");

const device = z.object({
  deviceServiceId: uuid, displayName: label(128),
  status: z.enum(["connected", "stale"]), observedAt,
}).strict();
const reach = z.object({
  chat: z.enum(["direct", "relay", "none"]), work: z.enum(["native", "none"]), agents: z.literal("all"),
}).strict();

const cloudId = z.union([
  z.enum(["opencode_go", "google", "owner_chats", "drive"]),
  z.string().regex(/^home_hub:[a-z0-9][a-z0-9-]{0,62}$/u),
  z.string().regex(/^app:[a-z0-9][a-z0-9-]{1,62}$/u),
]);

export const AccountConnectionSchema = z.union([
  z.object({
    id: plan, kind: z.literal("plan"), provider: plan, custody: z.literal("device"),
    status, devices: z.array(device), models: z.array(model), reach,
  }).strict(),
  z.object({
    id: cloudId, kind: z.enum(["apiKey", "integration", "tools", "app"]),
    provider: cloudId, custody: z.literal("cloud"), status, models: z.array(model).optional(), reach,
  }).strict(),
]).refine(connection => connection.id === connection.provider, "stable connection ID");

export const AccountConnectionsSchema = z.object({
  profile: z.literal(ACCOUNT_CONNECTIONS_PROFILE),
  connections: z.array(AccountConnectionSchema),
}).strict();
export type AccountConnections = z.infer<typeof AccountConnectionsSchema>;

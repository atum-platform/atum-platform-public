import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";
import { RosterStateSchema, type AppDescriptor } from "@atum/protocol";
import { z } from "zod";

/**
 * The platform's effective roster presentation for one authenticated owner.
 *
 * The audience is derived from server facts only (an explicit operator
 * assignment, else `public`); no request field selects it. The relation stores
 * presentation, never a launch, bot, consent, link or provider grant. A row is
 * always explicit: a new app or the public audience is never auto-enabled.
 */
export const RosterAudienceSchema = z.enum(["internal", "public"]);
export const RosterPolicyEntrySchema = z.object({
  entry_kind: z.enum(["app", "official_account"]),
  entry_id: z.string().min(1).max(64),
  roster_default: z.boolean(),
  roster_order: z.number().int().nonnegative().max(2147483647),
  roster_state: RosterStateSchema,
}).strict();
export const RosterPolicyEffectiveSchema = z.object({
  audience: RosterAudienceSchema,
  entries: z.array(RosterPolicyEntrySchema).max(200),
}).strict().superRefine((answer, context) => {
  const keys = new Set(answer.entries.map(entry => `${entry.entry_kind}:${entry.entry_id}`));
  if (keys.size !== answer.entries.length)
    context.addIssue({ code: "custom", message: "a roster policy entry is listed once" });
});

export type RosterAudience = z.infer<typeof RosterAudienceSchema>;
export type RosterPolicyEntry = z.infer<typeof RosterPolicyEntrySchema>;
export type RosterPolicy = {
  audience: RosterAudience;
  entries: ReadonlyMap<string, RosterPolicyEntry>;
};
export type RosterPolicyRead = { status: "ready"; policy: RosterPolicy } | { status: "unavailable" };

export const rosterPolicyKey = (entryKind: RosterPolicyEntry["entry_kind"], entryId: string) =>
  `${entryKind}:${entryId}`;

/**
 * One owner-bound read for a catalog or official-account answer. Anything but
 * the exact answer is unavailable (never treated as "no policy"), so a caller
 * fails closed rather than serving an unintended default.
 */
export async function readRosterPolicy(service: SupabaseClient, principal: string): Promise<RosterPolicyRead> {
  let value: unknown;
  try {
    const { data, error } = await service.schema("atum").rpc("roster_policy_effective", { p_owner: principal });
    if (error) return { status: "unavailable" };
    value = data;
  } catch {
    return { status: "unavailable" };
  }
  const parsed = RosterPolicyEffectiveSchema.safeParse(value);
  if (!parsed.success) {
    // Never log the answer: it names internal operator assignments.
    console.error("[apps] roster_policy_unavailable");
    return { status: "unavailable" };
  }
  return {
    status: "ready",
    policy: {
      audience: parsed.data.audience,
      entries: new Map(parsed.data.entries.map(entry => [rosterPolicyKey(entry.entry_kind, entry.entry_id), entry])),
    },
  };
}

export function rosterPolicyEntry(policy: RosterPolicy | undefined, entryKind: RosterPolicyEntry["entry_kind"], entryId: string) {
  return policy?.entries.get(rosterPolicyKey(entryKind, entryId));
}

/**
 * Overlay the effective presentation on an already-authorized descriptor.
 * Identity, verification, availability, link, bot and collaboration fields are
 * untouched: policy can move a default/order/state, never a permission.
 */
export function applyAppRosterPolicy(descriptor: AppDescriptor, policy: RosterPolicy | undefined): AppDescriptor {
  const entry = rosterPolicyEntry(policy, "app", descriptor.app_id);
  if (!entry) return descriptor;
  return {
    ...descriptor,
    roster_default: entry.roster_default,
    roster_order: entry.roster_order,
    roster_state: entry.roster_state,
  };
}

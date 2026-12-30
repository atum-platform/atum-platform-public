import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";
import { RosterStateSchema } from "./roster-state.js";

/**
 * Which accounts Atum vouches for, and which one is the Founder
 * (`spec/official-accounts/v1/README.md`). Served by
 * `GET /api/matrix/v1/official-accounts`; written only by an operator (migration 0187).
 *
 * A desktop draws the verification mark for an account only when this answer lists it,
 * never from a display name, handle, room name or avatar, and creates the Founder chat only
 * for the founder named here.
 */
export const OFFICIAL_ACCOUNTS_PROFILE = "atum.official-accounts/1" as const;
/** At most this many accounts in one answer. */
export const OFFICIAL_ACCOUNTS_MAX = 64;

/**
 * `official`: an account or app Atum runs (the filled mark). `verified`: one Atum has
 * verified but does not run (the hollow mark). Anything unverified is not listed and has
 * no mark. Apps carry the same tiers in their catalog descriptor (`verification`).
 */
export const VerificationTierSchema = z.enum(["official", "verified"]);
/** The one role with a product behaviour: the Founder chat on every account. */
export const OfficialAccountRoleSchema = z.literal("founder");
/** A public handle, in the alias directory's grammar (0154). */
export const OfficialAccountHandleSchema = z.string().regex(/^[a-z][a-z0-9_]{2,31}$/u);
/** A person's Matrix user ID as MAS holds it and 0177 records it. */
export const OfficialAccountUserIdSchema = z.string().check(utf16Max(1024))
  .regex(/^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u);

export const OfficialAccountSchema = z.object({
  user_id: OfficialAccountUserIdSchema,
  tier: VerificationTierSchema,
  role: OfficialAccountRoleSchema.nullable(),
  handle: OfficialAccountHandleSchema.nullable(),
  /**
   * Optional, additive presentation for a roster-bearing row (today the Founder).
   * Identity, tier, role and handle remain this answer's only trust authority;
   * these fields grant no chat, room, consent or launch operation. An older
   * producer omits them and an older parser strips them.
   */
  roster_default: z.boolean().optional(),
  roster_order: z.number().int().nonnegative().max(2147483647).optional(),
  roster_state: RosterStateSchema.optional(),
});

export const OfficialAccountsFounderSchema = z.object({
  user_id: OfficialAccountUserIdSchema,
});

/**
 * Recognized-profile decoding strips unknown optional fields at every level (a later
 * revision adds `founder.updates_room_id`). Known fields are exact: an unknown tier or role,
 * a repeated account or an inconsistent founder is refused, which a consumer treats like
 * any unavailable read (no marks, no Founder chat creation), never as an empty list.
 */
export const OfficialAccountsSchema = z.object({
  profile: z.literal(OFFICIAL_ACCOUNTS_PROFILE),
  founder: OfficialAccountsFounderSchema.nullable(),
  accounts: z.array(OfficialAccountSchema).max(OFFICIAL_ACCOUNTS_MAX),
}).superRefine((answer, context) => {
  if (new Set(answer.accounts.map(account => account.user_id)).size !== answer.accounts.length)
    context.addIssue({ code: "custom", message: "an account is listed once" });
  const founders = answer.accounts.filter(account => account.role === "founder");
  const consistent = answer.founder === null
    ? founders.length === 0
    : founders.length === 1 && founders[0]!.user_id === answer.founder.user_id && founders[0]!.tier === "official";
  if (!consistent)
    context.addIssue({ code: "custom", message: "the founder is exactly the one official account with the founder role" });
});

export type VerificationTier = z.infer<typeof VerificationTierSchema>;
export type OfficialAccount = z.infer<typeof OfficialAccountSchema>;
export type OfficialAccounts = z.infer<typeof OfficialAccountsSchema>;

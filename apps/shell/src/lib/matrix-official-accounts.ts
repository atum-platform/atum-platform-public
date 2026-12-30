import { OFFICIAL_ACCOUNTS_PROFILE, OfficialAccountsSchema, type OfficialAccounts } from "@atum/protocol";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";

/**
 * `GET /api/matrix/v1/official-accounts` (spec/official-accounts/v1): which accounts Atum
 * vouches for, and which one is the Founder. matrixDomainHandler owns authentication (the MAS
 * native domain token; a cookie, `x-atum-principal` or `Origin` is refused first) and the
 * request's shape (GET, no query, no body). This module owns the gate, the one owner-bound
 * read (0187's `official_accounts`, 120 an hour per owner, PT429 answered as 429 with
 * Retry-After) and the answer's validation: anything but the contract is unavailable (503),
 * never a partial list, so a desktop never mistakes a failure for "no official accounts".
 */
export type MatrixOfficialAccountsResource = "official-accounts";
export type MatrixOfficialAccounts = (owner: DomainIdentity) => Promise<OfficialAccounts>;

const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);
/**
 * Optional fields a later revision of the contract documents (spec/official-accounts/v1,
 * "Next revision"). Consumer rule 2 says ignore them, so SQL may ship one before the shell
 * knows it: accepted here and stripped from this profile's answer, never a 503. Any other
 * extra field is drift (a principal, an email) and stays unavailable.
 */
const DOCUMENTED_OPTIONAL = {
  answer: [] as readonly string[],
  founder: ["updates_room_id"] as readonly string[],
  // Roster presentation is additive on a person row (today the Founder). It is
  // never identity/trust authority and the Founder wrapper keeps only user_id.
  account: ["roster_default", "roster_order", "roster_state"] as readonly string[],
};
/** Every known field present, and nothing else but the documented optional ones. */
const knownKeys = (value: Record<string, unknown>, known: readonly string[], optional: readonly string[]) =>
  known.every(key => Object.hasOwn(value, key)) && Object.keys(value).every(key => known.includes(key) || optional.includes(key));

/** SQL's answer, `{founder, accounts}` with exactly the known fields (plus documented optional
 * ones, stripped), as the versioned wire answer. */
export function officialAccountsAnswer(value: unknown): OfficialAccounts {
  if (!object(value) || !knownKeys(value, ["founder", "accounts"], DOCUMENTED_OPTIONAL.answer) || !Array.isArray(value.accounts)
    || !(value.founder === null || (object(value.founder) && knownKeys(value.founder, ["user_id"], DOCUMENTED_OPTIONAL.founder)))
    || !value.accounts.every(account => object(account)
      && knownKeys(account, ["user_id", "tier", "role", "handle"], DOCUMENTED_OPTIONAL.account)))
    throw new MatrixAuthorityError(503);
  const parsed = OfficialAccountsSchema.safeParse({ profile: OFFICIAL_ACCOUNTS_PROFILE, founder: value.founder, accounts: value.accounts });
  if (!parsed.success) throw new MatrixAuthorityError(503);
  return parsed.data;
}

export function matrixOfficialAccounts(rpc: Rpc, enabled: () => boolean): MatrixOfficialAccounts {
  return async (owner) => {
    if (!enabled()) throw new MatrixAuthorityError(503);
    let value: unknown;
    try { value = await rpc("official_accounts", { p_owner: owner.principal }); }
    catch (error) {
      if (error instanceof MatrixAuthorityError) throw error;
      throw new MatrixAuthorityError(503);
    }
    return officialAccountsAnswer(value);
  };
}

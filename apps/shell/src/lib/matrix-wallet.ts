import { isLedgerWalletBalances, publicWalletBalances, walletLiveBalanceRequested, walletTotalsRequested } from "./wallet-projection.ts";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";

/**
 * The new app's Protons on the ledger (public launch G2-01·CM; migration 0151).
 *
 * GET /api/matrix/v1/wallet          what the person can spend, their allowance, checkout
 * GET /api/matrix/v1/wallet/history  their activity, newest first, one row per event
 *
 * The Matrix domain composition (DA's matrix-authority.ts and matrix-domain-server.ts)
 * authenticates the MAS token and resolves the principal before it calls this module, so
 * the principal is never the client's to name: a request that tries to name anything but
 * a page is refused. Amounts are integer micro-Protons (spec/proton-ledger/v1 "Units").
 * A failed or malformed read is an error, never a zero balance.
 */
export type MatrixWalletResource = "wallet" | "wallet-history";
export type MatrixWallet = (owner: DomainIdentity, resource: MatrixWalletResource, query: URLSearchParams, headers?: Headers) => Promise<unknown>;

export interface MatrixWalletView {
  unit: "micro_proton";
  balances: ReturnType<typeof publicWalletBalances>;
  /**
   * What the wallet is worth once managed inference already spent is billed:
   * `max(0, balances.available - unbilledMicroProtons)`. Present only for the
   * `X-Atum-Wallet-Projection: 1.4` opt-in, and null while the database has not
   * applied 0522. Every other field is unaffected.
   */
  spendableMicroProtons?: number | null;
  /** Managed inference spent since the last settlement, in micro-Protons. */
  unbilledMicroProtons?: number | null;
  allowance: { kind: "founding" | "standard"; state: "granted" | "deferred"; amount: number; grantedAt: string | null } | null;
  checkoutOpen: boolean;
}
export interface MatrixWalletEntry {
  id: string;
  at: string;
  kind: "usage" | "purchase" | "topup" | "grant" | "sale" | "reversal" | "agent_hire" | "agent_hire_renewal" | "company_transfer";
  status: "pending" | "charged" | "released" | "completed";
  amount: number;
  reference: string | null;
  closedAt: string | null;
}
export interface MatrixWalletHistory { entries: MatrixWalletEntry[]; next: string | null }

export const WALLET_PAGE_DEFAULT = 50;
export const WALLET_PAGE_MAX = 100;

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
// PostgreSQL's JSON rendering of timestamptz, kept as text so a cursor loses no microsecond.
const TIMESTAMP = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}(?::\d{2})?)$/;
const KINDS = new Set(["usage", "purchase", "topup", "grant", "sale", "reversal", "agent_hire", "agent_hire_renewal", "company_transfer"]);
const STATUSES = new Set(["pending", "charged", "released", "completed"]);

const object = (v: unknown): v is Record<string, unknown> => v !== null && typeof v === "object" && !Array.isArray(v);
const integer = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v);
const count = (v: unknown): v is number => integer(v) && v >= 0;
const timestamp = (v: unknown): v is string => typeof v === "string" && TIMESTAMP.test(v);
function bad(): never { throw new MatrixAuthorityError(503); }

export function walletView(value: unknown, totals = false, live = false): MatrixWalletView {
  if (!object(value) || value.unit !== "micro_proton" || !isLedgerWalletBalances(value.balances) || typeof value.checkout_open !== "boolean") bad();
  const v = value as Record<string, any>;
  const { available } = value.balances;
  // 0522's live balance, only for a client that asked for it: managed spend since
  // the last settlement, and what is left afterwards. Both arrive together, the
  // remainder must be exactly the wallet less the burn, and null (0522 not applied)
  // keeps the client on the ledger wallet instead of guessing.
  let liveProjection: Pick<MatrixWalletView, "spendableMicroProtons" | "unbilledMicroProtons"> = {};
  if (live) {
    const unbilled = v.unbilled_micro_protons ?? null;
    const spendable = v.spendable_micro_protons ?? null;
    if ((unbilled === null) !== (spendable === null)) bad();
    if (unbilled !== null && (!count(unbilled) || !count(spendable) || spendable !== Math.max(0, available - unbilled))) bad();
    liveProjection = { spendableMicroProtons: spendable as number | null, unbilledMicroProtons: unbilled as number | null };
  }
  let allowance: MatrixWalletView["allowance"] = null;
  if (v.allowance !== null) {
    const a = v.allowance;
    if (!object(a) || !["founding", "standard"].includes(a.kind as string) || !["granted", "deferred"].includes(a.state as string)
      || !count(a.amount) || a.amount === 0 || (a.state === "granted" ? !timestamp(a.granted_at) : a.granted_at !== null)) bad();
    allowance = { kind: a.kind as "founding" | "standard", state: a.state as "granted" | "deferred", amount: a.amount as number,
      grantedAt: (a.granted_at as string | null) ?? null };
  }
  return { unit: "micro_proton", balances: publicWalletBalances(value.balances, totals),
    ...liveProjection, allowance, checkoutOpen: v.checkout_open };
}

function walletEntry(value: unknown): MatrixWalletEntry {
  if (!object(value) || typeof value.id !== "string" || !UUID.test(value.id) || !timestamp(value.at)
    || !KINDS.has(value.kind as string) || !STATUSES.has(value.status as string) || !integer(value.amount)
    || !(value.reference === null || (typeof value.reference === "string" && value.reference.length <= 200))
    || !(value.closed_at === null || timestamp(value.closed_at))) bad();
  const v = value as Record<string, any>;
  // Never forward provider digests on usage. Preserve established references such as company IDs.
  const reference = v.kind === "usage" ? null : v.reference;
  return { id: v.id, at: v.at, kind: v.kind, status: v.status, amount: v.amount, reference, closedAt: v.closed_at };
}

/** An opaque page cursor: the last row's time and id, exactly as the database gave them. */
export function walletCursor(entry: Pick<MatrixWalletEntry, "at" | "id">): string {
  return Buffer.from(JSON.stringify([entry.at, entry.id]), "utf8").toString("base64url");
}
function readCursor(value: string): { at: string; id: string } {
  if (value.length < 1 || value.length > 256 || !/^[A-Za-z0-9_-]+$/.test(value)) throw new MatrixAuthorityError(400);
  let parsed: unknown;
  try { parsed = JSON.parse(Buffer.from(value, "base64url").toString("utf8")); }
  catch { throw new MatrixAuthorityError(400); }
  if (!Array.isArray(parsed) || parsed.length !== 2 || !timestamp(parsed[0]) || typeof parsed[1] !== "string"
    || !UUID.test(parsed[1])) throw new MatrixAuthorityError(400);
  return { at: parsed[0], id: parsed[1] };
}

// Only `limit` and `before` are a client's to choose, each at most once. Anything else,
// a principal or an account above all, is refused rather than ignored.
function historyQuery(query: URLSearchParams): { limit: number; before: { at: string; id: string } | null } {
  const keys = [...query.keys()];
  if (keys.some(key => key !== "limit" && key !== "before") || new Set(keys).size !== keys.length)
    throw new MatrixAuthorityError(400);
  const rawLimit = query.get("limit");
  const limit = rawLimit === null ? WALLET_PAGE_DEFAULT : /^[1-9][0-9]{0,2}$/.test(rawLimit) ? Number(rawLimit) : 0;
  if (limit < 1 || limit > WALLET_PAGE_MAX) throw new MatrixAuthorityError(400);
  const rawBefore = query.get("before");
  return { limit, before: rawBefore === null ? null : readCursor(rawBefore) };
}

export function matrixWallet(rpc: Rpc): MatrixWallet {
  const call = async (name: string, args: Record<string, unknown>) => {
    try { return await rpc(name, args); }
    catch (error) {
      if (error instanceof MatrixAuthorityError) throw error;
      throw new MatrixAuthorityError(503);
    }
  };
  return async (owner, resource, query, headers) => {
    if (resource === "wallet") {
      if ([...query.keys()].length > 0) throw new MatrixAuthorityError(400);
      return walletView(await call("matrix_wallet", { p_owner: owner.principal }),
        walletTotalsRequested(headers), walletLiveBalanceRequested(headers));
    }
    if (resource !== "wallet-history") throw new MatrixAuthorityError(400);
    const { limit, before } = historyQuery(query);
    // One row more than the page says whether another page follows.
    const rows = await call("matrix_wallet_history", { p_owner: owner.principal, p_limit: limit + 1,
      p_before_at: before?.at ?? null, p_before_id: before?.id ?? null });
    if (!Array.isArray(rows) || rows.length > limit + 1) bad();
    const entries = (rows as unknown[]).map(walletEntry);
    const page = entries.slice(0, limit);
    return { entries: page, next: entries.length > limit ? walletCursor(page[page.length - 1]!) : null } satisfies MatrixWalletHistory;
  };
}

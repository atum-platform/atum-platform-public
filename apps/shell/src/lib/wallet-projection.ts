/** Opt in explicitly: shipped native decoders reject unknown/missing keys. */
export const walletProjection = (headers?: Headers): string =>
  headers?.get("X-Atum-Wallet-Projection") ?? "";

export const walletTotalsRequested = (headers?: Headers): boolean =>
  walletProjection(headers) === "1.3";

/**
 * 1.4 is this pack's live balance (0522): the ordinary wallet projection plus the
 * managed spend since the last settlement and what is left after it. It keeps the
 * five-key `balances` legacy readers require, so it is not a v1.3 totals opt-in.
 */
export const walletLiveBalanceRequested = (headers?: Headers): boolean =>
  walletProjection(headers) === "1.4";

export type LedgerWalletBalances = { available: number; paid: number; earned: number; promo: number; held: number };

/** A signed refund bucket can bring a large intermediate sum back into the safe range. */
export function isLedgerWalletBalances(value: unknown): value is LedgerWalletBalances {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const { available, paid, earned, promo, held } = value as LedgerWalletBalances;
  return [available, paid, earned, promo, held].every(Number.isSafeInteger) && held >= 0
    && BigInt(available) === BigInt(paid) + BigInt(earned) + BigInt(promo);
}

/** Call only after validating signed safe integers and the ledger sum. */
export function publicWalletBalances(b: LedgerWalletBalances, totals: boolean) {
  if (totals) return { available: b.available, held: b.held };
  // Legacy readers require every field >= 0 and available = paid + earned + promo.
  // Preserve ordinary bytes. Offset negative buckets against positive ones in
  // spend order, bounded by net availability; debt must never look spendable.
  const available = Math.max(0, b.available);
  const promo = Math.min(Math.max(0, b.promo), available);
  const earned = Math.min(Math.max(0, b.earned), available - promo);
  const paid = available - promo - earned;
  return { available, paid, earned, promo, held: b.held };
}

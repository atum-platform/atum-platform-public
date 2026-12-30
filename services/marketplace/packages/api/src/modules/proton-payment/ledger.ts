import { Pool } from "pg";

/** Thin client for the Proton ledger (spec/proton-ledger/v1), as ledger_service. */
export type LedgerResult = Record<string, any>;

const CODES = new Set([
  "ledger_invalid_argument",
  "ledger_unknown_principal",
  "ledger_insufficient_protons",
  "ledger_idempotency_conflict",
  "ledger_hold_not_found",
  "ledger_hold_not_open",
  "ledger_self_purchase",
  "ledger_not_reversible",
  "ledger_duplicate_reference",
]);

export class LedgerError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

export interface ProtonLedger {
  close?(): Promise<void>;
  companyHireReleased?(company: string, agent: string, purchase: string): Promise<void>;
  companyHireEnabled?(company: string, agent: string): Promise<boolean | null>;
  companyHireReady?(company: string, agent: string): Promise<boolean | null>;
  companyHireSync?(company: string, agent: string, purchase: string, entitlement: string, paidThrough: string, ended: boolean): Promise<void>;
  hold(principal: string, amount: bigint, key: string): Promise<LedgerResult>;
  settlePurchase(
    hold: string,
    seller: string,
    order: string,
    key: string,
  ): Promise<LedgerResult>;
  reverse?(
    operation: string,
    reason: string,
    actor: string,
    key: string,
  ): Promise<LedgerResult>;
  release(hold: string, key: string): Promise<LedgerResult>;
}

export class PgProtonLedger implements ProtonLedger {
  readonly pool: Pool;

  constructor(connectionString: string) {
    this.pool = new Pool({
      connectionString,
      max: 16,
      keepAlive: true,
      connectionTimeoutMillis: 5_000,
      idleTimeoutMillis: 30_000,
      statement_timeout: 10_000,
      ssl: { rejectUnauthorized: false },
    });
    this.pool.on("error", (error) => {
      // Driver messages and attached clients can contain connection details.
      console.error("proton_ledger_pool_error", (error as NodeJS.ErrnoException).code ?? "unknown");
    });
  }

  async close(): Promise<void> {
    await this.pool.end();
  }

  private async call(sql: string, args: unknown[]): Promise<LedgerResult> {
    try {
      const { rows } = await this.pool.query(sql, args);
      return rows[0].result;
    } catch (error: any) {
      if (error?.code === "P0001")
        throw new LedgerError(
          CODES.has(error.message) ? error.message : "ledger_error",
        );
      throw error;
    }
  }

  async companyHireEnabled(company: string, agent: string): Promise<boolean | null> {
    const result: unknown = await this.call("select atum.company_hire_enabled($1::uuid,$2::uuid) as result", [company, agent]);
    if (result !== null && result !== true && result !== false) throw new Error("company_hire_policy_invalid");
    return result as boolean | null;
  }
  async companyHireReleased(company: string, agent: string, purchase: string): Promise<void> {
    await this.call("select atum.company_hire_released($1::uuid,$2::uuid,$3::uuid) as result", [company, agent, purchase]);
  }
  async companyHireReady(company: string, agent: string): Promise<boolean | null> {
    const result: unknown = await this.call("select atum.company_hire_ready($1::uuid,$2::uuid) as result", [company, agent]);
    if (result !== null && result !== true && result !== false) throw new Error("company_hire_readiness_invalid");
    return result as boolean | null;
  }
  async companyHireSync(company: string, agent: string, purchase: string, entitlement: string, paidThrough: string, ended: boolean): Promise<void> {
    await this.call("select atum.company_hire_sync($1::uuid,$2::uuid,$3::uuid,$4::uuid,$5::timestamptz,$6::boolean) as result",
      [company, agent, purchase, entitlement, paidThrough, ended]);
  }

  hold(principal: string, amount: bigint, key: string) {
    return this.call(
      "select ledger.hold($1::uuid, $2::bigint, 'purchase', $3) as result",
      [principal, amount.toString(), key],
    );
  }

  settlePurchase(hold: string, seller: string, order: string, key: string) {
    return this.call(
      "select ledger.settle_purchase($1::uuid, $2::uuid, $3, $4) as result",
      [hold, seller, order, key],
    );
  }

  reverse(operation: string, reason: string, actor: string, key: string) {
    return this.call("select ledger.reverse($1::uuid,$2,$3,$4) as result", [
      operation,
      reason,
      actor,
      key,
    ]);
  }

  release(hold: string, key: string) {
    return this.call("select ledger.release($1::uuid, $2) as result", [
      hold,
      key,
    ]);
  }
}

let shared: ProtonLedger | undefined;
let reversal: ProtonLedger | undefined;

/** Operator-only refund authority. The normal ledger_service DSN cannot reverse. */
export function protonReversalLedger(): ProtonLedger {
  if (!reversal) {
    const dsn = process.env.ATUM_STORE_REVERSAL_DSN;
    if (!dsn) throw new Error("ATUM_STORE_REVERSAL_DSN is not set");
    reversal = new PgProtonLedger(dsn);
  }
  return reversal;
}

/** One pool per process; tests replace it with setProtonLedger. */
export function protonLedger(): ProtonLedger {
  if (!shared) {
    const dsn = process.env.ATUM_LEDGER_DSN;
    if (!dsn) throw new Error("ATUM_LEDGER_DSN is not set");
    shared = new PgProtonLedger(dsn);
  }
  return shared;
}

export function setProtonLedger(ledger: ProtonLedger | undefined) {
  shared = ledger;
}

/** Proton prices are whole Protons; the ledger counts micro-Protons. */
export function toMicroProtons(amount: unknown): bigint {
  const text = String(
    typeof amount === "object" && amount !== null && "value" in amount
      ? (amount as any).value
      : amount,
  );
  if (!/^\d+$/.test(text)) throw new LedgerError("ledger_invalid_argument");
  return BigInt(text) * 1_000_000n;
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function principalOrThrow(value: unknown): string {
  if (typeof value !== "string" || !UUID.test(value))
    throw new LedgerError("ledger_unknown_principal");
  return value.toLowerCase();
}

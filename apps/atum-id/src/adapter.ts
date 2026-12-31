import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import { errors, type AdapterFactory, type AdapterPayload } from "oidc-provider";
import type postgres from "postgres";
import { Refusal, active, check, now, sha256, type Runtime } from "./config.js";
import { assertProvider, providerDatabase, validateApproval, type Approval } from "./authority.js";

interface Index {
  uid?: string;
  grantId?: string;
  unique?: boolean;
}
export interface PurgeResult {
  deletedVaultRows: number;
  deletedIngressRows: number;
}
export interface ExpiredCounts {
  expiredVaultRows: number;
  expiredIngressRows: number;
}
export interface PurgeLoopHandle {
  stop(): void;
}
export interface Vault {
  acquireCode(digest: string): Promise<() => Promise<void>>;
  put(kind: string, id: string, data: object, exp: number, index?: Index): Promise<boolean>;
  get<T>(kind: string, id: string): Promise<T | undefined>;
  take<T>(kind: string, id: string): Promise<T | undefined>;
  byUid(kind: string, uid: string): Promise<AdapterPayload | undefined>;
  consume(kind: string, id: string): Promise<boolean>;
  revoke(grant: string): Promise<void>;
  purge(): PurgeResult | Promise<PurgeResult>;
}
export function startVaultPurgeLoop(
  vault: Pick<Vault, "purge">,
  options: { intervalMs?: number; onError?: (err: unknown) => void } = {},
): PurgeLoopHandle {
  const intervalMs = options.intervalMs ?? 60_000;
  check(Number.isInteger(intervalMs) && intervalMs >= 50 && intervalMs <= 3_600_000);
  let stopped = false;
  let running = false;
  const timer = setInterval(async () => {
    if (stopped || running) return;
    running = true;
    try {
      await vault.purge();
    } catch (err) {
      if (!stopped) options.onError?.(err);
    } finally {
      running = false;
    }
  }, intervalMs);
  timer.unref();
  return {
    stop() {
      if (stopped) return;
      stopped = true;
      clearInterval(timer);
    },
  };
}
interface Row {
  cipher: Buffer;
  iv: Buffer;
  tag: Buffer;
  exp: number;
  uid?: string;
  grant?: string;
}
const lookup = (kind: string, id: string) => sha256(JSON.stringify([kind, id]));
abstract class EncryptedRows {
  private readonly key: Buffer;
  constructor(key: Buffer) {
    check(key.length === 32);
    this.key = Buffer.from(key);
  }
  protected seal(k: string, data: object, exp: number): Row {
    const iv = randomBytes(12);
    const aes = createCipheriv("aes-256-gcm", this.key, iv);
    aes.setAAD(Buffer.from(k + ":" + exp));
    const cipher = Buffer.concat([aes.update(JSON.stringify(data)), aes.final()]);
    return { cipher, iv, tag: aes.getAuthTag(), exp };
  }
  protected open<T>(key: string, row?: Row): T | undefined {
    if (!row || row.exp <= now()) return;
    const aes = createDecipheriv("aes-256-gcm", this.key, row.iv);
    aes.setAAD(Buffer.from(key + ":" + row.exp));
    aes.setAuthTag(row.tag);
    return JSON.parse(Buffer.concat([aes.update(row.cipher), aes.final()]).toString());
  }
}

/** A separate lock pool lets a winning exchange keep using adapter connections. */
export class PostgresVault extends EncryptedRows implements Vault {
  private readonly db: postgres.Sql;
  private readonly locks: postgres.Sql;
  constructor(url: string, key: Buffer, ca?: string) {
    super(key);
    this.db = providerDatabase(url, ca);
    this.locks = providerDatabase(url, ca);
  }
  async close() {
    await Promise.all([this.db.end({ timeout: 5 }), this.locks.end({ timeout: 5 })]);
  }
  private async run<T>(fn: (tx: postgres.TransactionSql) => Promise<T>): Promise<T> {
    try {
      const result = await this.db.begin(async (tx) => {
        await assertProvider(tx);
        return { value: await fn(tx) };
      });
      return result.value;
    } catch {
      throw new Refusal(503, "temporarily_unavailable");
    }
  }
  async acquireCode(digest: string) {
    const ready = Promise.withResolvers<void>();
    const done = Promise.withResolvers<void>();
    const held = this.locks.begin(async (tx) => {
      await assertProvider(tx);
      await tx`select pg_advisory_xact_lock(hashtextextended(${digest},682))`;
      ready.resolve();
      await done.promise;
    });
    held.catch(() => ready.reject(new Refusal(503, "temporarily_unavailable")));
    await ready.promise;
    return async () => {
      done.resolve();
      await held;
    };
  }
  async purge(): Promise<PurgeResult> {
    return this.run(async (tx) => {
      const vaultDeleted = await tx`delete from atum_id.vault where exp <= extract(epoch from clock_timestamp())`;
      const ingressDeleted = await tx`delete from atum_id.ingress where window_start < clock_timestamp()-interval '2 minutes'`;
      return {
        deletedVaultRows: vaultDeleted.count,
        deletedIngressRows: ingressDeleted.count,
      };
    });
  }
  async countExpired(): Promise<ExpiredCounts> {
    return this.run(async (tx) => {
      const [vaultRow] = await tx<{ count: number }[]>`select count(*)::int as count from atum_id.vault where exp <= extract(epoch from clock_timestamp())`;
      const [ingressRow] = await tx<{ count: number }[]>`select count(*)::int as count from atum_id.ingress where window_start < clock_timestamp()-interval '2 minutes'`;
      return {
        expiredVaultRows: vaultRow?.count ?? 0,
        expiredIngressRows: ingressRow?.count ?? 0,
      };
    });
  }
  async put(kind: string, id: string, data: object, exp: number, index: Index = {}) {
    const key = lookup(kind, id);
    // Keep cross-endpoint assertions through the full skew window.
    if (kind === "Assertion") exp = Math.max(exp, now() + 130);
    check(Number.isSafeInteger(exp) && exp > now());
    const row = this.seal(key, data, exp);
    return this.run(async (tx) => {
      const inserted = await tx`insert into atum_id.vault as v(lookup,uid,grant_digest,cipher,iv,tag,exp)
        values(${key},${index.uid ? lookup(kind, index.uid) : null},
          ${index.grantId ? sha256(index.grantId) : null},${row.cipher},${row.iv},${row.tag},${exp})
        on conflict(lookup) do update set uid=excluded.uid,grant_digest=excluded.grant_digest,
          cipher=excluded.cipher,iv=excluded.iv,tag=excluded.tag,exp=excluded.exp
        where ${!index.unique} or v.exp<=extract(epoch from clock_timestamp()) returning lookup`;
      return inserted.length === 1;
    });
  }
  async get<T>(kind: string, id: string) {
    return this.find<T>("lookup", lookup(kind, id));
  }
  async byUid(kind: string, uid: string) {
    return this.find<AdapterPayload>("uid", lookup(kind, uid));
  }
  private async find<T>(column: "lookup" | "uid", digest: string) {
    return this.run(async (tx) => {
      const [row] = await tx<(Row & { lookup: string })[]>`select lookup,cipher,iv,tag,exp::float8
        from atum_id.vault where ${tx(column)}=${digest} and exp>extract(epoch from clock_timestamp())`;
      return row && this.open<T>(row.lookup, row);
    });
  }
  async take<T>(kind: string, id: string) {
    const k = lookup(kind, id);
    return this.run(async (tx) => {
      const [row] = await tx<Row[]>`delete from atum_id.vault where lookup=${k} returning cipher,iv,tag,exp::float8`;
      return this.open<T>(k, row);
    });
  }
  async consume(kind: string, id: string) {
    const k = lookup(kind, id);
    return this.run(async (tx) => {
      const [row] = await tx<Row[]>`select cipher,iv,tag,exp::float8 from atum_id.vault where lookup=${k} for update`;
      const data = this.open<AdapterPayload>(k, row);
      if (!row || !data || data.consumed) return false;
      const next = this.seal(k, { ...data, consumed: now() }, row.exp);
      const changed = await tx`update atum_id.vault set cipher=${next.cipher},iv=${next.iv},tag=${next.tag}
        where lookup=${k} and exp>extract(epoch from clock_timestamp()) returning lookup`;
      return changed.length === 1;
    });
  }
  async revoke(grant: string) {
    await this.run(async (tx) => {
      await tx`delete from atum_id.vault where grant_digest=${sha256(grant)}`;
    });
  }
}

/** Atomic within one process. Inject the same instance across G1 listeners/restarts. */
export class MemoryVault extends EncryptedRows implements Vault {
  private readonly rows = new Map<string, Row>();
  private readonly exchanges = new Map<string, Promise<void>>();
  // Serialize the entire authenticated exchange, not only its consume update.
  // A loser must revoke only after the winning exchange has finished signing.
  async acquireCode(digest: string) {
    const pending = this.exchanges.get(digest);
    const { promise, resolve } = Promise.withResolvers<void>();
    this.exchanges.set(digest, promise);
    await pending;
    return async () => {
      if (this.exchanges.get(digest) === promise) this.exchanges.delete(digest);
      resolve();
    };
  }
  purge(): PurgeResult {
    let deletedVaultRows = 0;
    for (const [key, row] of this.rows) {
      if (row.exp <= now()) {
        this.rows.delete(key);
        deletedVaultRows++;
      }
    }
    return { deletedVaultRows, deletedIngressRows: 0 };
  }
  countExpired(): ExpiredCounts {
    let expiredVaultRows = 0;
    for (const row of this.rows.values()) {
      if (row.exp <= now()) expiredVaultRows++;
    }
    return { expiredVaultRows, expiredIngressRows: 0 };
  }
  private read<T>(key: string) {
    return this.open<T>(key, this.rows.get(key));
  }
  async put(kind: string, id: string, data: object, exp: number, index: Index = {}) {
    this.purge();
    const k = lookup(kind, id);
    if (index.unique && this.rows.has(k)) return false;
    check(exp > now());
    this.rows.set(k, {
      ...this.seal(k, data, exp),
      uid: index.uid && lookup(kind, index.uid),
      grant: index.grantId && sha256(index.grantId),
    });
    return true;
  }
  async get<T>(kind: string, id: string) {
    return this.read<T>(lookup(kind, id));
  }
  async take<T>(kind: string, id: string) {
    const key = lookup(kind, id),
      data = this.read<T>(key);
    this.rows.delete(key);
    return data;
  }
  async byUid(kind: string, uid: string) {
    for (const [key, row] of this.rows)
      if (row.uid === lookup(kind, uid) && row.exp > now()) return this.read<AdapterPayload>(key);
  }
  async consume(kind: string, id: string) {
    const k = lookup(kind, id),
      row = this.rows.get(k),
      data = this.read<AdapterPayload>(k);
    if (!row || !data || data.consumed) return false;
    this.rows.set(k, { ...row, ...this.seal(k, { ...data, consumed: now() }, row.exp) });
    return true;
  }
  async revoke(grant: string) {
    const digest = sha256(grant);
    for (const [k, row] of this.rows) if (row.grant === digest) this.rows.delete(k);
  }
}

export async function approval(c: Runtime, ref: string, client: string) {
  await active(c, client);
  const a = await c.vault.get<Approval>("Approval", ref);
  check(a && a.grant === ref, 400, "invalid_grant");
  validateApproval(a, client);
  return a;
}

export function adapter(c: Runtime): AdapterFactory {
  const v = c.vault;
  async function revoke(grant: string) {
    await c.authority.revokeGrant(grant);
    await v.revoke(grant);
  }
  return (kind) => ({
    async upsert(id, p, ttl) {
      const exp = p.exp ?? now() + (ttl ?? 600);
      const grantId = kind === "Grant" ? id : p.grantId;
      if (kind === "AuthorizationCode" || kind === "AccessToken") {
        check(grantId && grantId === p.accountId && p.clientId && p.scope === "openid" && p.jti === id);
        const a = await approval(c, grantId, p.clientId);
        if (kind === "AccessToken") {
          check(p.gty === "authorization_code" && exp <= now() + 300);
          if (a.atum_link_attempt)
            p.extra = { purpose: "link.complete", resource: c.issuer + "link/complete" };
          const completion = await c.authority.bindToken({
            grant: grantId,
            token_digest: sha256(id),
            expires_at: exp,
          });
          check(completion === !!a.atum_link_attempt);
        }
      }
      const ok = await v.put(kind, id, p, exp, { uid: p.uid, grantId, unique: kind === "ReplayDetection" });
      if (!ok) throw new errors.InvalidClientAuth();
    },
    find: (id) => v.get<AdapterPayload>(kind, id),
    findByUid: (uid) => v.byUid(kind, uid),
    async findByUserCode() {
      return undefined;
    },
    async consume(id) {
      if (!(await v.consume(kind, id))) {
        const p = await v.get<AdapterPayload>(kind, id);
        if (p?.grantId) await revoke(p.grantId);
        throw new errors.InvalidGrant();
      }
    },
    async destroy(id) {
      if (kind === "Grant") await revoke(id);
      else await v.take(kind, id);
    },
    revokeByGrantId: revoke,
  });
}

import { randomUUID } from "node:crypto";
import postgres from "postgres";
import type { Locale } from "./copy/index.js";
import { hostedCopy } from "./ui-contracts.js";
import { Refusal, b64, check, now, random, sha256, uuid, type ClientState } from "./config.js";

export interface Versions {
  account_terms: number;
  app_connection: number;
}
export interface Begin {
  client: string;
  interaction: string;
  verified_issuer: string;
  verified_sub: string;
  ip_bucket: string;
}
export interface Presentation {
  principal: string;
  account_label: string;
  app_label: string;
  app_id?: string;
  app_version_id?: string;
  versions: Versions;
  needs_ack: boolean;
  /** Absent only on screens stored before this field existed. The view then shows full consent. */
  link_state?: Pair["atum_link_state"];
  /** A native link alone is not evidence of consent to share with this client. */
  connection_confirmed?: boolean;
}
export interface Decision {
  interaction: string;
  client: string;
  decision: "approve" | "deny";
  versions: Versions;
  locale: Locale;
  copy_digest: string;
  acknowledged: boolean;
}
export interface Pair {
  sub: string;
  atum_installation_id: string;
  atum_link_state: "never_linked" | "linked" | "unlinked";
  atum_link_epoch: number;
}
export interface Approval extends Pair {
  grant: string;
  client: string;
  atum_link_attempt?: string;
}
export interface Binding {
  grant: string;
  token_digest: string;
  expires_at: number;
}
export interface Completion {
  client: string;
  token_digest: string;
  claim_id: string;
  claim_token_digest: string;
  assertion_jti: string;
  request_digest: string;
}
export interface StatusQuery {
  client: string;
  claim_id: string;
  attempt_digest: string;
}
export interface Receipt {
  claim_id: string;
  installation_id: string;
  link_epoch: number;
}
export type ClaimStatus =
  | (Receipt & { status: "committed" })
  | { claim_id: string; status: "open" | "fenced" | "unknown" };
export interface AuthorityStore {
  clientStates(): Promise<ClientState[]>;
  begin(input: Begin): Promise<Presentation>;
  authorize(input: Decision): Promise<Approval | null>;
  bindToken(input: Binding): Promise<boolean>;
  completeLink(input: Completion): Promise<Receipt>;
  claimStatus(input: StatusQuery): Promise<ClaimStatus>;
  revokeGrant(grant: string): Promise<void>;
}
export function validateApproval(value: Approval | null, client: string): asserts value is Approval {
  check(
    value &&
      value.client === client &&
      uuid.test(value.grant) &&
      /^ps_[\w-]{43}$/.test(value.sub) &&
      uuid.test(value.atum_installation_id) &&
      Number.isInteger(value.atum_link_epoch),
  );
  if (value.atum_link_state === "never_linked") {
    check(value.atum_link_epoch === 0 && value.atum_link_attempt && b64.test(value.atum_link_attempt));
  } else {
    check(
      (value.atum_link_state === "linked" || value.atum_link_state === "unlinked") &&
        value.atum_link_epoch > 0 &&
        value.atum_link_epoch <= 2147483647 &&
        value.atum_link_attempt === undefined,
    );
  }
}

interface FixtureGrant {
  principal: string;
  pair: Pair;
  approval: Omit<Approval, "atum_link_attempt">;
  attempt_digest?: string;
  deadline: number;
  consent: Decision;
  binding?: Binding;
  completion?: Completion;
  receipt?: Receipt;
}
/** Disposable G1 tables. Each state transition is synchronous before returning a Promise. */
export class FixtureAuthority implements AuthorityStore {
  readonly pairs = new Map<string, Pair>();
  readonly grants = new Map<string, FixtureGrant>();
  readonly cohort = new Set<string>();
  readonly decisions: Decision[] = [];
  readonly outbox = new Set<string>();
  // Principals with a recorded terms acknowledgement. Like SQL's needs_terms, it spans clients.
  private readonly acknowledged = new Set<string>();
  private readonly connections = new Set<string>();
  private readonly pending = new Map<string, { client: string; principal: string; deadline: number }>();
  private readonly claims = new Map<
    string,
    StatusQuery & { secret: string; deadline: number; superseded?: boolean; receipt?: Receipt }
  >();
  constructor(
    public states: ClientState[],
    public versions: Versions = { account_terms: 1, app_connection: 1 },
  ) {}
  async clientStates() {
    return this.states.map(({ client_id, app_id, status, metadata_sha256 }) => ({
      app_id,
      client_id,
      status,
      metadata_sha256,
    }));
  }
  private eligible(client: string, principal: string) {
    const status = this.states.find((s) => s.client_id === client)?.status;
    check(
      status === "live" || (status === "cohort" && this.cohort.has(client + ":" + principal)),
      403,
      "access_denied",
    );
  }
  private termsKey(principal: string) {
    return this.versions.account_terms + ":" + principal;
  }
  async begin(i: Begin): Promise<Presentation> {
    const principal = sha256(JSON.stringify([i.verified_issuer, i.verified_sub]));
    this.eligible(i.client, principal);
    check(!this.pending.has(i.interaction));
    this.pending.set(i.interaction, { client: i.client, principal, deadline: now() + 600 });
    return {
      principal,
      account_label: "Fixture " + principal.slice(0, 8),
      app_label: i.client,
      versions: { ...this.versions },
      needs_ack: !this.acknowledged.has(this.termsKey(principal)),
      link_state: this.pairs.get(i.client + ":" + principal)?.atum_link_state ?? "never_linked",
      connection_confirmed: this.connections.has(i.client + ":" + principal + ":" + this.versions.app_connection),
    };
  }
  async authorize(i: Decision): Promise<Approval | null> {
    const p = this.pending.get(i.interaction);
    check(
      p &&
        p.client === i.client &&
        p.deadline > now() &&
        i.copy_digest === hostedCopy[i.locale].digest &&
        sameVersions(i.versions, this.versions),
    );
    this.eligible(p.client, p.principal);
    const terms = this.termsKey(p.principal);
    check(i.decision !== "approve" || i.acknowledged || this.acknowledged.has(terms));
    this.pending.delete(i.interaction);
    this.decisions.push(structuredClone(i));
    if (i.decision !== "approve") return null;
    if (i.acknowledged) this.acknowledged.add(terms);
    const key = p.client + ":" + p.principal;
    this.connections.add(key + ":" + i.versions.app_connection);
    const pair = this.pairs.get(key) ?? {
      sub: "ps_" + random(),
      atum_installation_id: randomUUID(),
      atum_link_state: "never_linked",
      atum_link_epoch: 0,
    };
    this.pairs.set(key, pair);
    const approval: Approval = {
      ...pair,
      grant: randomUUID(),
      client: p.client,
      ...(pair.atum_link_state === "never_linked" ? { atum_link_attempt: random() } : {}),
    };
    const { atum_link_attempt, ...approvedPair } = approval;
    this.grants.set(approval.grant, {
      principal: p.principal,
      pair,
      approval: approvedPair,
      attempt_digest: atum_link_attempt && sha256(atum_link_attempt),
      deadline: now() + 600,
      consent: structuredClone(i),
    });
    return { ...approval };
  }
  private current(g: FixtureGrant | undefined): asserts g is FixtureGrant {
    check(g && g.deadline > now(), 400, "invalid_grant");
    this.eligible(g.approval.client, g.principal);
    check(
      g.consent.copy_digest === hostedCopy[g.consent.locale].digest &&
        sameVersions(g.consent.versions, this.versions) &&
        this.pairs.get(g.approval.client + ":" + g.principal) === g.pair,
      400,
      "invalid_grant",
    );
    check(
      g.pair.sub === g.approval.sub &&
        g.pair.atum_installation_id === g.approval.atum_installation_id &&
        g.pair.atum_link_epoch === (g.receipt?.link_epoch ?? g.approval.atum_link_epoch) &&
        g.pair.atum_link_state === (g.receipt ? "linked" : g.approval.atum_link_state),
      400,
      "invalid_grant",
    );
  }
  async bindToken(i: Binding) {
    const g = this.grants.get(i.grant);
    this.current(g);
    if (g.binding) {
      this.grants.delete(i.grant);
      throw new Refusal(400, "invalid_grant");
    }
    check(i.expires_at > now() && i.expires_at <= now() + 300 && i.expires_at <= g.deadline);
    g.binding = { ...i };
    return !!g.attempt_digest;
  }
  async revokeGrant(grant: string) {
    this.grants.delete(grant);
  }
  // Simulates a separately authenticated, pending app claim. No HTTP route.
  registerClaim(client: string, attempt: string, claim_id = randomUUID(), claim_token = random(),
    flags: { expired?: boolean; unbound?: boolean; superseded?: boolean } = {}) {
    check(!this.claims.has(claim_id));
    this.claims.set(claim_id, {
      client,
      claim_id,
      attempt_digest: flags.unbound ? "" : sha256(attempt),
      superseded: flags.superseded,
      secret: sha256(claim_token),
      deadline: flags.expired ? now() - 1 : now() + 300,
    });
    return { claim_id, claim_token };
  }
  async completeLink(i: Completion) {
    const g = [...this.grants.values()].find((v) => v.binding?.token_digest === i.token_digest);
    check(g && g.deadline > now(), 401, "invalid_token");
    try {
      this.current(g);
    } catch {
      throw new Refusal(403, "link_denied");
    }
    const a = g.approval;
    check(
      g.binding && g.binding.expires_at > now() && a.client === i.client && g.attempt_digest,
      401,
      "invalid_token",
    );
    if (g.receipt) {
      check(
        g.completion?.request_digest === i.request_digest &&
          g.completion.claim_id === i.claim_id &&
          g.completion.claim_token_digest === i.claim_token_digest,
        409,
        "link_conflict",
      );
      return { ...g.receipt };
    }
    const claim = this.claims.get(i.claim_id);
    check(
      claim &&
        !claim.receipt &&
        !claim.superseded &&
        claim.deadline > now() &&
        claim.client === i.client &&
        claim.secret === i.claim_token_digest &&
        claim.attempt_digest === g.attempt_digest &&
        g.pair.atum_link_state === "never_linked",
      403,
      "link_denied",
    );
    g.pair.atum_link_state = "linked";
    g.pair.atum_link_epoch = 1;
    g.completion = { ...i };
    g.receipt = { claim_id: i.claim_id, installation_id: a.atum_installation_id, link_epoch: 1 };
    this.outbox.add(i.claim_id);
    claim.receipt = { ...g.receipt };
    return { ...g.receipt };
  }
  async claimStatus(i: StatusQuery): Promise<ClaimStatus> {
    const claim = this.claims.get(i.claim_id);
    if (!claim || i.client !== claim.client || i.attempt_digest !== claim.attempt_digest)
      return { claim_id: i.claim_id, status: "unknown" };
    if (claim.receipt) return { ...claim.receipt, status: "committed" };
    const current = [...this.grants.values()].some(
      (g) =>
        g.approval.client === i.client &&
        g.attempt_digest === i.attempt_digest &&
        g.binding &&
        g.binding.expires_at > now() &&
        g.deadline > now(),
    );
    return { claim_id: i.claim_id, status: current ? "open" : "unknown" };
  }
}
export function sameVersions(a: Versions, b: Versions) {
  return a.account_terms === b.account_terms && a.app_connection === b.app_connection;
}

const SUPAVISOR_POOLER_HOST =
  /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\.pooler\.supabase\.com$/;
const SUPAVISOR_LOGIN_USER = /^atum_id_login\.[a-z0-9]{10,32}$/;

export function providerDatabase(url: string, ca?: string) {
  const dsn = new URL(url);
  const hostname = dsn.hostname.toLowerCase();
  const isPoolerHost = hostname.length <= 253 && SUPAVISOR_POOLER_HOST.test(hostname);
  const isSessionPort = dsn.port === "" || dsn.port === "5432";
  const validLogin =
    (dsn.username === "atum_id_login" && (!isPoolerHost || isSessionPort)) ||
    (isPoolerHost && SUPAVISOR_LOGIN_USER.test(dsn.username) && isSessionPort);
  check(
    ["postgres:", "postgresql:"].includes(dsn.protocol) &&
      validLogin &&
      !dsn.search &&
      !dsn.hash,
  );
  return postgres(url, {
    ssl: { rejectUnauthorized: true, ca },
    // postgres.js otherwise prints raw database notices to stdout, including in the purge CLI.
    onnotice: () => {},
    max: 4,
    connect_timeout: 5,
    connection: { options: "-c role=atum_id_provider", statement_timeout: 5000, lock_timeout: 2000 },
  });
}

export async function assertProvider(tx: postgres.TransactionSql) {
  try {
    await tx`set local role atum_id_provider`;
    await tx`set local statement_timeout = '5000ms'`;
    await tx`set local lock_timeout = '2000ms'`;
  } catch {
    throw new Refusal(503, "temporarily_unavailable");
  }
  const [role] = await tx`select session_user, current_user`;
  check(
    role?.session_user === "atum_id_login" && role.current_user === "atum_id_provider",
    503,
    "temporarily_unavailable",
  );
}

// Frozen atum.id/1 RPC surface. Each call pins one backend for both the identity check and RPC.
export class PostgresAuthority implements AuthorityStore {
  private readonly db: postgres.Sql;
  constructor(
    url: string,
    ca?: string,
  ) {
    this.db = providerDatabase(url, ca);
  }
  async revokeGrant(grant: string) {
    const r = await this.run<{ outcome: "revoked" }>(
      (s) => s`select atum_id.atum_id_revoke_grant(${grant}::uuid) as result`,
    );
    check(r.outcome === "revoked", 500, "server_error");
  }
  close() {
    return this.db.end({ timeout: 5 });
  }
  // This commits before the RPC starts. A busy retry, rollback or lost
  // response cannot refund a request. Only digests reach these buckets.
  private async charge(key: string, limit: number) {
    const allowed = await this.db.begin(async (tx) => {
      await assertProvider(tx);
      const [row] = await tx`insert into atum_id.ingress as b values
        (${sha256(key)}, date_trunc('minute',clock_timestamp()),1)
        on conflict(bucket) do update set window_start=excluded.window_start,
          hits=case when b.window_start=excluded.window_start then b.hits+1 else 1 end
        returning hits<=${limit} as allowed`;
      return row?.allowed === true;
    }).catch(() => { throw new Refusal(503, "temporarily_unavailable"); });
    check(allowed, 429, "rate_limited");
  }
  private async run<T extends { outcome: string }>(
    query: (
      sql: postgres.TransactionSql,
    ) => Promise<{ result: T | { outcome: "refused"; reason: string } }[]>,
  ): Promise<T> {
    for (let attempt = 0; ; attempt++) {
      try {
        const row = await this.db.begin(async (tx) => {
          await assertProvider(tx);
          const rows = await query(tx);
          check(rows.length === 1 && rows[0]?.result, 500, "server_error");
          return rows[0];
        });
        // Refusals commit counters and revocations. Only interpret them after COMMIT.
        const r = row.result;
        if ("reason" in r) {
          switch (r.reason) {
            case "rate_limited":
              throw new Refusal(429, "rate_limited");
            case "grant_denied":
              throw new Refusal(400, "invalid_grant");
            case "token_denied":
              throw new Refusal(401, "invalid_token");
            case "link_conflict":
              throw new Refusal(409, "link_conflict");
            case "link_denied":
              throw new Refusal(403, "link_denied");
            case "consent_stale":
              throw new Refusal(409, "consent_stale");
            case "client_denied":
            case "assertion_replayed":
              throw new Refusal(401, "invalid_client");
            case "interaction_denied":
              throw new Refusal(400, "interaction_expired");
            case "identity_denied":
            case "app_unavailable":
            case "link_unavailable":
            case "cohort_denied":
              throw new Refusal(403, "access_denied");
            default:
              throw new Refusal(500, "server_error");
          }
        }
        return r;
      } catch (e) {
        if (e instanceof Refusal) throw e;
        if (e instanceof postgres.PostgresError && e.code === "22023" && e.message === "atum_id_invalid_request")
          throw new Refusal(400, "invalid_request");
        if (e instanceof postgres.PostgresError && e.code === "40001" && e.message === "atum_id_busy") {
          if (!attempt) continue;
          throw new Refusal(503, "temporarily_unavailable");
        }
        throw new Refusal(500, "server_error");
      }
    }
  }
  async clientStates() {
    const r = await this.run<{ outcome: "ok"; clients: ClientState[] }>(
      (s) => s`select atum_id.atum_id_client_states() as result`,
    );
    check(r.outcome === "ok" && Array.isArray(r.clients), 500, "server_error");
    return r.clients;
  }
  async begin(i: Begin): Promise<Presentation> {
    await this.charge("ip:" + i.ip_bucket, 60);
    await this.charge("subject:" + i.verified_sub, 30);
    const r = await this.run<{
      outcome: "consent_required";
      account_label: string;
      app: { app_id: string; app_version_id: string; display_name: string };
      link_state: Pair["atum_link_state"];
      versions: Versions;
      decisions_required: string[];
    }>(
      (s) =>
        s`select atum_id.atum_id_begin(${i.client},${i.interaction},${i.verified_issuer},${i.verified_sub},${i.ip_bucket}) as result`,
    );
    check(
      r.outcome === "consent_required" &&
        r.decisions_required.includes("app_connection") &&
        uuid.test(r.app.app_id) &&
        uuid.test(r.app.app_version_id) &&
        ["never_linked", "linked", "unlinked"].includes(r.link_state),
      500,
      "server_error",
    );
    const needs_ack = r.decisions_required.includes("account_terms");
    // 0682 only exposes global terms. An unwithdrawn terms approval necessarily
    // covered Moon v1 only while Moon is the sole registration, including dark rows.
    let connection_confirmed = false;
    if (i.client === "moon-web" && r.link_state === "linked" && !needs_ack && r.versions.app_connection === 1) {
      const clients = await this.clientStates();
      connection_confirmed = clients.length === 1 && clients[0]?.client_id === i.client && clients[0].app_id === r.app.app_id;
    }
    return {
      principal: sha256(JSON.stringify([i.interaction, i.verified_issuer, i.verified_sub])),
      account_label: r.account_label,
      app_label: r.app.display_name,
      app_id: r.app.app_id,
      app_version_id: r.app.app_version_id,
      versions: r.versions,
      needs_ack,
      connection_confirmed,
      link_state: r.link_state,
    };
  }
  async authorize(i: Decision) {
    const versions = {
      app_connection: i.versions.app_connection,
      ...(i.acknowledged ? { account_terms: i.versions.account_terms } : {}),
    };
    const r = await this.run<
      | { outcome: "denied" }
      | {
          outcome: "approved";
          grant_ref: string;
          sub: string;
          installation_id: string;
          link_state: Pair["atum_link_state"];
          link_epoch: number;
          link_attempt?: string;
        }
    >(
      (s) =>
        s`select atum_id.atum_id_authorize(${i.interaction},${i.decision},${s.json(versions)},${i.locale},${i.copy_digest}) as result`,
    );
    if (r.outcome === "denied") return null;
    check(i.decision === "approve" && r.outcome === "approved", 500, "server_error");
    return {
      grant: r.grant_ref,
      client: i.client,
      sub: r.sub,
      atum_installation_id: r.installation_id,
      atum_link_state: r.link_state,
      atum_link_epoch: r.link_epoch,
      atum_link_attempt: r.link_attempt,
    };
  }
  async bindToken(i: Binding) {
    const r = await this.run<{ outcome: "bound"; completion_authority: boolean }>(
      (s) =>
        s`select atum_id.atum_id_bind_token(${i.grant},${i.token_digest},to_timestamp(${i.expires_at})) as result`,
    );
    check(r.outcome === "bound" && typeof r.completion_authority === "boolean", 500, "server_error");
    return r.completion_authority;
  }
  async completeLink(i: Completion) {
    await this.charge("complete:" + i.client, 300);
    await this.charge("token:" + i.token_digest, 30);
    const r = await this.run<Receipt & { outcome: "committed" | "replayed" }>(
      (s) =>
        s`select atum_id.atum_id_complete_link(${i.client},${i.token_digest},${i.claim_id},${i.claim_token_digest},${i.assertion_jti},${i.request_digest}) as result`,
    );
    check(r.outcome === "committed" || r.outcome === "replayed", 500, "server_error");
    return r;
  }
  async claimStatus(i: StatusQuery) {
    await this.charge("status:" + i.client, 300);
    const r = await this.run<ClaimStatus & { outcome: "ok" }>(
      (s) => s`select atum_id.atum_id_claim_status(${i.client},${i.claim_id},${i.attempt_digest}) as result`,
    );
    check(r.outcome === "ok", 500, "server_error");
    return r;
  }
}

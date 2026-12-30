/**
 * Disposable assembled B4 bridge.
 *
 * This starts the production app-bot host handler with a `pg` RPC adapter.
 * Every host operation therefore enters migration 0185 through the real named
 * SQL function.  The caller supplies an already-local MAS operator adapter and
 * local Moon/Andy resolver; neither credentials nor provider URLs are created
 * here.  It is intentionally not imported by application composition.
 */
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { createServer, type Server } from "node:https";
import { Readable } from "node:stream";
import type { AddressInfo } from "node:net";
import { Pool, type PoolConfig } from "pg";
import { appBotsHost } from "../apps/shell/src/lib/app-bots/host.ts";
import type { MasAuthority, Rpc } from "../apps/shell/src/lib/matrix-authority.ts";

type Sql = Pick<Pool, "query">;
type Value = string | number | boolean | null | string[];
type Signature = ReadonlyArray<readonly [string, string]>;

/** `pg` decodes timestamptz scalars (including values in SQL function JSON) as
 * Date objects. The production host boundary deliberately accepts JSON
 * timestamps only as ISO text or milliseconds, so preserve the wire contract
 * before a value reaches that handler. */
function hostJsonValue(value: unknown): unknown {
  if (value instanceof Date) return value.toISOString();
  if (Array.isArray(value)) return value.map(hostJsonValue);
  if (value && typeof value === "object")
    return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, hostJsonValue(item)]));
  return value;
}

/** Keep casts in this table: the bridge cannot silently interpolate values. */
const signatures: Readonly<Record<string, Signature>> = {
  app_bot_host_bots: [["p_host", "uuid"], ["p_digest", "text"]],
  app_bot_lease: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_operation", "text"]],
  app_bot_session_binding: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"]],
  app_bot_session_begin: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_operation", "text"], ["p_generation", "integer"]],
  app_bot_session_finish: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_operation", "uuid"], ["p_session_id", "text"], ["p_expires_at", "timestamptz"]],
  app_bot_session_abandon: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_operation", "uuid"]],
  app_bot_session_reconcile: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_absent", "boolean"]],
  app_bot_device_publish: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_generation", "integer"], ["p_device_id", "text"], ["p_ed25519", "text"], ["p_curve25519", "text"]],
  app_bot_turn_begin: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_room_id", "text"], ["p_event_id", "text"], ["p_event_at", "timestamptz"], ["p_sender_matrix_user", "text"], ["p_sender_device", "text"], ["p_room_kind", "text"], ["p_invocation_kind", "text"], ["p_invocation_utf16", "integer"], ["p_quote_source", "text"], ["p_quote_event_id", "text"], ["p_request_hash", "text"], ["p_conversation_key", "bytea"]],
  app_bot_turn_attempt_begin: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_turn", "uuid"], ["p_kind", "text"]],
  app_bot_turn_attempt_finish: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_turn", "uuid"], ["p_kind", "text"], ["p_attempt", "integer"], ["p_outcome", "text"], ["p_result_class", "text"]],
  app_bot_turn_finish: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_turn", "uuid"], ["p_outcome", "text"], ["p_unknown", "boolean"], ["p_reply_sha256", "text"], ["p_part_sha256s", "text[]"]],
  app_bot_turn_published: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_turn", "uuid"], ["p_event_ids", "text[]"], ["p_undeliverable", "text"]],
  app_bot_turns_unpublished: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"], ["p_since", "timestamptz"], ["p_after_created_at", "timestamptz"], ["p_after_turn", "uuid"], ["p_limit", "integer"]],
  app_bot_maintenance: [["p_host", "uuid"], ["p_digest", "text"], ["p_slug", "text"], ["p_instance", "uuid"]],
};

/** A direct named-argument adapter for migration 0185, suitable for `appBotsHost`. */
export function nativeAppBotsRpc(sql: Sql): Rpc {
  return async (name, args) => {
    const signature = signatures[name];
    if (!signature) throw new Error(`native_app_bot_rpc_unknown:${name}`);
    const missing = signature.filter(([key]) => !(key in args)).map(([key]) => key);
    const extra = Object.keys(args).filter(key => !signature.some(([known]) => known === key));
    if (missing.length || extra.length) throw new Error(`native_app_bot_rpc_shape:${name}`);
    const parameters: Value[] = [];
    const calls = signature.map(([key, cast], index) => {
      parameters.push(args[key] as Value);
      return `${key} => $${index + 1}::${cast}`;
    });
    const result = await sql.query(`select atum.${name}(${calls.join(", ")}) as value`, parameters);
    return hostJsonValue(result.rows[0]?.value);
  };
}

export type NativeAppBotsBridgeOptions = {
  /** A disposable local database with the complete migration chain including 0185. */
  pool?: Pool;
  database?: PoolConfig;
  /** Real local MAS implementation; no bridge stand-in is accepted. */
  mas: MasAuthority;
  hostId: string;
  /** The raw 43-character host token.  SQL receives only its SHA-256 digest. */
  token: string;
  conversationKey: Uint8Array;
  certificate: string | Buffer;
  privateKey: string | Buffer;
  /** Resolves only loopback M/A provider configuration for the proof. */
  resolve: NonNullable<Parameters<typeof appBotsHost>[2]["resolve"]>;
  issuer: string;
  /** The two checked-in PNGs, supplied explicitly when the bridge is bundled. */
  avatarAssets?: Partial<Record<"moon" | "andy", Uint8Array>>;
  port?: number;
};

export type NativeAppBotsBridge = {
  origin: string;
  rpc: Rpc;
  close(): Promise<void>;
};

const avatarDigests = {
  moon: "ec698df89207992344382758c00f119ec7f4b35945ebb1b46c58311ee4af90e0",
  andy: "f90550a45b41bcb71116f585627f7dfcf48f7bb799a0f1cb5bb6ff60e4a0cc6c",
} as const;

/** Loads the shipped bot avatars and refuses an unexpected or oversized asset. */
export function loadNativeAppBotAvatarAssets(platformRoot = process.cwd()): Record<"moon" | "andy", Uint8Array> {
  const result = {} as Record<"moon" | "andy", Uint8Array>;
  for (const slug of ["moon", "andy"] as const) {
    const bytes = readFileSync(join(platformRoot, "apps", "shell", "public", "specialists", `${slug}-bot.png`));
    if (bytes.byteLength > 128 * 1024 || createHash("sha256").update(bytes).digest("hex") !== avatarDigests[slug])
      throw new Error(`native_app_bot_avatar_invalid:${slug}`);
    result[slug] = bytes;
  }
  return result;
}

/**
 * Adapts the disposable proof's real MAS operator writes to the production
 * `MasAuthority` session seam.  It never creates, deactivates, or guesses a
 * bot account: the caller must hand it the two exact pre-created app users.
 */
export function createNativeAppBotsMasAuthority(input: {
  issuer: string;
  operator: {
    session(user: { id: string; userId: string }, deviceId: string, label: string, lifetime?: number): Promise<{ id: string; accessToken: string }>;
    regenerate(sessionId: string): Promise<string>;
    revoke(sessionId: string): Promise<unknown>;
  };
  users: Readonly<Record<"moon" | "andy", { id: string; userId: string }>>;
}): MasAuthority {
  const users = new Map(Object.values(input.users).map(user => [user.id, user]));
  const expiry = () => new Date(Date.now() + 3_600_000).toISOString();
  const user = (masUser: unknown) => {
    if (typeof masUser !== "string" || !users.has(masUser)) throw new Error("native_app_bot_mas_user_unknown");
    return users.get(masUser)!;
  };
  return {
    async introspect() { throw new Error("native_app_bot_mas_introspection_unused"); },
    async userStatus(binding) {
      if (binding.issuer !== input.issuer) throw new Error("native_app_bot_mas_issuer_invalid");
      user(binding.masUser);
      // These isolated accounts are created active just before this adapter is
      // constructed. Session operations below are real MAS administrative API
      // calls; no cached app-bot bearer is ever used.
      return "active";
    },
    async userMatrixId(binding) {
      if (binding.issuer !== input.issuer) throw new Error("native_app_bot_mas_issuer_invalid");
      return user(binding.masUser).userId;
    },
    async session(action, binding) {
      if (action === "create") {
        const created = await input.operator.session(user(binding.masUser), binding.deviceId,
          `Atum app bot ${binding.slug} g${binding.deviceGeneration} op ${binding.operationId}`, 3600);
        return { data: { id: created.id, attributes: { access_token: created.accessToken, expires_at: expiry() } } };
      }
      if (action === "rotate") {
        const token = await input.operator.regenerate(binding.sessionId);
        return { data: { id: binding.sessionId, attributes: { access_token: token, expires_at: expiry() } } };
      }
      await input.operator.revoke(binding.sessionId);
      return null;
    },
    async agentUser() { throw new Error("native_app_bot_mas_agent_user_unused"); },
  };
}

/**
 * Starts a loopback-only HTTPS wrapper around the production host handler.
 * `seedNativeAppBotsHost` must run first so the real database accepts the
 * caller's bearer digest and already-provisioned bot/MAS identities.
 */
export async function createNativeAppBotsBridge(options: NativeAppBotsBridgeOptions): Promise<NativeAppBotsBridge> {
  if (!/^[A-Za-z0-9_-]{43}$/u.test(options.token)) throw new Error("native_app_bot_token_invalid");
  if (!(options.conversationKey instanceof Uint8Array) || options.conversationKey.byteLength !== 32) throw new Error("native_app_bot_key_invalid");
  const ownsPool = !options.pool;
  const pool = options.pool ?? new Pool(options.database);
  const rpc = nativeAppBotsRpc(pool);
  const avatarAssets = options.avatarAssets ?? loadNativeAppBotAvatarAssets();
  for (const slug of ["moon", "andy"] as const) {
    const bytes = avatarAssets[slug];
    if (!bytes || bytes.byteLength > 128 * 1024 || createHash("sha256").update(bytes).digest("hex") !== avatarDigests[slug])
      throw new Error(`native_app_bot_avatar_invalid:${slug}`);
  }
  const digest = createHash("sha256").update(options.token, "utf8").digest("hex");
  // Confirm the credential is real SQL state before accepting any HTTP input.
  await rpc("app_bot_host_bots", { p_host: options.hostId, p_digest: digest });
  let origin: string | null = null;
  const handle = appBotsHost({ issuer: options.issuer }, options.mas, {
    rpc,
    enabled: () => true,
    publicOrigin: () => origin,
    conversationKey: () => options.conversationKey,
    resolve: options.resolve,
  });
  const server: Server = createServer({ cert: options.certificate, key: options.privateKey }, (incoming, outgoing) => {
    void (async () => {
      const url = new URL(incoming.url ?? "/", "https://127.0.0.1");
      const asset = /^\/specialists\/(moon|andy)-bot\.png$/u.exec(url.pathname);
      if (asset && incoming.method === "GET") {
        const bytes = avatarAssets[asset[1] as "moon" | "andy"]!;
        outgoing.writeHead(200, { "Content-Type": "image/png", "Content-Length": bytes.byteLength,
          "Cache-Control": "public, max-age=300", "X-Content-Type-Options": "nosniff" });
        outgoing.end(bytes);
        return;
      }
      const prefix = "/api/matrix/v1/app-bots/host/";
      if (!url.pathname.startsWith(prefix)) { outgoing.writeHead(404).end(); return; }
      const path = url.pathname.slice(prefix.length).split("/").filter(Boolean).map(decodeURIComponent);
      const controller = new AbortController();
      incoming.once("aborted", () => controller.abort());
      const requestHeaders = new Headers();
      for (const [name, value] of Object.entries(incoming.headers)) {
        if (typeof value === "string") requestHeaders.set(name, value);
        else if (Array.isArray(value)) for (const part of value) requestHeaders.append(name, part);
      }
      const request = new Request(url, {
        method: incoming.method,
        headers: requestHeaders,
        ...(incoming.method === "GET" || incoming.method === "HEAD" ? {} : { body: Readable.toWeb(incoming) as ReadableStream, duplex: "half" as const }),
        signal: controller.signal,
      });
      const response = await handle(request, path);
      const headers = Object.fromEntries(response.headers.entries());
      outgoing.writeHead(response.status, headers);
      if (!response.body) { outgoing.end(); return; }
      Readable.fromWeb(response.body as import("node:stream/web").ReadableStream).pipe(outgoing);
    })().catch(() => { if (!outgoing.headersSent) outgoing.writeHead(503, { "content-type": "application/json" }); outgoing.end('{"error":"unavailable"}'); });
  });
  await new Promise<void>((resolve, reject) => { server.once("error", reject); server.listen(options.port ?? 0, "127.0.0.1", () => resolve()); });
  const address = server.address() as AddressInfo;
  origin = `https://127.0.0.1:${address.port}`;
  return {
    origin,
    rpc,
    async close() {
      server.closeAllConnections();
      await new Promise<void>(resolve => server.close(() => resolve()));
      if (ownsPool) await pool.end();
    },
  };
}

/**
 * Seeds only custody prerequisites through 0185's operator functions.  Human
 * principals, consents, links and provider subjects intentionally remain the
 * caller's native fixture responsibility, so this helper cannot fabricate
 * admission results.
 */
export async function seedNativeAppBotsHost(sql: Sql, input: { operator: string; hostId: string; token: string; issuer: string; masUsers: Record<"moon" | "andy", string> }) {
  if (!/^[A-Za-z0-9_-]{43}$/u.test(input.token)) throw new Error("native_app_bot_token_invalid");
  const digest = createHash("sha256").update(input.token, "utf8").digest("hex");
  await sql.query("select atum.app_bot_host_add($1::text, $2::uuid, $3::text)", [input.operator, input.hostId, digest]);
  for (const slug of ["moon", "andy"] as const) {
    await sql.query("select atum.app_bot_provision($1::text, $2::text, $3::text, $4::text)", [input.operator, slug, input.issuer, input.masUsers[slug]]);
    await sql.query("select atum.app_bot_set_state($1::text, $2::text, 'active')", [input.operator, slug]);
    // The assembled recovery proof explicitly exercises authenticated source
    // retrieval after a controller crash. Production defaults this capability
    // off, so enable it only in this disposable native fixture.
    await sql.query("select atum.app_bot_set_retrieval($1::text, $2::text, true)", [input.operator, slug]);
  }
  return { digest };
}

const APPS = {
  moon: "00000000-0000-4000-8000-000000000002",
  andy: "00000000-0000-4000-8000-000000000003",
} as const;

/**
 * Native admission fixture used by the assembled B4 bridge.  It deliberately
 * uses the same matrix/link/claim functions as the 0185 pgTAP fixture, while
 * accepting the Matrix ids created by the disposable MAS/Synapse proof.
 */
export async function seedNativeAppBotAdmission(sql: Sql, input: {
  operator: string; issuer: string; hostId: string; token: string; masUsers: Record<"moon" | "andy", string>;
  people: ReadonlyArray<{ principal: string; subject: string; matrixUser: string; locale?: "vi" | "en" }>;
}) {
  if (!input.people.length) throw new Error("native_app_bot_people_required");
  await seedNativeAppBotsHost(sql, input);
  for (const person of input.people) {
    await sql.query("insert into atum.principals(id,kind,state) values($1::uuid,'human','active') on conflict(id) do update set state='active'", [person.principal]);
    await sql.query("insert into atum.principal_identities(issuer,subject,principal) values($1,$2,$3::uuid) on conflict(issuer,subject) do update set principal=excluded.principal", [input.issuer, person.subject, person.principal]);
    await sql.query("select atum.matrix_human_user_record($1::uuid,$2,$3,$4)", [person.principal, input.issuer, person.subject, person.matrixUser]);
  }
  for (const [index, slug] of (["moon", "andy"] as const).entries()) {
    const appId = APPS[slug];
    const version = `18500000-0000-4000-8000-${String(20 + index).padStart(12, "0")}`;
    const returnUri = `https://proof.${slug}.local/linked`;
    const desktopReturn = `http://127.0.0.1:54321/atum/app-link/${(slug === "moon" ? "M" : "A").repeat(43)}`;
    await sql.query("insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at) values($1::uuid,$2::uuid,$3,'internal',2,repeat($4,64),'approved','passed',repeat($5,64),clock_timestamp(),clock_timestamp()) on conflict(id) do nothing", [version, appId, `185.native.${slug}`, slug === "moon" ? "a" : "c", slug === "moon" ? "b" : "d"]);
    await sql.query("update atum.apps set active_version_id=$1::uuid,status='active',launch_policy='linked_only',connection_required=true where id=$2::uuid", [version, appId]);
    await sql.query("select atum.configure_app_launch_eligibility($1::uuid,true,$2,false)", [appId, "native app-bot proof"]);
    await sql.query("insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri) values($1::uuid,$2::uuid,$3) on conflict do nothing", [appId, version, returnUri]);
    for (const [personIndex, person] of input.people.entries()) {
      const locale = person.locale ?? "vi";
      await sql.query("select atum.app_bot_consent($1::uuid,$2,1,$3)", [person.principal, slug, locale]);
      const fixtureHash = (purpose: string) => createHash("sha256").update(`${slug}:${person.principal}:${personIndex}:${purpose}`, "utf8").digest("hex");
      const request = fixtureHash("request");
      const verifier = fixtureHash("attempt");
      const initiation = await sql.query("select atum.matrix_issue_app_link_initiation_v2($1::uuid,$2::uuid,'desktop',$3,$4,$5,120,1800) as value", [person.principal, appId, request, verifier, desktopReturn]);
      const initiationId = initiation.rows[0]?.value?.initiation_id;
      if (typeof initiationId !== "string") throw new Error("native_app_bot_link_initiation_invalid");
      await sql.query("select atum.bind_app_link_initiation_v2($1,$2,true)", [request, verifier]);
      const providerSubject = `${slug === "moon" ? "M" : "A"}`.repeat(42) + String.fromCharCode(66 + personIndex);
      const claim = `${slug}-native-${personIndex}`;
      const code = fixtureHash("claim-code");
      const claimVerifier = fixtureHash("claim-request");
      const secret = fixtureHash("return-code");
      const created = await sql.query("select atum.create_bound_app_claim($1::uuid,$2::uuid,$3,$4,600,$5,$6,$7,$8) as value", [appId, version, providerSubject, claim, returnUri, code, claimVerifier, verifier]);
      const claimId = created.rows[0]?.value?.claim_id;
      if (typeof claimId !== "string") throw new Error("native_app_bot_claim_invalid");
      await sql.query("select atum.matrix_attach_app_claim($1,$2)", [code, secret]);
      await sql.query("select atum.matrix_confirm_app_link($1::uuid,$2::uuid,$3::uuid,$4)", [person.principal, appId, initiationId, secret]);
      await sql.query("update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where claim_id=$1::uuid and event_type='claim.redeemed' and wire_profile='atum.app-lifecycle/2'", [claimId]);
    }
  }
}

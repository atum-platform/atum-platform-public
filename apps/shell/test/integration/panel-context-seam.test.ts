// @vitest-environment node
/**
 * The byte-carrying `atum.panel-context/1` seam (spec/bot-api/v1.7), run by
 * scripts/run-panel-context-seam.mjs. For each of the four listed apps:
 *
 *   Matrix content -> real bot host pipeline and platform client -> HTTP -> real Shell
 *   host handler -> PG17 `bot_api_ingress_admit` -> real webhook worker -> HTTP receiver
 *
 * Only the Matrix SDK, MAS and the public-HTTPS egress check are replaced. Every app runs
 * in one transaction that is always rolled back, with synthetic identities. Assertions
 * compare values without printing them, because in assembled mode they are another
 * repository's captured bytes.
 */
import { createHash, randomUUID } from "node:crypto";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, request as httpRequest, type IncomingMessage, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
// @ts-ignore -- pg is present in the repository install; the declaration package is not.
import { Client } from "pg";

vi.mock("server-only", () => ({}));

import { appBotsHost } from "@/lib/app-bots/host";
import { appRegistrationDigest, configuredAppRegistration } from "@/lib/app-registration";
import { resolvePanelContextSurface } from "@/lib/app-manifest";
import type { MasAuthority } from "@/lib/matrix-authority";

type Json = Record<string, any>;
const CONTEXT_KEY = "io.atum.app_bot.panel_context";
const repository = fileURLToPath(new URL("../../../../", import.meta.url));
const pack = (name: string): Json => JSON.parse(readFileSync(join(repository, "spec/bot-api/v1.7/fixtures", `${name}.json`), "utf8"));

/** Never skipped: without the runner's environment this file fails. */
function required(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`${name}_required`);
  return value;
}
const databaseUrl = required("ATUM_PANEL_CONTEXT_SEAM_DATABASE_URL");
if (new URL(databaseUrl).hostname !== "127.0.0.1") throw new Error("panel_context_seam_database_must_be_local");
const reportPath = required("ATUM_PANEL_CONTEXT_SEAM_REPORT");
/** Set only in assembled mode: Desktop's captured Matrix content is read from it, and webhook bodies are written to it. */
const seamDirectory = process.env.PANEL_SEAM_DIR || null;

const stages: string[] = [];
/** A payload-free assertion: a failure names the stage and nothing else. */
function check(stage: string, passed: boolean): void {
  if (!passed) throw new Error(`panel_context_seam_mismatch:${stage}`);
  stages.push(stage);
}
const same = (stage: string, actual: unknown, wanted: unknown) => check(stage, isDeepStrictEqual(actual, wanted));
const sha256 = (value: string | Uint8Array) => createHash("sha256").update(value).digest("hex");
const wire = (value: unknown) => JSON.parse(JSON.stringify(value));
const write = (name: string, bytes: string | Uint8Array) => {
  if (!seamDirectory) return;
  const target = join(seamDirectory, name);
  mkdirSync(join(target, ".."), { recursive: true });
  writeFileSync(target, bytes, { mode: 0o600 });
};

const RECORD = "3f2b6c1e-7a54-4d0e-9a51-0c2f6d1b8e77";
const host = pack("host.admit"), routeHost = pack("route-only.host");
const matrixContent = (appId: string, text: string, context: Json): Json =>
  ({ msgtype: "m.text", body: text, [CONTEXT_KEY]: { v: 1, app_id: appId, ...context } });
const APPS: Array<{ slug: string; appId: string; event: string; content: Json; admit?: Json; draft?: Json; update?: string }> = [
  { slug: "andy", appId: "00000000-0000-4000-8000-000000000003", event: host.event_ref,
    content: seamDirectory ? JSON.parse(readFileSync(join(seamDirectory, "matrix.event.json"), "utf8")) : pack("matrix.event"),
    admit: host, draft: pack("sql.draft"), update: "webhook.update" },
  { slug: "taylor", appId: "00000000-0000-4000-8000-000000000005", event: routeHost.event_ref,
    content: pack("route-only.matrix"), admit: routeHost, draft: routeHost.draft, update: "route-only.webhook" },
  { slug: "moon", appId: "00000000-0000-4000-8000-000000000002", event: "$panel-context-0672-moon",
    content: matrixContent("00000000-0000-4000-8000-000000000002", "Giải thích phần này giúp mình", { surface: "panel", route_id: "readings",
      path: `/readings/charts/${RECORD}`, entity: { kind: "reading", id: RECORD, label: "Lá số của mình" } }) },
  { slug: "nobitax", appId: "6cf4e8ab-b4a6-40b7-a9ac-0afda16e5a1f", event: "$panel-context-0672-nobitax",
    content: matrixContent("6cf4e8ab-b4a6-40b7-a9ac-0afda16e5a1f", "Hồ sơ này thiếu gì?", { surface: "panel", route_id: "vault", path: "/kho-ho-so" }) },
];

interface ClientModules {
  BotApiHostPipeline: new (input: Json) => { hint(room: string, event: string): Promise<boolean> };
  BotApiWorker: new (input: Json) => { deliverOne(): Promise<boolean> };
  AppBotPlatformClient: new (input: Json) => { json(path: string, body?: unknown, query?: unknown, limit?: number): Promise<Json> };
}
/** The bot host is a separate TypeScript project, so it is loaded at run time and never enters the Shell's type graph. */
async function loadClient(): Promise<ClientModules> {
  const load = (name: string) => import(/* @vite-ignore */ join(repository, "client/packages/cloud-controller/src/app-bots", `${name}.ts`)) as Promise<any>;
  const [pipeline, worker, platform] = await Promise.all([load("bot-api-host"), load("bot-api-worker"), load("platform-client")]);
  return { BotApiHostPipeline: pipeline.BotApiHostPipeline, BotApiWorker: worker.BotApiWorker, AppBotPlatformClient: platform.AppBotPlatformClient };
}

async function readAll(request: IncomingMessage): Promise<Buffer> {
  const chunks: Buffer[] = [];
  for await (const chunk of request) chunks.push(Buffer.from(chunk));
  return Buffer.concat(chunks);
}
const listen = (server: Server) => new Promise<string>((resolve, reject) => {
  server.once("error", reject);
  server.listen(0, "127.0.0.1", () => resolve(`http://127.0.0.1:${(server.address() as AddressInfo).port}`));
});
const close = (server: Server) => new Promise<void>(resolve => { server.close(() => resolve()); server.closeAllConnections(); });

const db = new Client({ connectionString: databaseUrl });
let modules: ClientModules;
beforeAll(async () => { [modules] = await Promise.all([loadClient(), db.connect()]); });
afterAll(async () => {
  await db.end();
  writeFileSync(reportPath, JSON.stringify(stages), { mode: 0o600 });
});

/** One statement at a time as `service_role`, each in a savepoint, as PostgREST would run it. */
let queue: Promise<unknown> = Promise.resolve();
function asService<T>(statement: string, values: unknown[]): Promise<T[]> {
  const run = async () => {
    await db.query("savepoint seam; set local role service_role");
    try {
      const { rows } = await db.query(statement, values);
      await db.query("reset role; release savepoint seam");
      return rows as T[];
    } catch (error) {
      await db.query("rollback to savepoint seam; reset role");
      throw error;
    }
  };
  const next = queue.then(run, run);
  queue = next.catch(() => undefined);
  return next;
}
const identifier = (value: string) => { if (!/^[a-z][a-z0-9_]*$/u.test(value)) throw new Error("identifier_invalid"); return value; };
async function rpc(name: string, args: Json): Promise<any> {
  const entries = Object.entries(args).filter(([, value]) => value !== undefined);
  const list = entries.map(([key], index) => `${identifier(key)} => $${index + 1}`).join(", ");
  const [row] = await asService<{ value: unknown }>(`select atum.${identifier(name)}(${list}) as value`,
    entries.map(([, value]) => value !== null && typeof value === "object" && !Array.isArray(value) ? JSON.stringify(value) : value));
  return row?.value ?? null;
}
/** The part of the Supabase client that `resolvePanelContextSurface` uses, over the same transaction. */
const service = { schema: () => ({
  rpc: async (name: string, args: Json = {}) => {
    try { return { data: await rpc(name, args), error: null }; } catch (error) { return { data: null, error }; }
  },
  from: (table: string) => {
    const filters: Array<[string, unknown]> = [];
    let columns = "";
    const query = {
      select: (list: string) => { columns = list.split(",").map(column => identifier(column.trim())).join(", "); return query; },
      eq: (column: string, value: unknown) => { filters.push([column, value]); return query; },
      maybeSingle: async () => {
        const where = filters.map(([column], index) => `t.${identifier(column)} = $${index + 1}`).join(" and ");
        try {
          const rows = await asService<{ value: unknown }>(`select to_jsonb(r) as value from (select ${columns} from atum.${identifier(table)} t where ${where}) r`, filters.map(([, value]) => value));
          return { data: rows[0]?.value ?? null, error: rows.length > 1 ? { message: "multiple_rows" } : null };
        } catch (error) { return { data: null, error }; }
      },
    };
    return query;
  },
}) };

const PERSON = { matrix: host.draft.sender_principal_ref as string, name: host.draft.display_name as string, room: host.room_ref as string, subject: "PANELPERSON0672A" };
const OTHER = { matrix: "@panel_other_0672:atumplatform.com", name: "Panel Other 0672", room: "!panel-context-0672-other:chat.example", subject: "PANELPERSON0672B" };

/** One registered app at its bundled digest, its panel, an active Bot API bot, two people, one host credential and a webhook. */
async function seed(app: { slug: string; appId: string }, credential: { host: string; token: string }) {
  const registration = configuredAppRegistration(app.slug, {})!;
  const version = randomUUID();
  const hook = `https://${app.slug}-seam-0672.example/hook`;
  await db.query(`insert into atum.apps(id,slug,display_name,verification_tier,status,disabled_at,disabled_reason)
    values($1,$2,$3,'verified','disabled',clock_timestamp(),'0672 seam') on conflict(id) do nothing`, [app.appId, app.slug, registration.specialist.name]);
  await db.query(`insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,config_digest,manifest_digest,status,
      conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
    values($1,$2,'672.seam','remote',$3,2,repeat('1',64),$4,'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp())`,
    [version, app.appId, new URL(hook).origin, appRegistrationDigest(registration)]);
  const commerceFree = registration.surface!.panel_menu.filter(item => !["chat", "account", "settings"].includes(item.id));
  await db.query("select atum.register_app_panel($1,$2,$3)", [app.appId, version,
    JSON.stringify({ profile: "atum.app-panel/1", pages: commerceFree.map(item => ({ route_id: item.id, glyph: "article" })) })]);
  await db.query("update atum.apps set active_version_id=$2,status='active',disabled_at=null,disabled_reason=null where id=$1", [app.appId, version]);
  await db.query("insert into atum.app_launch_endpoints(app_id,app_version_id,path,session_route_ids,declaration_digest,enabled) values($1,$2,'/atum/launch',$3,repeat('3',64),true)",
    [app.appId, version, commerceFree.map(item => item.id)]);
  if (!(await db.query("select 1 from atum_private.app_bots where app_id=$1", [app.appId])).rowCount) {
    await db.query("select atum.app_bot_enroll('seam',$1,$2,repeat('c',64),1,'chat',false)", [app.appId, `/specialists/${app.slug}-bot.png`]);
  }
  await db.query("select atum.app_bot_provision('seam',$1,'https://mas.test',$2)", [app.slug, `SEAM0672${app.slug.toUpperCase()}`]);
  await db.query("update atum_private.app_bot_devices set ed25519=repeat('A',43),curve25519=repeat('B',43),published_at=clock_timestamp() where app_id=$1 and published_at is null", [app.appId]);
  await db.query("select atum.app_bot_set_state('seam',$1,'active')", [app.slug]);
  await db.query("select atum.bot_api_app_register($1)", [app.appId]);
  await db.query("select atum.bot_api_operator_set_mode($1,'bot_api','0672 seam')", [app.appId]);
  await db.query("select atum.bot_api_webhook_set($1,config_epoch,$2,'seam-secret',array['message']) from atum_private.bot_api_apps where app_id=$1", [app.appId, hook]);
  for (const person of [PERSON, OTHER]) {
    const principal = randomUUID();
    await db.query("insert into atum.principals(id,kind,state) values($1,'human','active')", [principal]);
    await db.query("insert into atum.principal_identities(issuer,subject,principal) values('https://mas.test',$1,$2)", [person.subject, principal]);
    await db.query("insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values($1,'https://mas.test',$2,$3)", [principal, person.subject, person.matrix]);
    await db.query("select atum_private.canonical_room_record($1,$2,null,$3)", [principal, app.appId, person.room]);
    await db.query("select atum.app_bot_consent($1,$2,disclosure_version,'vi','desktop') from atum_private.app_bots where slug=$2", [principal, app.slug]);
  }
  await db.query("select atum.app_bot_host_add('seam',$1,$2)", [credential.host, sha256(credential.token)]);
  // CI runs this after pgTAP, and 0400 commits a pending Moon delivery the worker would lease first. Rolled back with the rest.
  await db.query("delete from atum_private.bot_api_deliveries where app_id=$1", [app.appId]);
  return { hook };
}

type Receipt = { body: Buffer; secret: string | undefined };
async function inTransaction(app: (typeof APPS)[number], run: (seam: {
  send(event: Json): Promise<{ admitted: boolean; body: Json; draft: Json; receipt: Receipt; row: Json }>;
}) => Promise<void>) {
  const directory = mkdtempSync(join(tmpdir(), "atum-panel-context-seam-"));
  const credential = { host: randomUUID(), token: "s".repeat(43) };
  const tokenFile = join(directory, "token");
  writeFileSync(tokenFile, credential.token); chmodSync(tokenFile, 0o600);
  const admits: Buffer[] = [], drafts: Json[] = [], receipts: Receipt[] = [];
  const events = new Map<string, Json>();
  const handle = appBotsHost({ issuer: "https://mas.test/" }, {} as MasAuthority, {
    enabled: () => true, publicOrigin: () => "https://api.atumplatform.com", conversationKey: () => null,
    botApiObjects: {} as never,
    rpc: async (name, args) => { if (name === "bot_api_ingress_admit") drafts.push(wire(args.p_draft)); return rpc(name, args); },
    panelContextSurface: (slug, appId) => resolvePanelContextSurface(slug, appId, service as never),
  });
  const shell = createServer((incoming, outgoing) => void (async () => {
    const body = await readAll(incoming);
    const url = new URL(incoming.url!, "https://api.atumplatform.com");
    const path = url.pathname.split("/app-bots/host/")[1]!.split("/");
    if (path.at(-1) === "admit") admits.push(body);
    const response = await handle(new Request(url, { method: incoming.method!, headers: incoming.headers as Record<string, string>,
      ...(incoming.method === "GET" ? {} : { body: new Uint8Array(body) }) }), path);
    outgoing.writeHead(response.status, Object.fromEntries(response.headers));
    outgoing.end(Buffer.from(await response.arrayBuffer()));
  })().catch(() => { outgoing.writeHead(500).end(); }));
  const receiver = createServer((incoming, outgoing) => void (async () => {
    receipts.push({ body: await readAll(incoming), secret: incoming.headers["x-telegram-bot-api-secret-token"] as string | undefined });
    outgoing.writeHead(200).end();
  })());
  await db.query("begin");
  try {
    const { hook } = await seed(app, credential);
    const [shellUrl, receiverUrl] = await Promise.all([listen(shell), listen(receiver)]);
    const platform = new modules.AppBotPlatformClient({ slug: app.slug, origin: "https://platform.test", hostId: credential.host, tokenFile,
      fetchImpl: ((input: URL, init: RequestInit) => fetch(new URL(input.pathname + input.search, shellUrl), init)) as never });
    const bots = (await platform.json("/bots", undefined, undefined, 256 * 1024)).bots as Json[];
    const bot = bots.find(entry => entry.app_id === app.appId)!;
    check(`${app.slug}:catalog`, bot?.transport_mode === "bot_api");
    const engine = { queue: { command: async (command: Json) => {
      if (command.kind === "appBotReadEvent") return events.get(command.eventId) ?? null;
      if (command.kind === "appBotMembers") {
        const person = command.roomId === OTHER.room ? OTHER : PERSON;
        return [{ userId: person.matrix, membership: "join", displayName: person.name }, { userId: bot.user_id, membership: "join" }];
      }
      return undefined;
    } } };
    const pipeline = new modules.BotApiHostPipeline({ slug: app.slug, appId: app.appId, displayName: bot.display_name, botUserId: bot.user_id, engine, platform });
    const worker = new modules.BotApiWorker({ botSlug: app.slug, appId: app.appId, botId: bot.bot_id, deviceGeneration: 1, adapter: platform, engine,
      directAudience: async () => { throw new Error("unused"); },
      // The production transport refuses every non-public address, so only its socket is replaced.
      post: (input: { url: string; body: string; secretToken: string }) => new Promise((resolve, reject) => {
        if (input.url !== hook) { reject(new Error("unexpected_endpoint")); return; }
        const request = httpRequest(receiverUrl, { method: "POST", headers: { "content-type": "application/json", "x-telegram-bot-api-secret-token": input.secretToken } },
          response => { response.resume(); response.once("end", () => resolve({ status: response.statusCode })); });
        request.once("error", reject); request.end(input.body);
      }) });
    await run({ send: async event => {
      events.set(event.eventId, event);
      const before = [admits.length, drafts.length, receipts.length];
      const admitted = await pipeline.hint(event.roomId, event.eventId);
      const delivered = await worker.deliverOne();
      if (!delivered || admits.length !== before[0]! + 1 || drafts.length !== before[1]! + 1 || receipts.length !== before[2]! + 1) {
        throw new Error(`panel_context_seam_stage_skipped:${app.slug}`);
      }
      const { rows } = await db.query(`select d.exact_body,d.exact_body_sha256,d.state,x.public_update from atum_private.bot_api_admissions x
        join atum_private.bot_api_deliveries d on d.admission_id=x.id where x.app_id=$1 and x.event_ref=$2`, [app.appId, event.eventId]);
      if (rows.length !== 1) throw new Error(`panel_context_seam_delivery_missing:${app.slug}`);
      return { admitted, body: JSON.parse(admits.at(-1)!.toString("utf8")), draft: drafts.at(-1)!, receipt: receipts.at(-1)!, row: rows[0] };
    } });
  } finally {
    await queue.catch(() => undefined);
    await db.query("rollback");
    await Promise.all([close(shell), close(receiver)]);
    rmSync(directory, { recursive: true, force: true });
  }
}

const matrixEvent = (person: typeof PERSON, eventId: string, content: Json, timestamp = host.draft.timestamp as number): Json => ({
  roomId: person.room, eventId, sender: person.matrix, senderDevice: "PANELSEAM", originServerTs: timestamp * 1000, encrypted: true,
  type: "m.room.message", content, wireRelation: content["m.relates_to"] ?? null, verifiedDecryption: true, keyBinding: true, ownerSigned: true });
const publicContext = (content: Json) => { const { v: _v, app_id: _app, ...context } = content[CONTEXT_KEY]; return context; };

describe.sequential("panel context seam", () => {
  it.each(APPS.map(app => [app.slug, app] as const))("%s: Matrix content to the app's webhook bytes and back out", async (slug, app) => {
    vi.stubEnv("ATUM_APP_REGISTRY_MODE", "off");
    vi.stubEnv("ATUM_APP_REGISTRATIONS_JSON", undefined);
    vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", app.appId);
    const context = publicContext(app.content);
    try {
      await inTransaction(app, async seam => {
        const first = await seam.send(matrixEvent(PERSON, app.event, app.content));
        check(`${slug}:admitted`, first.admitted);
        same(`${slug}:host-body`, first.body.draft.panel_context, context);
        if (app.admit) same(`${slug}:host-fixture`, first.body, app.admit);
        same(`${slug}:sql-draft`, first.draft.panel_context, context);
        if (app.draft) same(`${slug}:sql-fixture`, first.draft, app.draft);

        const raw = first.receipt.body.toString("utf8");
        const update = JSON.parse(raw) as Json;
        same(`${slug}:webhook-context`, update.message.atum_panel_context, context);
        check(`${slug}:posted-bytes`, raw === first.row.exact_body && first.receipt.secret === "seam-secret");
        check(`${slug}:body-digest`, sha256(first.receipt.body) === first.row.exact_body_sha256);
        same(`${slug}:public-update`, update, first.row.public_update);
        check(`${slug}:accepted`, first.row.state === "accepted");
        check(`${slug}:private-chat`, update.message.chat.type === "private" && update.message.chat.id === update.message.from.id && update.message.from.is_bot === false);
        if (app.update) {
          const golden = pack(app.update);
          // Server-assigned numbers are the only part of the update that may differ.
          golden.update_id = update.update_id;
          golden.message.message_id = update.message.message_id;
          golden.message.chat.id = golden.message.from.id = update.message.from.id;
          same(`${slug}:webhook-fixture`, update, golden);
        }

        // A reply quotes the message, never its page; a reply without a page of its own has no key at all.
        const reply = await seam.send(matrixEvent(PERSON, `${app.event}-reply`,
          { msgtype: "m.text", body: "Còn gì nữa?", "m.relates_to": { "m.in_reply_to": { event_id: app.event } } }));
        const replied = JSON.parse(reply.receipt.body.toString("utf8")).message as Json;
        check(`${slug}:reply-scrub`, replied.reply_to_message?.message_id === update.message.message_id
          && !reply.receipt.body.includes("atum_panel_context"));

        // The same page from a different linked person: the app must refuse to use it as the first person's.
        const foreign = await seam.send(matrixEvent(OTHER, `${app.event}-other`, app.content));
        const foreignUpdate = JSON.parse(foreign.receipt.body.toString("utf8")) as Json;
        check(`${slug}:other-person`, foreignUpdate.message.from.id !== update.message.from.id);

        // Off at the operator: the client still sends the field and SQL never sees it.
        vi.stubEnv("BOT_API_PANEL_CONTEXT_APP_IDS", "");
        const off = await seam.send(matrixEvent(PERSON, `${app.event}-off`, app.content));
        same(`${slug}:disabled-request`, off.body.draft.panel_context, context);
        check(`${slug}:disabled`, !("panel_context" in off.draft) && !off.receipt.body.includes("atum_panel_context"));

        write(`apps/${slug}.webhook.json`, first.receipt.body);
        write(`apps/${slug}.wrong-owner.webhook.json`, foreign.receipt.body);
        if (slug === "andy") {
          write("host.admit.json", JSON.stringify(first.body));
          write("sql.draft.json", JSON.stringify(first.draft));
          write("webhook.update.json", first.receipt.body);
        }
      });
    } finally { vi.unstubAllEnvs(); }
    const left = await db.query("select 1 from atum_private.human_matrix_users where matrix_user=any($1)", [[PERSON.matrix, OTHER.matrix]]);
    check(`${slug}:rolled-back`, left.rowCount === 0);
    expect(stages.filter(stage => stage.startsWith(`${slug}:`)).length).toBeGreaterThan(0);
  });
});

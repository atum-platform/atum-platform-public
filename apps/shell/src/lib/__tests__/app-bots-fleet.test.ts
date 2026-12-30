// @vitest-environment node
// Plug-and-play slice 2, workstream A: the Shell side of the 0629 contract.
//  - the host catalog passes the declared policy keys through exactly as SQL returned them;
//  - both 0629 ingress refusals reach the host as 403 through the PRODUCTION handler
//    (handleAppBotsHost -> domainRpc -> mapRpcError), so the verified upload is deleted, while an
//    ambiguous failure stays 503 and keeps it;
//  - the host-only eligibility route answers from the same SQL predicate.
// The real-SQL block runs when ATUM_BOT_API_DB_E2E_URL names a database at 0629 (native harness).
import { createHash } from "node:crypto";
import { afterEach, expect, it, vi } from "vitest";
// @ts-ignore -- pg is present in the repository install; the declaration package is not.
import { Client } from "pg";

vi.mock("server-only", () => ({}));
const state = vi.hoisted(() => ({
  client: vi.fn(),
  objects: new Map<string, { bytes: Uint8Array; contentType: "image/jpeg" | "image/png" | "image/webp" }>(),
  deleted: [] as string[],
}));
vi.mock("../supabase/service", () => ({ createServiceRoleClient: state.client }));
vi.mock("../matrix-authority", async (original) => ({
  ...(await original<typeof import("../matrix-authority")>()),
  masAuthority: () => ({}),
}));
vi.mock("../bot-api/service", async (original) => ({
  ...(await original<typeof import("../bot-api/service")>()),
  defaultBotApiObjectStore: {
    upload: async (path: string, bytes: Uint8Array, contentType: "image/jpeg" | "image/png" | "image/webp") => {
      state.objects.set(path, { bytes, contentType });
    },
    delete: async (path: string) => { state.deleted.push(path); state.objects.delete(path); },
    download: async (path: string) => {
      const value = state.objects.get(path);
      if (!value) throw new Error(`missing object ${path}`);
      return { ...value, fileName: path.split("/").at(-1) ?? "photo" };
    },
    signUrl: async (path: string) => `https://storage.example.test/${path}?token=signed`,
    signUploadUrl: async (path: string) => `https://storage.example.test/upload/${path}?token=signed`,
  },
}));
import { botRpcError } from "../app-bots/errors";
import { hostBotCatalog } from "../app-bots/host";
import { handleAppBotsHost } from "../matrix-domain-server";

const RIVER = "62900000-0000-4000-8000-000000000010";
const HOST = "62900000-0000-4000-8000-0000000000f1";
const HOST_TOKEN = "r".repeat(43);
const PHOTO = Uint8Array.from([0xff, 0xd8, 0xff, 0xd9]);
const PHOTO_SHA = createHash("sha256").update(PHOTO).digest("hex");

afterEach(() => { vi.unstubAllEnvs(); vi.clearAllMocks(); state.objects.clear(); state.deleted.length = 0; });

function configured() {
  for (const [name, value] of Object.entries({ DOMAIN_ENABLED: "true", ISSUER: "https://mas.example/",
    NATIVE_CLIENT_ID: "native", INTROSPECTION_CLIENT_ID: "reader", INTROSPECTION_CLIENT_SECRET: "test-reader",
    OPERATOR_CLIENT_ID: "operator", OPERATOR_CLIENT_SECRET: "test-operator", ADMIN_BASE_URL: "https://admin.example/" })) {
    vi.stubEnv(`ATUM_MATRIX_${name}`, value);
  }
  vi.stubEnv("ATUM_APP_BOTS_ENABLED", "true");
}

type PostgrestResult = { data: unknown; error: { code?: string | undefined; message?: string | undefined;
  details?: string | null; hint?: string | null } | null };
/** A service client shaped like supabase-js: `schema("atum").rpc(name, args)` resolves {data,error}. */
function serviceClient(rpc: (name: string, args: Record<string, unknown>) => Promise<PostgrestResult>) {
  return { schema: (schema: string) => {
    expect(schema).toBe("atum");
    return { rpc: (name: string, args: Record<string, unknown>) => {
      const result = rpc(name, args);
      return Object.assign(result, { abortSignal: () => result });
    } };
  } };
}

const host = (slug: string, route: string[], body: unknown) => {
  const path = ["bots", slug, "bot-api", ...route];
  return handleAppBotsHost(new Request(`https://api.atumplatform.com/api/matrix/v1/app-bots/host/${path.join("/")}`, {
    method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${HOST_TOKEN}`, "x-atum-bot-host": HOST },
    body: JSON.stringify(body) }), path);
};

async function uploadPhoto(slug: string) {
  const response = await host(slug, ["ingress", "photo-upload"], { mime: "image/jpeg", size: PHOTO.byteLength, sha256: PHOTO_SHA });
  expect(response.status).toBe(200);
  const { object_ref: objectRef } = await response.json() as { object_ref: string };
  state.objects.set(objectRef, { bytes: PHOTO, contentType: "image/jpeg" });
  return objectRef;
}

const admitBody = (objectRef: string | null, sender: string, event: string) => ({
  room_ref: `!${event}:atum.test`, event_ref: `$${event}`, source_kind: "message", admitted_room_ref: `!${event}:atum.test`,
  draft: { sender_principal_ref: sender, timestamp: 1792994400, ...(objectRef
    ? { kind: "photo", caption: "photo" } : { kind: "text", text: "hello" }) },
  ...(objectRef ? { photo: [{ object_ref: objectRef, mime: "image/jpeg", width: 1, height: 1, size: PHOTO.byteLength, sha256: PHOTO_SHA }] } : {}),
});

it("the app-bot status table also answers both 0629 refusal names with 403, so neither path can drift", () => {
  for (const name of ["bot_disabled", "bot_api_sender_not_admitted"]) {
    expect(botRpcError({ code: "42501", message: name })).toMatchObject({ status: 403, code: name });
  }
  expect(botRpcError({ code: "42501", message: "permission denied" })).toMatchObject({ status: 503, code: "unavailable" });
});

it("passes the declared policy keys through as received, never defaulted", () => {
  const base = { slug: "moon", avatar: { url: "/specialists/moon-bot.png", sha256: "a".repeat(64) }, devices: [] };
  const [declared, older, damaged, unregistered] = hostBotCatalog({ profile: "atum.app-bots-host/1", bots: [
    { ...base, group_member: true, notice_code_set: "v1_named", transport_mode: "bot_api", bot_id: RIVER },
    { ...base },
    { ...base, group_member: "yes", notice_code_set: "andy", transport_mode: "legacy" },
    { ...base, group_member: false, notice_code_set: "generic", transport_mode: null, bot_id: null },
  ] }, "https://api.atumplatform.com").bots;
  expect(declared).toMatchObject({ group_member: true, notice_code_set: "v1_named", transport_mode: "bot_api", bot_id: RIVER });
  // Before 0629 (stage S0) both keys are absent and stay absent on the wire.
  const olderWire = JSON.parse(JSON.stringify(older));
  expect(olderWire).not.toHaveProperty("group_member");
  expect(olderWire).not.toHaveProperty("notice_code_set");
  expect(olderWire).not.toHaveProperty("transport_mode");
  // A damaged row reaches the runtime unchanged, so the runtime (not the Shell) refuses it.
  expect(damaged).toMatchObject({ group_member: "yes", notice_code_set: "andy", transport_mode: "legacy" });
  // The SQL null transport pair is kept as JSON null, never turned into "legacy".
  const unregisteredWire = JSON.parse(JSON.stringify(unregistered));
  expect(unregisteredWire).toMatchObject({ group_member: false, notice_code_set: "generic", transport_mode: null, bot_id: null });});

it("passes retrieval_enabled and guest_enabled through as received, so the runtime keeps its last valid policy", () => {
  const base = { slug: "moon", avatar: { url: "/specialists/moon-bot.png", sha256: "a".repeat(64) }, devices: [] };
  const [valid, missing, malformed] = hostBotCatalog({ profile: "atum.app-bots-host/1", bots: [
    { ...base, retrieval_enabled: true, guest_enabled: false },
    { ...base },
    { ...base, retrieval_enabled: "true", guest_enabled: 1 },
  ] }, "https://api.atumplatform.com").bots;
  expect(valid).toMatchObject({ retrieval_enabled: true, guest_enabled: false });
  // A missing flag stays absent on the wire; a malformed one reaches the runtime unchanged (never false).
  const missingWire = JSON.parse(JSON.stringify(missing));
  expect(missingWire).not.toHaveProperty("retrieval_enabled");
  expect(missingWire).not.toHaveProperty("guest_enabled");
  expect(malformed).toMatchObject({ retrieval_enabled: "true", guest_enabled: 1 });
});

it("production handler: both 0629 refusals are 403 and delete the verified upload; ambiguity stays 503", async () => {
  configured();
  let admission: PostgrestResult = { data: null, error: null };
  state.client.mockReturnValue(serviceClient(async (name) => {
    if (name === "app_bot_host_bots") return { data: { profile: "atum.app-bots-host/1", bots: [
      { slug: "river", app_id: RIVER, bot_id: RIVER, transport_mode: "bot_api" }] }, error: null };
    if (name === "bot_api_ingress_admit") return admission;
    throw new Error(`unexpected ${name}`);
  }));
  // Exactly what PostgREST returns for `raise exception '<name>' using errcode='42501'`.
  for (const refusal of ["bot_disabled", "bot_api_sender_not_admitted"]) {
    admission = { data: null, error: { code: "42501", message: refusal, details: null, hint: null } };
    const objectRef = await uploadPhoto("river");
    const response = await host("river", ["ingress", "admit"], admitBody(objectRef, "@unlisted:atum.test", refusal));
    expect(response.status, refusal).toBe(403);
    expect(state.deleted, refusal).toEqual([objectRef]);
    state.deleted.length = 0;
  }
  // Another 42501 (a grant failure), a transport failure and an unknown name all stay 503 and keep the object.
  for (const error of [{ code: "42501", message: "permission denied for function bot_api_ingress_admit" },
    { code: "", message: "TypeError: fetch failed" }, { code: "P0001", message: "something_new" },
    // Sol R1 finding 4: a refusal name in details or hint never makes an ambiguous failure definitive.
    { code: "42501", message: "permission denied for function bot_api_ingress_admit", details: null, hint: "bot_disabled" },
    { code: "42501", message: "permission denied", details: "bot_api_sender_not_admitted", hint: null },
    { code: "", message: "TypeError: fetch failed", details: "bot_api_sender_not_admitted", hint: "bot_disabled" },
    { code: "PGRST000", message: "connection lost", details: "bot_disabled", hint: null },
    { code: "P0001", message: "bot_disabled", details: null, hint: null }]) {
    admission = { data: null, error };
    const objectRef = await uploadPhoto("river");
    const response = await host("river", ["ingress", "admit"], admitBody(objectRef, "@listed:atum.test", "ambiguous"));
    expect(response.status, error.message).toBe(503);
    expect(state.deleted, error.message).toEqual([]);
    expect(state.objects.has(objectRef)).toBe(true);
  }
});

it("eligibility route: host-authenticated, read-only boolean, 503 before 0629", async () => {
  configured();
  let eligibility: PostgrestResult = { data: false, error: null };
  const calls: Array<[string, Record<string, unknown>]> = [];
  state.client.mockReturnValue(serviceClient(async (name, args) => {
    calls.push([name, args]);
    if (name === "app_bot_host_bots") return { data: { profile: "atum.app-bots-host/1", bots: [
      { slug: "river", app_id: RIVER, bot_id: RIVER, transport_mode: "bot_api" }] }, error: null };
    if (name === "bot_api_sender_eligible") return eligibility;
    throw new Error(`unexpected ${name}`);
  }));
  for (const value of [true, false]) {
    eligibility = { data: value, error: null };
    const response = await host("river", ["ingress", "eligibility"], { sender_principal_ref: "@someone:atum.test" });
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ eligible: value });
  }
  expect(calls.filter(([name]) => name === "bot_api_sender_eligible").at(-1)?.[1])
    .toEqual({ p_app: RIVER, p_sender_principal_ref: "@someone:atum.test" });
  // A non-boolean answer, and a Shell running ahead of 0629 (PostgREST: function not found), are 503.
  eligibility = { data: "true", error: null };
  expect((await host("river", ["ingress", "eligibility"], { sender_principal_ref: "@someone:atum.test" })).status).toBe(503);
  eligibility = { data: null, error: { code: "PGRST202", message: "Could not find the function atum.bot_api_sender_eligible" } };
  expect((await host("river", ["ingress", "eligibility"], { sender_principal_ref: "@someone:atum.test" })).status).toBe(503);
  for (const body of [{}, { sender_principal_ref: "" }, { sender_principal_ref: "@a:b", extra: 1 }]) {
    expect((await host("river", ["ingress", "eligibility"], body)).status).toBe(400);
  }
  const unauthenticated = await handleAppBotsHost(new Request(
    "https://api.atumplatform.com/api/matrix/v1/app-bots/host/bots/river/bot-api/ingress/eligibility",
    { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ sender_principal_ref: "@a:b" }) }),
  ["bots", "river", "bot-api", "ingress", "eligibility"]);
  expect(unauthenticated.status).toBe(401);
});

it.runIf(Boolean(process.env.ATUM_BOT_API_DB_E2E_URL))(
  "production handler over real SQL: 0629 raises become 403 and delete the upload; eligibility matches admission",
  async () => {
    configured();
    const database = new Client({ connectionString: process.env.ATUM_BOT_API_DB_E2E_URL });
    await database.connect();
    await database.query("begin");
    try {
      // One savepoint per RPC: like PostgREST, a raise undoes only that call.
      state.client.mockReturnValue(serviceClient(async (name, args) => {
        if (!/^[a-z_]+$/u.test(name)) throw new Error(`bad rpc ${name}`);
        const names = Object.keys(args);
        const sql = `select atum.${name}(${names.map((key, index) => `${key} => $${index + 1}`).join(",")}) as data`;
        const values = names.map(key => typeof args[key] === "object" && args[key] !== null ? JSON.stringify(args[key]) : args[key]);
        await database.query("savepoint rpc");
        try {
          const data = (await database.query(sql, values)).rows[0]?.data;
          await database.query("release savepoint rpc");
          return { data, error: null };
        } catch (error) {
          await database.query("rollback to savepoint rpc");
          const pg = error as { code?: string; message?: string; detail?: string; hint?: string };
          return { data: null, error: { code: pg.code, message: pg.message, details: pg.detail ?? null, hint: pg.hint ?? null } };
        }
      }));
      const setup = [
        "insert into atum.apps(id,slug,display_name,verification_tier,status) values($1,'river','River','unverified','disabled')",
        `insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
          conformance_evidence_digest,conformance_checked_at,approved_at)
          values($1,$1,'629.shell','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp())`,
        "update atum.apps set status='active',active_version_id=$1 where id=$1",
        "select atum.app_bot_enroll('shell e2e',$1,'/specialists/river-bot.png',repeat('d',64),1,'chat',false)",
        "select atum.app_bot_provision('shell e2e','river','https://mas.example/','SHELL629RIVER')",
        "select atum.bot_api_app_register($1)",
      ];
      for (const statement of setup) await database.query(statement, statement.includes("$1") ? [RIVER] : []);
      await database.query("select atum.app_bot_host_add('shell e2e',$1,$2)", [HOST, createHash("sha256").update(HOST_TOKEN).digest("hex")]);
      const listed = "62900000-0000-4000-8000-000000000021";
      const unlisted = "62900000-0000-4000-8000-000000000022";
      await database.query("insert into atum.principals(id,kind,state) values($1,'human','active'),($2,'human','active')", [listed, unlisted]);
      await database.query(`insert into atum.principal_identities(issuer,subject,principal)
        values('https://mas.example/','SHELL629L',$1),('https://mas.example/','SHELL629U',$2)`, [listed, unlisted]);
      await database.query(`insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user)
        values($1,'https://mas.example/','SHELL629L','@listed629:atum.test'),($2,'https://mas.example/','SHELL629U','@unlisted629:atum.test')`,
      [listed, unlisted]);

      // Provisioned bots start paused: a real `bot_disabled` raise.
      let objectRef = await uploadPhoto("river");
      let response = await host("river", ["ingress", "admit"], admitBody(objectRef, "@listed629:atum.test", "paused"));
      expect(response.status).toBe(403);
      expect(state.deleted).toEqual([objectRef]);
      state.deleted.length = 0;

      await database.query("select atum.app_bot_set_acceptance('shell e2e','river',array[$1::uuid])", [listed]);
      await database.query("select atum.app_bot_set_state('shell e2e','river','acceptance')");
      // A real `bot_api_sender_not_admitted` raise, for a photo and for text.
      objectRef = await uploadPhoto("river");
      response = await host("river", ["ingress", "admit"], admitBody(objectRef, "@unlisted629:atum.test", "unlisted-photo"));
      expect(response.status).toBe(403);
      expect(state.deleted).toEqual([objectRef]);
      state.deleted.length = 0;
      expect((await host("river", ["ingress", "admit"], admitBody(null, "@unlisted629:atum.test", "unlisted-text"))).status).toBe(403);
      // The named principal's photo is admitted and kept.
      objectRef = await uploadPhoto("river");
      response = await host("river", ["ingress", "admit"], admitBody(objectRef, "@listed629:atum.test", "listed-photo"));
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({ duplicate: false });
      expect(state.deleted).toEqual([]);
      expect((await database.query("select count(*)::int n from atum_private.bot_api_admissions where app_id=$1 and public_update is not null",
        [RIVER])).rows[0].n).toBe(1);

      // Eligibility answers from the same predicate as admission.
      const eligible = async (sender: string) => (await (await host("river", ["ingress", "eligibility"],
        { sender_principal_ref: sender })).json() as { eligible: boolean }).eligible;
      expect(await eligible("@listed629:atum.test")).toBe(true);
      expect(await eligible("@unlisted629:atum.test")).toBe(false);
      expect(await eligible("@ghost629:atum.test")).toBe(false);
      await database.query("select atum.app_bot_set_state('shell e2e','river','active')");
      expect(await eligible("@ghost629:atum.test")).toBe(true);
      await database.query("select atum.app_bot_set_state('shell e2e','river','paused')");
      expect(await eligible("@listed629:atum.test")).toBe(false);

      // The served host catalog carries the declared keys from real SQL, unchanged, on every row.
      vi.stubEnv("ATUM_APP_LAUNCH_ISSUER_ORIGIN", "https://atum.example");
      const catalog = await handleAppBotsHost(new Request("https://api.atumplatform.com/api/matrix/v1/app-bots/host/bots", {
        headers: { authorization: `Bearer ${HOST_TOKEN}`, "x-atum-bot-host": HOST } }), ["bots"]);
      expect(catalog.status).toBe(200);
      const bots = (await catalog.json() as { bots: Array<Record<string, unknown>> }).bots;
      expect(bots.find(bot => bot.slug === "river"))
        .toMatchObject({ group_member: false, notice_code_set: "generic", transport_mode: "bot_api", bot_id: RIVER });
      expect(bots.find(bot => bot.slug === "moon")).toMatchObject({ group_member: true, notice_code_set: "generic" });
      expect(bots.find(bot => bot.slug === "andy")).toMatchObject({ group_member: false, notice_code_set: "v1_named" });
      expect(bots.every(bot => typeof bot.group_member === "boolean" && "transport_mode" in bot)).toBe(true);
      expect(JSON.stringify(bots)).not.toMatch(/mas_user|session_id|SHELL629/u);
    } finally {
      await database.query("rollback");
      await database.end();
    }
  });

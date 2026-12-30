import { createHash } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AtumPanelContextSchema,
  BOT_API_MATRIX_PANEL_CONTEXT_KEY,
  BotApiHostIngressAdmitRequestSchema,
  BotApiHostIngressDraftSchema,
  BotApiIngressAdmitResponseSchema,
  BotApiIngressDraftSchema,
  BotApiMatrixPanelContextSchema,
} from "../src/bot-api.js";

const pack = new URL("../../../spec/bot-api/v1.7/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", pack), "utf8"));
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}.json`, pack), "utf8"));
const entries: { file: string; message: string; expect: string }[] = contract.fixtures;
/** What an app or a panel page can see. Matrix, host and SQL shapes never reach the public package. */
const PUBLIC = new Set(["guest_context", "webhook_update"]);

it("pins the pack, its base and the public copies byte for byte", () => {
  const files: string[] = contract.pack_files;
  const names = files.filter(file => file.startsWith("fixtures/")).map(file => file.slice("fixtures/".length));
  expect(readdirSync(new URL("fixtures/", pack)).sort()).toEqual(names);
  const copies = new URL("../../app-protocol/test/fixtures/bot-api-v1.7/", import.meta.url);
  const shared = entries.filter(entry => PUBLIC.has(entry.message)).map(entry => entry.file.slice("fixtures/".length)).sort();
  expect(readdirSync(copies).sort()).toEqual(shared);
  for (const name of shared) expect(readFileSync(new URL(name, copies))).toEqual(readFileSync(new URL(`fixtures/${name}`, pack)));
  // The bot host's private build has no spec directory, so it tests against its own copies.
  const host = new URL("../../../client/packages/cloud-controller/test/fixtures/bot-api-v1.7/", import.meta.url);
  expect(readdirSync(host).sort()).toEqual(["host.admit.json", "matrix.event.json"]);
  for (const name of readdirSync(host)) expect(readFileSync(new URL(name, host))).toEqual(readFileSync(new URL(`fixtures/${name}`, pack)));
  const hash = createHash("sha256");
  for (const file of files) {
    const bytes = readFileSync(new URL(file, pack));
    const pathSize = Buffer.alloc(4), byteSize = Buffer.alloc(8);
    pathSize.writeUInt32BE(Buffer.byteLength(file));
    byteSize.writeBigUInt64BE(BigInt(bytes.length));
    hash.update(pathSize).update(file).update(byteSize).update(bytes);
  }
  const pin = readFileSync(new URL("PINNED-SHA256", pack), "utf8").trim();
  expect(hash.digest("hex")).toBe(pin);
  const vectors = JSON.parse(readFileSync(new URL("../../app-protocol/vectors/panel-context-v1.json", import.meta.url), "utf8"));
  expect(vectors.spec_pins.bot_api).toEqual({ path: "spec/bot-api/v1.7", sha256: pin });
  expect(contract.base.sha256).toBe(readFileSync(new URL("../v1.6/PINNED-SHA256", pack), "utf8").trim());
});

describe("private shapes", () => {
  const read = (entry: { message: string }, value: any): boolean => {
    if (entry.message === "host_admit") return BotApiHostIngressAdmitRequestSchema.safeParse(value).success;
    if (entry.message === "sql_draft") return BotApiIngressDraftSchema.safeParse(value).success;
    const content = entry.message === "matrix_binding" ? value.content : value;
    const parsed = BotApiMatrixPanelContextSchema.safeParse(content[BOT_API_MATRIX_PANEL_CONTEXT_KEY]);
    return parsed.success && (entry.message !== "matrix_binding" || parsed.data.app_id === value.bot_app_id);
  };
  it.each(entries.filter(entry => !PUBLIC.has(entry.message)))("$file is $expect", entry => {
    const value = JSON.parse(readFileSync(new URL(entry.file, pack), "utf8"));
    expect(read(entry, value)).toBe(entry.expect === "accept");
  });
});

it("carries one context unchanged through the whole chain", () => {
  const guest = fixture("guest.context"), matrix = fixture("matrix.event")[BOT_API_MATRIX_PANEL_CONTEXT_KEY];
  const admit = fixture("host.admit"), sql = fixture("sql.draft"), update = fixture("webhook.update");
  const { v, app_id, ...context } = matrix;
  expect(v).toBe(1);
  expect(app_id).toMatch(/^[0-9a-f-]{36}$/u);
  expect({ path: context.path, entity: context.entity }).toEqual(guest.context);
  expect(admit.draft).toEqual(sql);
  expect(sql.panel_context).toEqual(context);
  expect(update.message.atum_panel_context).toEqual(context);
  expect(update.message.text).toBe(fixture("matrix.event").body);
  expect(AtumPanelContextSchema.parse(context)).toEqual(context);
});

it("accepts a context on text and photo drafts only, in both draft schemas", () => {
  const { text, kind: _kind, ...draft } = fixture("sql.draft");
  for (const schema of [BotApiIngressDraftSchema, BotApiHostIngressDraftSchema]) {
    expect(schema.safeParse({ ...draft, kind: "text", text }).success).toBe(true);
    expect(schema.safeParse({ ...draft, kind: "photo" }).success).toBe(true);
    expect(schema.safeParse({ ...draft, kind: "text", text, panel_context: undefined }).success).toBe(false);
    expect(schema.safeParse({ ...draft, kind: "start" }).success).toBe(false);
    const { panel_context: _context, ...start } = draft;
    expect(schema.safeParse({ ...start, kind: "start" }).success).toBe(true);
  }
  expect(BotApiHostIngressDraftSchema.safeParse({ ...draft, kind: "photo", photo: [] }).success).toBe(false);
});

it("keeps decoding a duplicate admission whose stored update has a context", () => {
  const admitted = { admission_id: "13800000-0000-4000-8000-000000000001", app_id: "00000000-0000-4000-8000-000000000003",
    bot_id: "00000000-0000-4000-8000-000000000003", mode: "bot_api", duplicate: true, update: fixture("webhook.update") };
  expect(BotApiIngressAdmitResponseSchema.parse(admitted).update).toEqual(admitted.update);
});

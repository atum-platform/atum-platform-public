import { createHash } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  ATUM_PANEL_CONTEXT_MAX_BYTES,
  AppPanelGuestContextMessageSchema,
  AtumPanelContextSchema,
  BotApiCapabilitiesResultSchema,
  BotApiReplyMessageSchema,
  BotApiUpdateSchema,
  parseAtumPanelContext,
} from "../src/index.js";

const read = (path: string) => readFileSync(new URL(path, import.meta.url));
const bytes = (value: unknown) => new TextEncoder().encode(JSON.stringify(value)).length;
const directory = new URL("./fixtures/bot-api-v1.7/", import.meta.url);
const vectorBytes = read("../vectors/panel-context-v1.json");
const vectors = JSON.parse(vectorBytes.toString("utf8"));

describe("frozen v1.7 fixtures", () => {
  it.each(readdirSync(directory))("%s is read as the pack declares", name => {
    const value = JSON.parse(readFileSync(new URL(name, directory), "utf8"));
    const schema = value.update_id === undefined ? AppPanelGuestContextMessageSchema : BotApiUpdateSchema;
    expect(schema.safeParse(value).success).toBe(!name.startsWith("reject-"));
  });
});

describe("panel-context-v1 vectors", () => {
  it("are the reviewed bytes", () => {
    expect(createHash("sha256").update(vectorBytes).digest("hex")).toBe("eba95bb7dc5dca77a8367276050f6e0fceed1ed8c13405e0bc4cb20c56e060a3");
  });
  it.each(vectors.guest as { name: string; valid: boolean; value: unknown }[])("guest: $name", ({ valid, value }) => {
    expect(AppPanelGuestContextMessageSchema.safeParse(value).success).toBe(valid);
  });
  it.each(vectors.update as { name: string; valid: boolean; value: any }[])("update: $name", ({ valid, value }) => {
    const parsed = BotApiUpdateSchema.safeParse(value);
    expect(parsed.success).toBe(valid);
    if (valid) expect(parsed.data).toEqual(value);
  });
  it("sit exactly on the size boundary", () => {
    for (const [list, measured] of [["guest", (v: any) => v], ["update", (v: any) => v.message.atum_panel_context]] as const) {
      const size = (name: string) => bytes(measured(vectors[list].find((entry: any) => entry.name === name).value));
      expect(size("exactly 512 bytes")).toBe(ATUM_PANEL_CONTEXT_MAX_BYTES);
      expect(size("513 bytes")).toBe(ATUM_PANEL_CONTEXT_MAX_BYTES + 1);
    }
  });
  it("name only shapes the public schema accepts in the route cases", () => {
    for (const entry of vectors.route_cases) expect(AtumPanelContextSchema.safeParse(entry.context).success, entry.name).toBe(true);
  });
  it("carry no Matrix, host or room vocabulary", () => {
    expect(vectorBytes.toString("utf8")).not.toMatch(/io\.atum|sender_principal|room_ref|event_ref|admitted/u);
  });
});

describe("parseAtumPanelContext", () => {
  const context = { surface: "panel", route_id: "market", path: "/atum/market/FPT", entity: { kind: "ticker", id: "FPT", label: "FPT" } };
  it("rebuilds a valid value and shares nothing with its input", () => {
    const parsed = parseAtumPanelContext(context)!;
    expect(parsed).toEqual(context);
    expect(parsed).not.toBe(context);
    expect(parsed.entity).not.toBe(context.entity);
  });
  it("rejects explicit undefined instead of silently losing fields in JSON", () => {
    const { entity, ...route } = context;
    expect(parseAtumPanelContext({ ...route, path: undefined })).toBeNull();
    expect(parseAtumPanelContext({ ...route, entity: undefined })).toBeNull();
    expect(parseAtumPanelContext({ ...route, entity: { ...entity, label: undefined } })).toBeNull();
    const update = vectors.update[0].value;
    expect(BotApiUpdateSchema.safeParse({ ...update, message: { ...update.message, atum_panel_context: undefined } }).success).toBe(false);
    const guest = vectors.guest[0].value;
    expect(AppPanelGuestContextMessageSchema.safeParse({ ...guest, context: { path: "/", entity: undefined } }).success).toBe(false);
  });
  it.each([undefined, null, "panel", 1, [], [context], { ...context, v: 1 }, { ...context, entity: null },
    { ...context, entity: { ...context.entity, label: "\ud800" } }, { ...context, path: undefined },
    { ...context, entity: { ...context.entity, label: "a\u200bb" } }])("drops %j whole", value => {
    expect(parseAtumPanelContext(value)).toBeNull();
  });
});

it("never lets a quoted reply carry a context", () => {
  const { message } = vectors.update.find((entry: any) => entry.name === "record in focus").value;
  expect(BotApiReplyMessageSchema.safeParse(message).success).toBe(false);
  const { atum_panel_context: _context, ...reply } = message;
  expect(BotApiReplyMessageSchema.safeParse(reply).success).toBe(true);
});

it("adds one feature name and leaves the spec levels alone", () => {
  const parse = (spec_level: string, features: string[]) => BotApiCapabilitiesResultSchema.safeParse({ spec_level, features }).success;
  expect(parse("atum.bot-api/1.3", ["rich", "chat_chips", "panel_context"])).toBe(true);
  expect(parse("atum.bot-api/1.1", ["panel_context"])).toBe(true);
  expect(parse("atum.bot-api/1.7", ["panel_context"])).toBe(false);
  expect(parse("atum.bot-api/1.3", ["panel-context"])).toBe(false);
});

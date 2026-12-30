import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  APP_MANAGE_NEGOTIATION_HEADER,
  APP_MANAGE_PROFILE,
  AppManageSchema,
  appManageSchemaForRoutes,
} from "../src/index.js";
import type { RemoteAppRoute } from "../src/app-manifest.js";

const root = new URL("../../../spec/app-manage/v1/", import.meta.url);
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}.json`, root), "utf8"));

const routes: RemoteAppRoute[] = [
  { id: "account", label: { vi: "Tài khoản", en: "Account" }, icon: "user-circle", path: "/account", placements: ["menu"], session: "required" },
  { id: "settings", label: { vi: "Cài đặt", en: "Settings" }, icon: "sliders-horizontal", path: "/settings", placements: ["menu"], session: "required" },
  { id: "help", label: { vi: "Trợ giúp", en: "Help" }, icon: "info", path: "/help", placements: ["menu"], session: "none" },
  { id: "chat", label: { vi: "Trò chuyện", en: "Chat" }, icon: "chat-circle", path: "/chat", placements: ["menu"], session: "required" },
  { id: "top-up", label: { vi: "Nạp", en: "Top up" }, icon: "plus", path: "/pricing", placements: ["composer"], session: "required" },
];

describe("atum.app-manage/1 contract", () => {
  it("exports the frozen profile and negotiation header constants", () => {
    expect(APP_MANAGE_PROFILE).toBe("atum.app-manage/1");
    expect(APP_MANAGE_NEGOTIATION_HEADER).toBe("Atum-App-Manage-Profile");
  });

  for (const name of [
    "valid",
    "unknown-route",
    "composer-only-route",
    "open-route",
    "duplicate-role",
    "session-free-route",
    "empty",
  ]) {
    it(`validates the ${name} fixture against declared routes`, () => {
      const data = fixture(name);
      const schemaValid = ["valid", "unknown-route", "composer-only-route", "open-route", "session-free-route"].includes(name);
      expect(AppManageSchema.safeParse(data).success).toBe(schemaValid);
      expect(appManageSchemaForRoutes(routes, "chat").safeParse(data).success).toBe(name === "valid");
    });
  }

  it("accepts either single role alone when menu-placed, session-required and not open", () => {
    expect(appManageSchemaForRoutes(routes, "chat").safeParse({
      profile: APP_MANAGE_PROFILE,
      account_route_id: "account",
    }).success).toBe(true);
    expect(appManageSchemaForRoutes(routes, "chat").safeParse({
      profile: APP_MANAGE_PROFILE,
      settings_route_id: "settings",
    }).success).toBe(true);
  });

  it("rejects unknown fields and wrong profiles", () => {
    expect(AppManageSchema.safeParse({ ...fixture("valid"), extra: "nope" }).success).toBe(false);
    expect(AppManageSchema.safeParse({ ...fixture("valid"), profile: "atum.app-manage/2" }).success).toBe(false);
  });
});

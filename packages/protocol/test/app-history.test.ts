import { describe, expect, it } from "vitest";

import {
  APP_HISTORY_PROFILE,
  AppHistoryProviderResponseSchema,
  AppHistoryResponseSchema,
  MatrixAppHistoryReadRequestSchema,
} from "../src/app-history.js";

const version = "13800000-0000-4000-8000-000000000011";
const entry = {
  id: "moon-message-1", revision: 1, occurred_at: "2026-10-12T01:02:03Z",
  role: "owner" as const, source_id: "web", text: "Earlier on Moon web",
};

describe("atum.app-history/1", () => {
  it("accepts one bounded provider page and its platform projection", () => {
    expect(AppHistoryProviderResponseSchema.parse({
      profile: "atum.app-history-provider/1", app_version_id: version,
      entries: [entry], next_cursor: null, has_more: false,
    }).entries).toHaveLength(1);
    expect(AppHistoryResponseSchema.parse({
      profile: APP_HISTORY_PROFILE,
      app: { id: "13800000-0000-4000-8000-000000000010", app_version_id: version },
      entries: [{ id: entry.id, revision: entry.revision, occurred_at: entry.occurred_at,
        role: entry.role, text: entry.text, source: { id: "web", label: { en: "Moon web", vi: "Moon web" } } }],
      next_cursor: null, has_more: false, freshness_ms: 0,
    }).profile).toBe(APP_HISTORY_PROFILE);
  });

  it("rejects duplicate entries, inconsistent cursors, and client-selected authority", () => {
    expect(AppHistoryProviderResponseSchema.safeParse({
      profile: "atum.app-history-provider/1", app_version_id: version,
      entries: [entry, entry], next_cursor: null, has_more: false,
    }).success).toBe(false);
    expect(AppHistoryProviderResponseSchema.safeParse({
      profile: "atum.app-history-provider/1", app_version_id: version,
      entries: [], next_cursor: "more", has_more: false,
    }).success).toBe(false);
    expect(MatrixAppHistoryReadRequestSchema.safeParse({
      app_version_id: version, cursor: null, limit: 20, subject_id: "attacker",
    }).success).toBe(false);
  });
});

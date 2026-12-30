// @vitest-environment node
import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import type { AppDescriptor } from "@atum/protocol";
import { applyAppRosterPolicy, readRosterPolicy, rosterPolicyKey, type RosterPolicyEntry } from "../roster-policy";

const principal = "13800000-0000-4000-8000-000000000001";
const APP_ID = "13800000-0000-4000-8000-000000000010";
const descriptor: AppDescriptor = {
  app: "river", app_id: APP_ID, app_version_id: "13800000-0000-4000-8000-000000000011",
  name: { en: "River", vi: "Dòng sông" }, subtitle: null, description: null, icon: null,
  accent: null, affiliation: "partner", verified: true, verification: "official", availability: "available",
  roster_default: false, roster_order: 1, supported_modes: [], matrix_room_context: null, bot: null,
  has_surface: true, has_history: false, link: { mode: "none", state: "never_linked" },
};

function service(result: unknown) {
  const rpc = vi.fn(async () => ({ data: result, error: null }));
  return { rpc, client: { schema: () => ({ rpc }) } as never };
}

describe("effective roster policy", () => {
  it("reads one owner-bound answer and overlays only presentation", async () => {
    const { rpc, client } = service({ audience: "internal", entries: [{ entry_kind: "app", entry_id: APP_ID,
      roster_default: true, roster_order: 7, roster_state: "coming_soon" }] });
    const read = await readRosterPolicy(client, principal);
    expect(read.status).toBe("ready");
    expect(rpc).toHaveBeenCalledWith("roster_policy_effective", { p_owner: principal });
    if (read.status !== "ready") throw new Error("unexpected");
    const applied = applyAppRosterPolicy(descriptor, read.policy);
    expect(applied).toMatchObject({ roster_default: true, roster_order: 7, roster_state: "coming_soon", availability: "available",
      verification: "official", link: { mode: "none", state: "never_linked" } });
    expect(read.policy.entries.get(rosterPolicyKey("app", APP_ID))?.roster_order).toBe(7);
    // A different entry kind never leaks onto an app row.
    const official: RosterPolicyEntry = { entry_kind: "official_account", entry_id: "founder",
      roster_default: true, roster_order: 0, roster_state: "available" };
    expect(applyAppRosterPolicy(descriptor, { audience: "public", entries: new Map([[rosterPolicyKey("official_account", "founder"), official]]) }))
      .toBe(descriptor);
  });

  it("is unavailable, never an empty policy, for an error or any drift", async () => {
    const failures: unknown[] = [
      null,
      {},
      { audience: "beta", entries: [] },
      { audience: "public", entries: [{ entry_kind: "app", entry_id: APP_ID, roster_default: true, roster_order: 0, roster_state: "hidden" }] },
      { audience: "public", entries: [{ entry_kind: "app", entry_id: APP_ID, roster_default: true, roster_order: 0, roster_state: "available", extra: 1 }] },
      { audience: "public", entries: [
        { entry_kind: "app", entry_id: APP_ID, roster_default: true, roster_order: 0, roster_state: "available" },
        { entry_kind: "app", entry_id: APP_ID, roster_default: false, roster_order: 1, roster_state: "available" },
      ] },
    ];
    for (const result of failures) {
      expect((await readRosterPolicy(service(result).client, principal)).status).toBe("unavailable");
    }
    const failing = { schema: () => ({ rpc: async () => ({ data: null, error: { message: "private failure" } }) }) } as never;
    expect((await readRosterPolicy(failing, principal)).status).toBe("unavailable");
  });

  it("leaves a descriptor without a policy row byte-identical", () => {
    const policy = { audience: "public" as const, entries: new Map() };
    expect(applyAppRosterPolicy(descriptor, policy)).toBe(descriptor);
    expect(applyAppRosterPolicy(descriptor, undefined)).toBe(descriptor);
  });
});

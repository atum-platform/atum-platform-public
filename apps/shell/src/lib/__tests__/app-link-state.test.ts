// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import {
  readAppConnectionState,
  readAppLinkState,
  readAppLinkStateWithAppAvailability,
  readOwnedAppParticipant,
} from "../app-link-state";

const userId = "44444444-4444-4444-8444-444444444444";
const appId = "00000000-0000-4000-8000-000000000002";

function service(result: { data: unknown; error: unknown }) {
  const rpc = vi.fn(async () => result);
  return {
    client: { schema: () => ({ rpc }) } as never,
    rpc,
  };
}

describe("readAppLinkState", () => {
  it.each(["never_linked", "linked", "unlinked"] as const)(
    "projects the authoritative %s state without authority details",
    async (state) => {
      const mock = service({
        data: {
          state,
          pairwise_subject: `ps_${"a".repeat(43)}`,
          installation_id: "55555555-5555-4555-8555-555555555555",
          link_epoch: 7,
        },
        error: null,
      });

      expect(await readAppLinkState(userId, mock.client, appId)).toEqual({ state });
      expect(mock.rpc).toHaveBeenCalledWith("app_link_state", {
        target_user_id: userId,
        target_app_id: appId,
      });
    },
  );

  it("keeps inactive membership distinct for the HTTP authority boundary", async () => {
    const mock = service({ data: { state: "unavailable", reason: "membership_inactive" }, error: null });
    expect(await readAppLinkState(userId, mock.client, appId)).toEqual({ error: "membership_inactive" });
  });

  it.each([
    { data: { state: "unavailable", reason: "identity_inconsistent" }, error: null },
    { data: { state: "linked" }, error: { message: "rpc failed" } },
    { data: { state: "future_state" }, error: null },
    { data: null, error: null },
  ])("fails closed for unavailable or malformed authority state", async (result) => {
    const mock = service(result);
    expect(await readAppLinkState(userId, mock.client, appId)).toEqual({ error: "link_state_unavailable" });
  });

  it("rejects malformed identifiers before the database call", async () => {
    const mock = service({ data: { state: "never_linked" }, error: null });
    expect(await readAppLinkState("not-a-user", mock.client, appId)).toEqual({ error: "link_state_unavailable" });
    expect(mock.rpc).not.toHaveBeenCalled();
  });

  it("distinguishes explicit app_inactive only in readAppLinkStateWithAppAvailability while keeping errors fail-closed", async () => {
    const inactiveApp = service({ data: { state: "unavailable", reason: "app_inactive" }, error: null });
    expect(await readAppLinkState(userId, inactiveApp.client, appId)).toEqual({ error: "link_state_unavailable" });
    expect(await readAppLinkStateWithAppAvailability(userId, inactiveApp.client, appId)).toEqual({ state: "app_inactive" });

    const inactiveMember = service({ data: { state: "unavailable", reason: "membership_inactive" }, error: null });
    expect(await readAppLinkStateWithAppAvailability(userId, inactiveMember.client, appId)).toEqual({
      error: "membership_inactive",
    });

    const inconsistent = service({ data: { state: "unavailable", reason: "identity_inconsistent" }, error: null });
    expect(await readAppLinkStateWithAppAvailability(userId, inconsistent.client, appId)).toEqual({
      error: "link_state_unavailable",
    });
  });
});

describe("readOwnedAppParticipant", () => {
  const ownInstallation = "55555555-5555-4555-8555-555555555555";
  const ref = { kind: "app" as const, id: appId, app_installation_id: ownInstallation };
  it("binds only the authenticated owner's existing settled relationship", async () => {
    const mock = service({ data: { state: "linked", installation_id: ownInstallation, link_epoch: 7, pairwise_subject: "private" }, error: null });
    expect(await readOwnedAppParticipant(userId, mock.client, appId, ref)).toEqual({ state: "linked", ref });
    expect(mock.rpc).toHaveBeenCalledWith("app_link_state", { target_user_id: userId, target_app_id: appId });
    expect(await readOwnedAppParticipant(userId, mock.client, appId, { ...ref, app_installation_id: "66666666-6666-4666-8666-666666666666" })).toEqual({ error: "participant_unavailable" });
  });
  it.each(["never_linked", "unlinked"])("does not create authority or downgrade an explicit reference for %s", async state => {
    const mock = service({ data: { state }, error: null });
    expect(await readOwnedAppParticipant(userId, mock.client, appId)).toEqual({ state, ref: null });
    expect(await readOwnedAppParticipant(userId, mock.client, appId, ref)).toEqual({ error: "participant_unavailable" });
  });
  it.each([
    { state: "linked", installation_id: ownInstallation, link_epoch: 0 },
    { state: "linked", installation_id: "not-a-uuid", link_epoch: 1 },
    { state: "unavailable", reason: "identity_inconsistent" },
  ])("refuses provisional or unreadable authority", async data => {
    expect(await readOwnedAppParticipant(userId, service({ data, error: null }).client, appId)).toEqual({ error: "link_state_unavailable" });
  });
});


describe("readAppConnectionState", () => {
  it.each(["ready", "pending", "unavailable"] as const)("projects linked %s without identity material", async readiness => {
    const mock = service({ data: {
      state: "linked", connection_required: true, available: true, readiness,
      installation_id: userId, pairwise_subject: "private", link_epoch: 9,
    }, error: null });
    expect(await readAppConnectionState(userId, mock.client, appId)).toEqual({
      state: "linked", connectionRequired: true, available: true, readiness,
    });
    expect(mock.rpc).toHaveBeenCalledWith("app_connection_state", { target_user_id: userId, target_app_id: appId });
  });
  it.each([
    { state: "linked", readiness: "not_linked" },
    { state: "never_linked", readiness: "ready" },
    { state: "unlinked", readiness: "pending" },
    { state: "linked", readiness: "future" },
    { state: "linked" },
  ])("refuses an inconsistent readiness projection", async data => {
    const mock = service({ data: { ...data, connection_required: true, available: true }, error: null });
    expect(await readAppConnectionState(userId, mock.client, appId)).toEqual({ error: "link_state_unavailable" });
  });
  it("never converts an authority failure into a usable or disconnected app", async () => {
    for (const data of [null, { state: "linked", readiness: "ready" }]) {
      expect(await readAppConnectionState(userId, service({ data, error: { message: "outage" } }).client, appId))
        .toEqual({ error: "link_state_unavailable" });
    }
  });
});

// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { readAppConnectionState } from "../app-link-state";
import { appSlug, disconnectAppAccount } from "../app-connections";

const userId = "44444444-4444-4444-8444-444444444444";
const appId = "00000000-0000-4000-8000-000000000002";

function service(result: { data: unknown; error: unknown }) {
  const rpc = vi.fn(async () => result);
  return {
    client: { schema: () => ({ rpc }) } as never,
    rpc,
  };
}

describe("app connection authority", () => {
  it("keeps syntax normalization separate from the Moon-only connection allowlist", () => {
    expect(appSlug(" Andy ")).toBe("andy");
    expect(appSlug("constructor")).toBe("constructor");
    expect(appSlug("../moon")).toBeNull();
  });

  it.each(["never_linked", "unlinked"] as const)(
    "projects the authoritative %s state without identity details",
    async (state) => {
      const mock = service({
        data: { state, pairwise_subject: `ps_${"a".repeat(43)}`, link_epoch: 4 },
        error: null,
      });
      expect(await disconnectAppAccount(userId, mock.client, appId)).toEqual({ state });
      expect(mock.rpc).toHaveBeenCalledWith("member_disconnect_app_account", {
        target_user_id: userId,
        target_app_id: appId,
      });
    },
  );

  it("rejects malformed identifiers before the database call", async () => {
    const mock = service({ data: { state: "unlinked" }, error: null });
    expect(await disconnectAppAccount("not-a-user", mock.client, appId)).toEqual({
      error: "link_state_unavailable",
    });
    expect(mock.rpc).not.toHaveBeenCalled();
  });

  it("keeps inactive membership distinct and hides every other result", async () => {
    const inactive = service({
      data: { state: "unavailable", reason: "membership_inactive" },
      error: null,
    });
    expect(await disconnectAppAccount(userId, inactive.client, appId)).toEqual({
      error: "membership_inactive",
    });

    const malformed = service({ data: { state: "linked" }, error: null });
    expect(await disconnectAppAccount(userId, malformed.client, appId)).toEqual({
      error: "link_state_unavailable",
    });
  });
});

it.each(["linked", "unlinked"] as const)("reads disabled member status as %s with launch unavailable", async state => {
  const rpc = vi.fn().mockResolvedValueOnce({ data: { state: "unavailable", reason: "app_inactive" } })
    .mockResolvedValueOnce({ data: [{ app_id: appId, state }] });
  expect(await readAppConnectionState(userId, { schema: () => ({ rpc }) } as never, appId))
    .toMatchObject({ state, available: false, readiness: state === "linked" ? "unavailable" : "not_linked" });
  expect(rpc).toHaveBeenLastCalledWith("app_owner_link_states", { target_user_id: userId, target_app_id: appId });
});

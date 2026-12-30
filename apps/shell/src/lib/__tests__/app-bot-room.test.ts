// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { appBotRoomVerifier, verifiedAppBotRoom, type SynapseRoomSnapshot } from "../app-bot-room.ts";
import type { MasAuthority } from "../matrix-authority.ts";

const roomId = "!acme:atumplatform.com";
const ownerUserId = "@owner:atumplatform.com";
const botUserId = "@app-acme:atumplatform.com";

function snapshot(botMembership: "join" | "invite" = "invite", joinRule: "invite" | "knock" = "invite"): SynapseRoomSnapshot {
  return {
    state: { state: [
      { type: "m.room.create", state_key: "", sender: ownerUserId, content: { room_version: "11" } },
      { type: "m.room.join_rules", state_key: "", sender: ownerUserId, content: { join_rule: joinRule } },
      { type: "m.room.member", state_key: ownerUserId, sender: ownerUserId, content: { membership: "join" } },
      { type: "m.room.member", state_key: botUserId, sender: ownerUserId, content: { membership: botMembership } },
    ] },
  };
}

describe("app-bot room verification", () => {
  it.each(["join", "invite"] as const)("accepts an unencrypted owner-created DM with the bot %s", membership => {
    expect(verifiedAppBotRoom(snapshot(membership), roomId, ownerUserId, botUserId)).toBe(true);
  });
  it("accepts the closed knock join rule", () => {
    expect(verifiedAppBotRoom(snapshot("invite", "knock"), roomId, ownerUserId, botUserId)).toBe(true);
  });

  it("rejects extra participants, encryption, spaces, tombstones, public joins, and a non-owner creator", () => {
    const valid = snapshot();
    const state = (valid.state as { state: unknown[] }).state;
    expect(verifiedAppBotRoom({ ...valid, state: { state: [...state,
      { type: "m.room.member", state_key: "@third:atumplatform.com", content: { membership: "join" } },
    ] } }, roomId, ownerUserId, botUserId)).toBe(false);
    expect(verifiedAppBotRoom({ ...valid, state: { state: [...state,
      { type: "m.room.encryption", state_key: "", content: { algorithm: "m.megolm.v1.aes-sha2" } },
    ] } }, roomId, ownerUserId, botUserId)).toBe(false);
    expect(verifiedAppBotRoom({ state: { state: state.map(event =>
      (event as { type?: string }).type === "m.room.create"
        ? { ...(event as object), content: { room_version: "11", type: "m.space" } } : event) } },
    roomId, ownerUserId, botUserId)).toBe(false);
    expect(verifiedAppBotRoom({ state: { state: [...state,
      { type: "m.room.tombstone", state_key: "", content: { replacement_room: "!next:atumplatform.com" } },
    ] } }, roomId, ownerUserId, botUserId)).toBe(false);
    expect(verifiedAppBotRoom({ state: { state: state.map(event =>
      (event as { type?: string }).type === "m.room.join_rules"
        ? { ...(event as object), content: { join_rule: "public" } } : event) } },
    roomId, ownerUserId, botUserId)).toBe(false);
    expect(verifiedAppBotRoom({ state: { state: state.map(event =>
      (event as { type?: string }).type === "m.room.create"
        ? { ...(event as object), sender: botUserId } : event) } },
    roomId, ownerUserId, botUserId)).toBe(false);
  });

  it("returns false for a failed point-in-time Synapse proof", async () => {
    const mas = {
      userMatrixId: vi.fn(async () => ownerUserId),
      synapseRoomState: vi.fn(async () => ({ state: [...(snapshot().state as { state: unknown[] }).state,
        { type: "m.room.encryption", state_key: "", content: { algorithm: "m.megolm.v1.aes-sha2" } }] })),
    } as Pick<MasAuthority, "userMatrixId" | "synapseRoomState"> as MasAuthority;
    const verify = appBotRoomVerifier(mas);
    await expect(verify({ issuer: "https://mas.atum.test/", subject: "MASOWNER", principal: "28700000-0000-4000-8000-000000000001" },
      roomId, botUserId)).resolves.toBe(false);
    expect(mas.synapseRoomState).toHaveBeenCalledWith(roomId);
  });
});

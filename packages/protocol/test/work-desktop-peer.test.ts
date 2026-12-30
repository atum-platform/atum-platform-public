import { describe, expect, it } from "vitest";
import {
  WORK_DESKTOP_PEER_ASSERTION_TYP, WORK_DESKTOP_PEER_LIMITS, WorkDesktopPeerRequestSchema,
  WorkDesktopPeerAssertionClaimsSchema, WorkDesktopPeerEntrySchema, isAllowedWorkDesktopPeerEndpoint,
} from "../src/work-desktop-peer.js";

const deviceServiceId = "06570000-0000-4000-8000-000000000001";
const targetDeviceServiceId = "06570000-0000-4000-8000-000000000002";
const host = {
  endpoint: "https://my-mac.atumplatform.com", environmentId: "06570000-0000-4000-8000-000000000003",
  expiresAtMs: 1_800_000_000_000, routeEpoch: 999_999_999,
};

describe("atum.work-desktop-peer/1", () => {
  it("pins the wire constants", () => {
    expect(WORK_DESKTOP_PEER_ASSERTION_TYP).toBe("atum-work-desktop-peer+jwt");
    expect(WORK_DESKTOP_PEER_LIMITS).toEqual({
      maxRouteEpoch: 999_999_999, maxHostTtlMs: 3_600_000, assertionTtlSeconds: 90,
      allowedEndpointSuffixes: [".atumplatform.com", ".trycloudflare.com"],
    });
  });

  it("accepts canonical subdomains without allowing URL normalization", () => {
    for (const endpoint of [host.endpoint, "https://a.b.trycloudflare.com", "https://1.atumplatform.com"]) {
      expect(isAllowedWorkDesktopPeerEndpoint(endpoint)).toBe(true);
    }
    for (const endpoint of [
      "https://atumplatform.com", "https://trycloudflare.com", "https://evilatumplatform.com",
      "https://a.atumplatform.com.evil", "http://a.atumplatform.com", "https://127.0.0.1", "https://[::1]",
      "https://user@a.atumplatform.com", "https://a.atumplatform.com:443", "https://a.atumplatform.com.",
      "https://a.atumplatform.com/", "https://a.atumplatform.com?q", "https://a.atumplatform.com#fragment",
      "https://A.atumplatform.com", "https://a..atumplatform.com", "https://-a.atumplatform.com",
      "https://a-.atumplatform.com", "https://a\n.atumplatform.com", "https://%61.atumplatform.com",
      "https://a\\b.atumplatform.com", "https://a_b.atumplatform.com", "https://.atumplatform.com",
      "https://" + "a".repeat(64) + ".atumplatform.com", "https://" + "a.".repeat(121) + "atumplatform.com",
    ]) expect(isAllowedWorkDesktopPeerEndpoint(endpoint), endpoint).toBe(false);
  });

  it("keeps the four commands disjoint and rejects client authority fields", () => {
    const set = { operation: "work_desktop_peer_host_set", deviceServiceId, ...host };
    for (const req of [set, { operation: "work_desktop_peer_host_clear", deviceServiceId },
      { operation: "work_desktop_peers_read", deviceServiceId },
      { operation: "work_desktop_peer_assertion_mint", deviceServiceId, targetDeviceServiceId }]) {
      expect(WorkDesktopPeerRequestSchema.parse(req)).toEqual(req);
      for (const extra of [{ enrollmentEpoch: 1 }, { ownerPrincipal: deviceServiceId }]) {
        expect(WorkDesktopPeerRequestSchema.safeParse({ ...req, ...extra }).success).toBe(false);
      }
    }
    for (const patch of [{ routeEpoch: 0 }, { routeEpoch: 1e9 }, { routeEpoch: 1.5 }, { environmentId: "bad" },
      { expiresAtMs: 2.5 }, { deviceServiceId: "bad" }]) {
      expect(WorkDesktopPeerRequestSchema.safeParse({ ...set, ...patch }).success).toBe(false);
    }
  });

  it("requires all route fields or none and derives reachability consistently", () => {
    const peer = { deviceServiceId, displayName: "Mac", enrollmentEpoch: 0, livenessState: "online",
      lastSeenAt: null, reachable: true, ...host };
    expect(WorkDesktopPeerEntrySchema.parse(peer)).toEqual(peer);
    for (const patch of [{ reachable: false }, { endpoint: null }, { livenessState: "sleeping" },
      { expiresAtMs: null }, { lastSeenAt: "yesterday" }]) {
      expect(WorkDesktopPeerEntrySchema.safeParse({ ...peer, ...patch }).success).toBe(false);
    }
  });

  it("binds the audience to a distinct target and fixes the lifetime", () => {
    const claims = { iss: "https://api.atumplatform.com", aud: "atum-work-desktop-peer:" + targetDeviceServiceId,
      sub: deviceServiceId, iat: 1, exp: 91, jti: deviceServiceId, caller: { id: deviceServiceId, epoch: 0 },
      target: { id: targetDeviceServiceId, epoch: 2, route: 1 }, env: host.environmentId };
    expect(WorkDesktopPeerAssertionClaimsSchema.parse(claims)).toEqual(claims);
    for (const patch of [{ aud: "atum-work-phone:" + targetDeviceServiceId }, { exp: 92 }, { iss: "http://api.test" },
      { caller: { id: targetDeviceServiceId, epoch: 1 } }, { phone: {} }]) {
      expect(WorkDesktopPeerAssertionClaimsSchema.safeParse({ ...claims, ...patch }).success).toBe(false);
    }
  });
});

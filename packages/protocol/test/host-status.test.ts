import { describe, expect, it } from "vitest";

import {
  AppIframeBridgeMessageSchema,
  HOST_STATUS_MAXIMUM_FRAME_BYTES,
  HostStatusMessageSchema,
  HostStatusSnapshotSchema,
  parseAppIframeBridgeMessage,
  parseHostStatusMessage,
  serializeHostStatusMessage,
} from "../src/index.js";

const query = {
  profile: "atum.host-status/1",
  message_id: "c3de0a4e-05f6-4c63-b2ab-75f840fc9774",
  direction: "web_to_native",
  type: "host.status.query",
  payload: {},
} as const;

const status = {
  profile: "atum.host-status/1",
  message_id: "a849c1d5-4ff5-45f3-a3f3-fc49dd7304cc",
  direction: "native_to_web",
  type: "host.status",
  payload: {
    request_id: query.message_id,
    pairing: "paired",
    availability: "offline",
    status_revision: "status_00000001",
  },
} as const;

describe("host status protocol", () => {
  it("serializes one canonical, byte-bounded representation", () => {
    const bytes = serializeHostStatusMessage(query);
    expect(bytes).toBe(
      '{"direction":"web_to_native","message_id":"c3de0a4e-05f6-4c63-b2ab-75f840fc9774","payload":{},"profile":"atum.host-status/1","type":"host.status.query"}',
    );
    expect(Buffer.byteLength(bytes)).toBeLessThanOrEqual(HOST_STATUS_MAXIMUM_FRAME_BYTES);
    expect(parseHostStatusMessage(bytes)).toEqual(query);
    expect(parseHostStatusMessage(serializeHostStatusMessage(status))).toEqual(status);
  });

  it("rejects noncanonical bytes and oversized frames before semantic use", () => {
    const canonical = serializeHostStatusMessage(query);
    expect(() => parseHostStatusMessage(JSON.stringify(query))).toThrow(/canonical/u);
    expect(() => parseHostStatusMessage(canonical.replace('"payload":{}', '"payload":{},"payload":{}')))
      .toThrow(/duplicate JSON key/u);
    expect(() => parseHostStatusMessage(`\uFEFF${canonical}`)).toThrow(/BOM/u);
    expect(() => parseHostStatusMessage(new Uint8Array(HOST_STATUS_MAXIMUM_FRAME_BYTES + 1)))
      .toThrow(/exceeds/u);
  });

  it("enforces exact UUID, opaque revision, and pairing/availability rules", () => {
    for (const revision of ["r".repeat(8), "r".repeat(256)]) {
      expect(HostStatusMessageSchema.safeParse({
        ...status,
        payload: { ...status.payload, status_revision: revision },
      }).success).toBe(true);
    }
    expect(HostStatusSnapshotSchema.safeParse({
      pairing: "unpaired", availability: "online", status_revision: "status_00000001",
    }).success).toBe(false);
    expect(HostStatusSnapshotSchema.safeParse({
      pairing: "revoked", availability: "online", status_revision: "status_00000001",
    }).success).toBe(false);

    const invalid = [
      { ...query, message_id: "00000000-0000-0000-0000-000000000000" },
      { ...query, message_id: "C3DE0A4E-05F6-4C63-B2AB-75F840FC9774" },
      { ...query, direction: "native_to_web" },
      { ...query, profile: "atum.host-fs/1" },
      { ...query, payload: { installation_id: query.message_id } },
      { ...status, payload: { ...status.payload, request_id: "00000000-0000-0000-0000-000000000000" } },
      { ...status, payload: { ...status.payload, status_revision: "short" } },
      { ...status, payload: { ...status.payload, status_revision: "r".repeat(257) } },
      { ...status, payload: { ...status.payload, status_revision: "/Users/minh" } },
      { ...status, payload: { ...status.payload, path: "/Users/minh" } },
      { ...status, payload: { ...status.payload, display_name: "Mac của Minh" } },
      { ...status, payload: { ...status.payload, recorded_at: "2026-08-10T00:00:00Z" } },
    ];
    for (const message of invalid) {
      expect(HostStatusMessageSchema.safeParse(message).success).toBe(false);
    }
  });

  it("keeps host status entirely outside the app iframe channel", () => {
    for (const message of [query, status, {
      ...status,
      type: "host.status.changed",
      payload: {
        pairing: "revoked", availability: "offline", status_revision: "status_00000002",
      },
    }]) {
      expect(AppIframeBridgeMessageSchema.safeParse(message).success).toBe(false);
      expect(() => parseAppIframeBridgeMessage(serializeHostStatusMessage(message as never))).toThrow();
    }
  });
});

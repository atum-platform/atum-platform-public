import { describe, expect, it } from "vitest";

import {
  AppIframeBridgeMessageSchema,
  HostFsEntrySchema,
  HostFsMessageSchema,
  canonicalJson,
  parseAppIframeBridgeMessage,
  parseHostFsMessage,
  serializeHostFsMessage,
  workspaceToolsForContext,
} from "../src/index.js";

const pairedHost = { pairing: "paired", availability: "online" } as const;

describe("HT-1 host-tool derivation", () => {
  it("derives local-files presence from pairing only, never app capabilities", () => {
    const arbitraryAppToolSets = [
      [],
      ["viewer"],
      ["files"],
      ["viewer", "files"],
      ["local_files"],
      ["viewer", "files", "local_files", "moon.filesystem.root"],
    ];

    for (const appTools of arbitraryAppToolSets) {
      expect(workspaceToolsForContext(appTools, pairedHost)).toContain("local_files");
      expect(workspaceToolsForContext(appTools, { pairing: "unpaired", availability: "offline" }))
        .not.toContain("local_files");
      expect(workspaceToolsForContext(appTools, { pairing: "revoked", availability: "offline" }))
        .not.toContain("local_files");
    }
  });

  it("does not confuse paired-offline with unpaired", () => {
    expect(workspaceToolsForContext([], { pairing: "paired", availability: "offline" }))
      .toEqual(["local_files"]);
  });
});

describe("HT-2 app/local-filesystem isolation", () => {
  const baseAppMessage = {
    profile: "atum.app-iframe/1",
    message_id: "8be4e79e-c998-4dda-a9a6-58dca8d23158",
    direction: "app_to_host",
    type: "app.ready",
    payload: { height: 480 },
  } as const;

  it("makes every local authority form unrepresentable in the closed app iframe union", () => {
    const forbidden = [
      { ...baseAppMessage, payload: { path: "/Users/minh/private.txt" } },
      { ...baseAppMessage, payload: { file_path: "C:\\Users\\Minh\\private.txt" } },
      { ...baseAppMessage, payload: { url: "file:///Users/minh/private.txt" } },
      { ...baseAppMessage, payload: { target: "../../private.txt" } },
      { ...baseAppMessage, payload: { handle: "h_Rml4dHVyZUhhbmRsZQ" } },
      { ...baseAppMessage, type: "host.fs.read", payload: {} },
      { ...baseAppMessage, type: "app.drag", payload: { data_transfer: "anything" } },
      { ...baseAppMessage, payload: { nested: [{ local_path: "~/Documents/private.txt" }] } },
      { ...baseAppMessage, payload: { height: 480, value: "[/Users/minh/private.txt]" } },
      { ...baseAppMessage, payload: { height: 480, value: "Open:/Users/minh/private.txt" } },
      { ...baseAppMessage, payload: { height: 480, value: "src=/Users/minh/private.txt" } },
      { ...baseAppMessage, payload: { height: 480, value: "<b>/Users/minh/private.txt</b>" } },
      { ...baseAppMessage, payload: { height: 480, value: "a,/Users/minh/private.txt" } },
      { ...baseAppMessage, payload: { height: 480, value: "%2FUsers%2Fminh%2Fprivate.txt" } },
      { ...baseAppMessage, payload: { height: 480, value: "／Users／minh／private.txt" } },
      { ...baseAppMessage, payload: { height: 480, segments: ["Users", "minh", "private.txt"] } },
    ];

    for (const message of forbidden) {
      expect(AppIframeBridgeMessageSchema.safeParse(message).success).toBe(false);
    }
  });

  it("keeps native/web local-FS messages strict, path-free, and byte-round-trippable", () => {
    const message = {
      profile: "atum.host-fs/1",
      message_id: "079f1744-473e-466c-89e6-ee49a9595c36",
      direction: "web_to_native",
      type: "host.fs.enumerate",
      payload: { parent_handle: null, cursor: null },
    } as const;
    const bytes = serializeHostFsMessage(message);

    expect(parseHostFsMessage(bytes)).toEqual(message);
    expect(HostFsMessageSchema.safeParse({
      ...message,
      payload: { parent_handle: "/Users/minh", cursor: null },
    }).success).toBe(false);
    expect(HostFsMessageSchema.safeParse({
      profile: "atum.host-fs/1",
      message_id: "8def0ce4-478d-4745-b215-e7413608e40d",
      direction: "native_to_web",
      type: "host.fs.changed",
      payload: {
        subscription_id: "sub_00000001",
        revision: "rev_00000003",
        change: "removed",
        entry: {
          handle: "h_RmlsZUhhbmRsZTAx",
          parent_handle: null,
          name: "private.txt",
          kind: "file",
          size_bytes: 1,
          modified_at: "2026-08-08T12:01:00Z",
          readable: true,
        },
        removed_handle: "h_RmlsZUhhbmRsZTAx",
      },
    }).success).toBe(false);
    expect(bytes).not.toContain("/Users/");
  });
});

describe("canonical host-FS frames", () => {
  const enumerate = {
    profile: "atum.host-fs/1",
    message_id: "079f1744-473e-466c-89e6-ee49a9595c36",
    direction: "web_to_native",
    type: "host.fs.enumerate",
    payload: { parent_handle: null, cursor: null },
  } as const;

  it("sorts keys, normalizes strings to NFC, and emits integer-only JSON", () => {
    expect(canonicalJson({ z: "a\u0301", a: 100 })).toBe('{"a":100,"z":"á"}');
    expect(() => canonicalJson({ value: "\ud800" })).toThrow(/Unicode scalar/u);
    expect(serializeHostFsMessage(enumerate)).toBe(
      '{"direction":"web_to_native","message_id":"079f1744-473e-466c-89e6-ee49a9595c36","payload":{"cursor":null,"parent_handle":null},"profile":"atum.host-fs/1","type":"host.fs.enumerate"}',
    );
  });

  it("rejects duplicate keys, BOMs, alternate ordering/whitespace, and numeric aliases", () => {
    const canonical = serializeHostFsMessage(enumerate);
    const duplicate = canonical.replace('"cursor":null', '"cursor":null,"cursor":"/Users/minh/private.txt"');
    expect(() => parseHostFsMessage(duplicate)).toThrow(/duplicate JSON key/u);
    expect(() => parseHostFsMessage(`\uFEFF${canonical}`)).toThrow(/BOM/u);
    expect(() => parseHostFsMessage(Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), Buffer.from(canonical)]))).toThrow();
    expect(() => parseHostFsMessage(JSON.stringify(enumerate))).toThrow(/not canonical/u);

    const read = canonicalJson({
      profile: "atum.host-fs/1", message_id: "f6744736-2dfd-42f0-bc01-45bfc7e4bbf8",
      direction: "web_to_native", type: "host.fs.read",
      payload: { file_handle: "h_RmlsZUhhbmRsZTAx", offset_bytes: 0, length_bytes: 100 },
    });
    expect(() => parseHostFsMessage(read.replace('"length_bytes":100', '"length_bytes":1E2')))
      .toThrow(/canonical decimal integers/u);
  });

  it("applies the token and lowercase non-nil UUID rules to every field", () => {
    const invalidMessages = [
      { ...enumerate, payload: { parent_handle: null, cursor: "/Users/minh/private.txt" } },
      { ...enumerate, message_id: "079F1744-473E-466C-89E6-EE49A9595C36" },
      { ...enumerate, message_id: "00000000-0000-0000-0000-000000000000" },
      { profile: "atum.host-fs/1", message_id: enumerate.message_id, direction: "native_to_web", type: "host.fs.watching", payload: { request_id: enumerate.message_id, subscription_id: "sub_00000001", revision: "/Users/minh/private.txt" } },
      { profile: "atum.host-fs/1", message_id: enumerate.message_id, direction: "native_to_web", type: "host.fs.watching", payload: { request_id: "079F1744-473E-466C-89E6-EE49A9595C36", subscription_id: "sub_00000001", revision: "rev_00000001" } },
      { profile: "atum.host-fs/1", message_id: enumerate.message_id, direction: "native_to_web", type: "host.fs.watching", payload: { request_id: enumerate.message_id, subscription_id: "/Users/minh", revision: "rev_00000001" } },
      { profile: "atum.host-fs/1", message_id: enumerate.message_id, direction: "web_to_native", type: "host.fs.watch", payload: { root_handle: null, since_revision: "/Users/minh" } },
      { profile: "atum.host-fs/1", message_id: enumerate.message_id, direction: "native_to_web", type: "host.fs.selected", payload: { request_id: enumerate.message_id, selection_ref: "/Users/minh", entries: [] } },
      { profile: "atum.host-fs/1", message_id: enumerate.message_id, direction: "native_to_web", type: "host.fs.enumerated", payload: { request_id: enumerate.message_id, parent_handle: null, revision: "rev_00000001", entries: [], next_cursor: "/Users/minh" } },
    ];
    for (const value of invalidMessages) expect(HostFsMessageSchema.safeParse(value).success).toBe(false);
  });

  it("counts entry names in Unicode scalar values for NFC, NFD, and astral text", () => {
    const entry = {
      handle: "h_RmlsZUhhbmRsZTAx", parent_handle: null, kind: "file", size_bytes: 0,
      modified_at: "2026-08-08T12:01:00Z", readable: true,
    } as const;
    const forms = ["á", "a\u0301", "😀"];
    for (const unit of forms) {
      const scalars = [...unit];
      const name255 = Array.from({ length: Math.floor(255 / scalars.length) }, () => unit).join("")
        + scalars.slice(0, 255 % scalars.length).join("");
      const name256 = `${name255}${scalars[0]}`;
      expect([...name255]).toHaveLength(255);
      expect([...name256]).toHaveLength(256);
      expect(HostFsEntrySchema.safeParse({ ...entry, name: name255 }).success).toBe(true);
      expect(HostFsEntrySchema.safeParse({ ...entry, name: name256 }).success).toBe(false);
    }
  });

  it("rejects weak native field interpretations", () => {
    const baseEntry = {
      handle: "h_RmlsZUhhbmRsZTAx", parent_handle: null, name: "file.txt", kind: "file",
      size_bytes: 1, modified_at: "2026-08-08T12:01:00Z", readable: true,
    } as const;
    expect(HostFsEntrySchema.safeParse({ ...baseEntry, size_bytes: true }).success).toBe(false);
    expect(HostFsEntrySchema.safeParse({ ...baseEntry, modified_at: "not-a-time" }).success).toBe(false);
    expect(HostFsEntrySchema.safeParse({ ...baseEntry, readable: 1 }).success).toBe(false);
    const content = {
      profile: "atum.host-fs/1", message_id: enumerate.message_id, direction: "native_to_web",
      type: "host.fs.content", payload: { request_id: enumerate.message_id, file_handle: baseEntry.handle,
        offset_bytes: 0, content_base64: "YQ==", eof: true, revision: "rev_00000001", mime_type: "text/plain" },
    } as const;
    expect(HostFsMessageSchema.safeParse({ ...content, payload: { ...content.payload, offset_bytes: 1.5 } }).success).toBe(false);
    expect(HostFsMessageSchema.safeParse({ ...content, payload: { ...content.payload, content_base64: "***" } }).success).toBe(false);
    expect(HostFsMessageSchema.safeParse({ ...content, payload: { ...content.payload, eof: 1 } }).success).toBe(false);
    const error = { profile: "atum.host-fs/1", message_id: enumerate.message_id, direction: "native_to_web", type: "host.fs.error", payload: { request_id: enumerate.message_id, code: "invented", retryable: true } };
    expect(HostFsMessageSchema.safeParse(error).success).toBe(false);
  });

  it("uses closed app schemas in both directions", () => {
    const appearance = canonicalJson({ profile: "atum.app-iframe/1", message_id: "8be4e79e-c998-4dda-a9a6-58dca8d23158", direction: "host_to_app", type: "host.appearance", payload: { theme: "dark", locale: "vi" } });
    expect(parseAppIframeBridgeMessage(appearance).type).toBe("host.appearance");
    expect(AppIframeBridgeMessageSchema.safeParse({ profile: "atum.app-iframe/1", message_id: "8be4e79e-c998-4dda-a9a6-58dca8d23158", direction: "app_to_host", type: "app.ready", payload: { height: 480, text: "/Users/minh" } }).success).toBe(false);
  });
});

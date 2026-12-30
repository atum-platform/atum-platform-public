import { randomBytes } from "node:crypto";
import { describe, expect, it, vi } from "vitest";
import {
  AGENT_HOME_ARCHIVE_UPLOAD_TTL_SECONDS,
  AGENT_HOME_SEALING_ROOT_VERSION,
  agentHomeArchive,
  agentHomeSealKeyId,
  deriveAgentHomeSealKey,
} from "../agent-home-archive.ts";

vi.mock("server-only", () => ({}));

const owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const agent = "11111111-1111-4111-8111-111111111111";
const home = "99999999-9999-4999-8999-999999999999";
const device = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const checkpoint = "66666666-6666-4666-8666-666666666666";
const token = "77777777-7777-4777-8777-777777777777";
const path = `agent-home/v2.1/${owner}/${agent}/${home}/generations/2/${checkpoint}.${token}.sealed`;
const expiresAt = Date.now() + AGENT_HOME_ARCHIVE_UPLOAD_TTL_SECONDS * 1000;

function versionedRoot() {
  return Buffer.concat([Buffer.from([AGENT_HOME_SEALING_ROOT_VERSION]), randomBytes(32)]);
}

describe("agent-home checkpoint archive", () => {
  it("derives versioned owner/home-scoped keys and tuple-derived key IDs", () => {
    const root = versionedRoot();
    const first = deriveAgentHomeSealKey(root, owner, agent, home);
    const same = deriveAgentHomeSealKey(root, owner, agent, home);
    const otherHome = deriveAgentHomeSealKey(root, owner, agent, "88888888-8888-4888-8888-888888888888");
    expect(first).toEqual(same);
    expect(first).toHaveLength(32);
    expect(otherHome).not.toEqual(first);
    expect(agentHomeSealKeyId(1, owner, agent, home)).toHaveLength(43);
    expect(agentHomeSealKeyId(1, owner, agent, home)).not.toEqual(agentHomeSealKeyId(
      1, owner, agent, "88888888-8888-4888-8888-888888888888",
    ));
  });

  it("mints a direct signed TUS upload and finalizes only after exact Storage metadata", async () => {
    const digest = "a".repeat(64);
    const calls: Array<[string, Record<string, unknown>]> = [];
    const createSignedUploadUrl = vi.fn(async () => ({
      data: { signedUrl: `https://project.supabase.co/storage/v1/object/upload/sign/${path}?token=signed`,
        token: "signed-storage-token", path }, error: null,
    }));
    const info = vi.fn(async () => ({ data: { size: 12_345 }, error: null }));
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      calls.push([name, args]);
      if (name === "agent_home_checkpoint_archive_upload_begin" || name === "agent_home_checkpoint_archive_upload_check") {
        return { outcome: "upload", homeId: home, checkpointId: checkpoint, generation: 2,
          bucket: "atum-messaging-v1", path, uploadToken: token, uploadExpiresAt: expiresAt, rootVersion: 1 };
      }
      if (name === "agent_home_checkpoint_archive_upload_complete") {
        return { outcome: "stored", bytes: 12_345, sha256: digest, rootVersion: 1 };
      }
      throw new Error(`unexpected rpc ${name}`);
    });
    const bucket = { createSignedUploadUrl, info, createSignedUrl: vi.fn() };
    const archive = agentHomeArchive({ rpc, createClient: () => ({ storage: { from: () => bucket } }) as never });

    const begun = await archive.begin(owner, agent, device, 2, { checkpointId: checkpoint, byteSize: 12_345 });
    expect(begun).toMatchObject({ outcome: "upload", checkpointId: checkpoint, generation: 2, rootVersion: 1,
      upload: { protocol: "tus", endpoint: "https://project.storage.supabase.co/storage/v1/upload/resumable/sign",
        bucket: "atum-messaging-v1", path, attemptId: token, expiresAt, chunkBytes: 6 * 1024 * 1024,
        headers: { "x-signature": "signed-storage-token", "x-upsert": "false" } } });
    expect(createSignedUploadUrl).toHaveBeenCalledWith(path, { upsert: false });

    await expect(archive.finalize(owner, agent, device, 2, {
      checkpointId: checkpoint, uploadToken: token, byteSize: 12_345, archiveSha256: digest,
    })).resolves.toEqual({ outcome: "stored", bytes: 12_345, sha256: digest, rootVersion: 1 });
    expect(info).toHaveBeenCalledWith(path);
    expect(calls.at(-1)).toEqual(["agent_home_checkpoint_archive_upload_complete", {
      p_owner: owner, p_agent: agent, p_device_service: device, p_generation: 2,
      p_checkpoint: checkpoint, p_upload_token: token, p_byte_size: 12_345, p_archive_sha256: digest,
    }]);
  });

  it("refuses finalize until Storage reports the exact declared byte count", async () => {
    const rpc = vi.fn(async () => ({ outcome: "upload", homeId: home, checkpointId: checkpoint, generation: 2,
      bucket: "atum-messaging-v1", path, uploadToken: token, uploadExpiresAt: expiresAt, rootVersion: 1 }));
    const archive = agentHomeArchive({ rpc, createClient: () => ({ storage: { from: () => ({
      info: async () => ({ data: { size: 11 }, error: null }),
    }) } }) as never });
    await expect(archive.finalize(owner, agent, device, 2, {
      checkpointId: checkpoint, uploadToken: token, byteSize: 12, archiveSha256: "b".repeat(64),
    })).rejects.toMatchObject({ status: 409, reason: "agent_home_archive_size_mismatch", retryAfterSeconds: 2 });
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it("uses the disjoint checkpoint RPCs for a steady-state cloud archive", async () => {
    const digest = "c".repeat(64);
    const rpc = vi.fn(async (name: string) => {
      if (name === "agent_home_cloud_checkpoint_archive_upload_begin"
        || name === "agent_home_cloud_checkpoint_archive_upload_check") {
        return { outcome: "upload", homeId: home, checkpointId: checkpoint, generation: 2,
          bucket: "atum-messaging-v1", path, uploadToken: token, uploadExpiresAt: expiresAt, rootVersion: 1 };
      }
      if (name === "agent_home_cloud_checkpoint_archive_upload_complete") {
        return { outcome: "stored", bytes: 12_345, sha256: digest, rootVersion: 1 };
      }
      throw new Error(name);
    });
    const bucket = { createSignedUploadUrl: async () => ({ data: {
      signedUrl: `https://project.supabase.co/storage/v1/object/upload/sign/${path}?token=signed`,
      token: "signed-storage-token", path }, error: null }),
    info: async () => ({ data: { size: 12_345 }, error: null }), createSignedUrl: vi.fn() };
    const archive = agentHomeArchive({ rpc, createClient: () => ({ storage: { from: () => bucket } }) as never });

    await expect(archive.cloudCheckpointBegin(owner, agent, checkpoint, 2, 12_345))
      .resolves.toMatchObject({ outcome: "upload", checkpointId: checkpoint, generation: 2 });
    await expect(archive.cloudCheckpointFinalize(owner, agent, checkpoint, 2, {
      uploadToken: token, byteSize: 12_345, archiveSha256: digest,
    })).resolves.toEqual({ outcome: "stored", bytes: 12_345, sha256: digest, rootVersion: 1 });
    expect(rpc).toHaveBeenCalledWith("agent_home_cloud_checkpoint_archive_upload_complete", {
      p_owner: owner, p_agent: agent, p_checkpoint: checkpoint, p_generation: 2,
      p_upload_token: token, p_byte_size: 12_345, p_archive_sha256: digest,
    });
  });

  it("returns a short-lived signed download URL instead of proxying ciphertext", async () => {
    const signedUrl = `https://project.supabase.co/storage/v1/object/sign/${path}?token=download`;
    const createSignedUrl = vi.fn(async () => ({ data: { signedUrl }, error: null }));
    const archive = agentHomeArchive({
      rpc: async () => ({ homeId: home, checkpointId: checkpoint, generation: 2,
        bucket: "atum-messaging-v1", path, bytes: 12_345, sha256: "a".repeat(64),
        manifestSha256: "d".repeat(64), rootVersion: 1 }),
      createClient: () => ({ storage: { from: () => ({ createSignedUrl }) } }) as never,
    });
    const before = Date.now();
    await expect(archive.download(owner, agent, device, 2)).resolves.toMatchObject({
      url: signedUrl, bytes: 12_345, sha256: "a".repeat(64), manifestSha256: "d".repeat(64), rootVersion: 1,
    });
    const result = await archive.download(owner, agent, device, 2);
    expect(result.expiresAt).toBeGreaterThanOrEqual(before + 90_000);
    expect(createSignedUrl).toHaveBeenCalledWith(path, 90, { download: true });
  });

  it("returns the exact key version and tuple-derived key ID", async () => {
    const root = versionedRoot();
    const archive = agentHomeArchive({ rpc: async () => null,
      sealingRoot: () => root.toString("base64url"), createClient: () => null });
    const result = await archive.key(owner, agent, home);
    expect(result).toEqual({ v: 1, rootVersion: 1, homeId: home,
      keyId: agentHomeSealKeyId(1, owner, agent, home), key: result.key });
    expect(Buffer.from(result.key, "base64url")).toHaveLength(32);
  });
});

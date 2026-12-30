// @vitest-environment node
import { readFileSync } from "node:fs";
import { describe, expect, it, vi } from "vitest";
import { fakeService, memoryStore, sha256 } from "./test-support";

vi.mock("server-only", () => ({}));

const { APP_SUBMISSION_CLEANUP_SCHEDULE_UTC, runAppSubmissionCleanup } = await import("./cleanup");
const { APP_SUBMISSION_QUARANTINE_BUCKET, quarantineKey, supabaseQuarantineStore, storeVerifiedObject, QuarantineConflict } = await import("./quarantine");
const { buildAppReviewRecord } = await import("./review-record");

const ID = "5d0c1f0e-7a3b-4c2d-9e1f-0a1b2c3d4e5f";
const key = (n: number) => `${ID}/${sha256(String(n))}`;

describe("quarantine cleanup (audit retention)", () => {
  it("deletes exactly the listed objects, in chunks, and keeps every row", async () => {
    const keys = Array.from({ length: 250 }, (_, n) => key(n));
    const fake = fakeService({ app_submission_cleanup: () => ({ expired: 2, missing: 1, failure_windows_deleted: 3, delete: keys }) });
    const memory = memoryStore();
    for (const name of [...keys, `${ID}/rendition/icon.png`]) memory.objects.set(name, new Uint8Array([1]));
    const result = await runAppSubmissionCleanup(fake.client, { store: memory.store, now: new Date("2026-12-15T00:00:00.000Z") });
    expect(result).toEqual({ expired: 2, missing: 1, failure_windows_deleted: 3, deleted_objects: 250 });
    expect(memory.removed).toEqual(keys);
    expect([...memory.objects.keys()]).toEqual([`${ID}/rendition/icon.png`]);
    expect(fake.calls[0]).toEqual({ name: "app_submission_cleanup", args: { p_now: "2026-12-15T00:00:00.000Z", p_limit: 1000 } });
    expect(fake.names()).toEqual(["app_submission_cleanup"]);
  });

  it("deletes nothing when the database lists a key outside the quarantine shape", async () => {
    const fake = fakeService({ app_submission_cleanup: () => ({ expired: 0, missing: 0, failure_windows_deleted: 0, delete: [key(1), "look-assets/abc"] }) });
    const memory = memoryStore();
    await expect(runAppSubmissionCleanup(fake.client, { store: memory.store })).rejects.toThrow();
    expect(memory.removed).toEqual([]);
  });

  it("runs hourly from Vercel cron", () => {
    const config = JSON.parse(readFileSync(new URL("../../../vercel.json", import.meta.url), "utf8")) as { crons: Array<{ path: string; schedule: string }> };
    expect(config.crons).toContainEqual({ path: "/api/cron/app-submission-cleanup", schedule: APP_SUBMISSION_CLEANUP_SCHEDULE_UTC });
  });
});

describe("Supabase quarantine adapter", () => {
  function storage(result: { error: unknown }) {
    const upload = vi.fn(async (_path: string, body: ReadableStream<Uint8Array>, _options: Record<string, unknown>) => {
      await new Response(body).arrayBuffer().catch(() => undefined);
      return { data: result.error ? null : {}, error: result.error };
    });
    const remove = vi.fn(async () => ({ data: [], error: null }));
    const download = vi.fn(async () => ({ data: null, error: { statusCode: "404", message: "not found" } }));
    const from = vi.fn(() => ({ upload, remove, download }));
    return { client: { storage: { from } }, upload, remove, from };
  }

  it("streams into the private bucket without overwriting", async () => {
    const fake = storage({ error: null });
    const body = new Response("abc").body!;
    await storeVerifiedObject(supabaseQuarantineStore(fake.client as never), key(1), body, { sha256: sha256("abc"), bytes: 3, limit: 3 });
    expect(fake.from).toHaveBeenCalledWith(APP_SUBMISSION_QUARANTINE_BUCKET);
    expect(fake.upload.mock.calls[0]![0]).toBe(key(1));
    expect(fake.upload.mock.calls[0]![2]).toEqual({ upsert: false, contentType: "application/octet-stream", duplex: "half" });
  });

  it("reports an existing key as a conflict", async () => {
    const fake = storage({ error: { statusCode: "409", message: "The resource already exists" } });
    await expect(supabaseQuarantineStore(fake.client as never).put(key(1), new Response("abc").body!)).rejects.toBeInstanceOf(QuarantineConflict);
  });

  it("enforces strict <uuid>/<sha256> format in quarantineKey", () => {
    expect(quarantineKey(ID, sha256("ok"))).toBe(`${ID}/${sha256("ok")}`);
    for (const [sub, hash] of [
      ["../etc", sha256("ok")],
      [ID.toUpperCase(), sha256("ok")],
      [ID, "../other"],
      [ID, sha256("ok").toUpperCase()],
      [ID, "abcd"],
    ]) {
      expect(() => quarantineKey(sub!, hash!)).toThrow("invalid_quarantine_key");
    }
  });
});

describe("review record (atum.app-review-record/1)", () => {
  const input = {
    submission_id: ID,
    submission_digest: "1".repeat(64),
    bundle_id: "2".repeat(64),
    manifest_sha256: "3".repeat(64),
    files: [
      { path: "submission.json", role: "submission", sha256: "4".repeat(64), bytes: 10 },
      { path: "MANIFEST.json", role: "manifest", sha256: "3".repeat(64), bytes: 20 },
    ],
    normalized_origin: "https://lotus.example",
    developer: "65300000-0000-4000-8000-00000000000a",
    app_id: "65300000-0000-4000-8000-000000000a01",
    app_revision: "a".repeat(40),
    supersedes_submission_id: null,
    predecessor_version_id: null,
    operator_fields_sha256: "0".repeat(64),
    grants: { capabilities: [], memory_categories: [], tier: "unverified", roster: "listed", open: null },
    attestation: {
      evidence_digest: "5".repeat(64), deployed_revision: "a".repeat(40), target_origin: "https://lotus.example",
      protocol_tree_sha256: "6".repeat(64), run_id: "1234567",
    },
    domain_proof: { token_digest: "7".repeat(64), proven_at: "2026-12-14T03:20:00.000Z" },
    reviewed_by: "admin:11111111-1111-4111-8111-111111111111",
    reviewed_at: "2026-12-14T04:00:00.000Z",
  };

  it("has exactly the members the apply lock checks, files sorted, and a stable digest", () => {
    const built = buildAppReviewRecord(input);
    expect(Object.keys(built.record).sort()).toEqual([
      "app_id", "app_revision", "attestation", "bundle_id", "developer", "domain_proof", "files", "grants", "manifest_sha256",
      "normalized_origin", "operator_fields_sha256", "predecessor_version_id", "profile", "reviewed_at", "reviewed_by",
      "submission_digest", "submission_id", "supersedes_submission_id",
    ]);
    expect(built.record.files.map((file) => file.path)).toEqual(["MANIFEST.json", "submission.json"]);
    expect(built.reviewDigest).toBe(sha256(built.text));
    expect(buildAppReviewRecord({ ...input, files: [...input.files].reverse() }).reviewDigest).toBe(built.reviewDigest);
    expect(buildAppReviewRecord({ ...input, reviewed_at: "2026-12-14T04:00:00.001Z" }).reviewDigest).not.toBe(built.reviewDigest);
    expect(built.text).not.toMatch(/\s/u);
  });
});

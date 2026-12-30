import "server-only";

import { createHash } from "node:crypto";
import { SHA256_PATTERN, UUID_PATTERN } from "./http";

/** The private bucket 0653 creates: no public access, no client policies (§2.14). */
export const APP_SUBMISSION_QUARANTINE_BUCKET = "app-submission-quarantine";

/** Object keys are chosen by the server: `<submission_id>/<sha256>`. */
export function quarantineKey(submissionId: string, sha256: string): string {
  if (!UUID_PATTERN.test(submissionId) || !SHA256_PATTERN.test(sha256)) {
    throw new Error("invalid_quarantine_key");
  }
  return `${submissionId}/${sha256}`;
}

export class QuarantineConflict extends Error { constructor() { super("quarantine_object_exists"); } }
export class QuarantineUnavailable extends Error { constructor() { super("quarantine_unavailable"); } }

/**
 * The object-store seam. `put` must create the object only from a body that ends cleanly; a
 * body stream that errors aborts the write. It throws `QuarantineConflict` when the key exists.
 */
export interface QuarantineStore {
  put(key: string, body: ReadableStream<Uint8Array>): Promise<void>;
  read(key: string): Promise<Uint8Array | null>;
  remove(keys: string[]): Promise<void>;
}

interface StorageResult<T> { data: T | null; error: unknown }
export interface QuarantineStorageClient {
  storage: {
    from(bucket: string): {
      upload(path: string, body: ReadableStream<Uint8Array>, options: Record<string, unknown>): PromiseLike<StorageResult<unknown>>;
      download(path: string): PromiseLike<StorageResult<Blob>>;
      remove(paths: string[]): PromiseLike<StorageResult<unknown>>;
    };
  };
}

function storageStatus(error: unknown): number | null {
  if (error === null || typeof error !== "object") return null;
  const record = error as { status?: unknown; statusCode?: unknown; message?: unknown };
  const status = Number(record.statusCode ?? record.status);
  if (Number.isFinite(status)) return status;
  return typeof record.message === "string" && /already exists|duplicate/iu.test(record.message) ? 409 : null;
}

/** Supabase Storage adapter (the `look-assets` object store, a private bucket). */
export function supabaseQuarantineStore(client: QuarantineStorageClient): QuarantineStore {
  const bucket = () => client.storage.from(APP_SUBMISSION_QUARANTINE_BUCKET);
  return {
    async put(key, body) {
      const { error } = await bucket().upload(key, body, {
        upsert: false,
        contentType: "application/octet-stream",
        duplex: "half",
      });
      if (!error) return;
      const status = storageStatus(error);
      if (status === 409 || (status === 400 && /exists/iu.test(String((error as { message?: unknown }).message ?? "")))) {
        throw new QuarantineConflict();
      }
      throw new QuarantineUnavailable();
    },
    async read(key) {
      const { data, error } = await bucket().download(key);
      if (error || !data) {
        const status = storageStatus(error);
        if (status === 404 || status === 400) return null;
        throw new QuarantineUnavailable();
      }
      return new Uint8Array(await data.arrayBuffer());
    },
    async remove(keys) {
      if (keys.length === 0) return;
      const { error } = await bucket().remove(keys);
      if (error) throw new QuarantineUnavailable();
    },
  };
}

export type UploadRefusal = "too_large" | "mismatch";
export class UploadRefused extends Error {
  constructor(readonly reason: UploadRefusal) { super(`upload_${reason}`); }
}

/**
 * Counts and hashes a body as it streams and errors the stream (so the store aborts the
 * write) the moment it passes `limit` bytes, or at its end when the size or hash differ from
 * the expected values. Nothing beyond the current chunk is buffered.
 */
export function verifyingStream(source: ReadableStream<Uint8Array>, expected: { sha256: string; bytes: number; limit: number }) {
  const hash = createHash("sha256");
  let total = 0;
  let refusal: UploadRefused | null = null;
  const transform = new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      total += chunk.byteLength;
      if (total > expected.limit) {
        refusal = new UploadRefused("too_large");
        controller.error(refusal);
        return;
      }
      hash.update(chunk);
      controller.enqueue(chunk);
    },
    flush(controller) {
      if (total !== expected.bytes || hash.digest("hex") !== expected.sha256) {
        refusal = new UploadRefused("mismatch");
        controller.error(refusal);
      }
    },
  });
  return {
    stream: source.pipeThrough(transform),
    refusal: () => refusal,
    bytes: () => total,
  };
}

export function sha256Hex(bytes: Uint8Array): string {
  return createHash("sha256").update(bytes).digest("hex");
}

/**
 * Stores one content-addressed object. On a conflict the existing object is re-read and
 * re-hashed: matching bytes are the same object, so the upload is satisfied; anything else is
 * removed and reported unavailable so the client retries. After a refused body, an object
 * that somehow exists under the key is checked the same way, so a bad write never stays.
 */
export async function storeVerifiedObject(
  store: QuarantineStore,
  key: string,
  body: ReadableStream<Uint8Array>,
  expected: { sha256: string; bytes: number; limit: number },
): Promise<"created" | "existing"> {
  const verifier = verifyingStream(body, expected);
  const existingIsValid = async () => {
    const existing = await store.read(key);
    if (existing === null) return null;
    if (existing.byteLength === expected.bytes && sha256Hex(existing) === expected.sha256) return true;
    await store.remove([key]);
    return false;
  };
  try {
    await store.put(key, verifier.stream);
  } catch (error) {
    const refusal = verifier.refusal();
    if (refusal) {
      await existingIsValid().catch(() => undefined);
      throw refusal;
    }
    if (error instanceof QuarantineConflict) {
      if (await existingIsValid()) return "existing";
      throw new QuarantineUnavailable();
    }
    if (error instanceof UploadRefused) throw error;
    throw new QuarantineUnavailable();
  }
  const refusal = verifier.refusal();
  if (refusal) {
    await existingIsValid().catch(() => undefined);
    throw refusal;
  }
  return "created";
}

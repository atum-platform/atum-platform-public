import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { vi } from "vitest";
import { QuarantineConflict, type QuarantineStore } from "./quarantine";

const require = createRequire(import.meta.url);
// The C1a wire vectors: every canned database view below is a published, schema-valid body.
export const intakeVectors = JSON.parse(readFileSync(require.resolve("@atum-platform/app-protocol/vectors/app-intake-v1.json"), "utf8"));

export const clone = <T>(value: T): T => JSON.parse(JSON.stringify(value)) as T;
export const sha256 = (value: string | Uint8Array) => createHash("sha256").update(value).digest("hex");

export type RpcHandler = (args: Record<string, unknown>) => unknown;
export function dbError(message: string, code = "P0001") {
  return Object.assign(new Error(message), { code });
}

/** A fake service-role client: each `atum` RPC is answered by a handler; a thrown error is a database refusal. */
export function fakeService(handlers: Record<string, RpcHandler>) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc = vi.fn(async (name: string, args: Record<string, unknown> = {}) => {
    calls.push({ name, args });
    const handler = handlers[name];
    if (!handler) return { data: null, error: dbError(`unexpected rpc ${name}`) };
    try {
      return { data: await handler(args), error: null };
    } catch (error) {
      return { data: null, error };
    }
  });
  const unusedStorage = () => { throw new Error("storage is injected"); };
  return {
    client: {
      schema: () => ({ rpc }),
      storage: { from: () => ({ upload: unusedStorage, download: unusedStorage, remove: unusedStorage }) },
    },
    calls,
    names: () => calls.map((call) => call.name),
    handlers,
  };
}

/** An object store that, like Storage, writes an object only from a body that ends cleanly. */
export function memoryStore(options: { failPut?: boolean } = {}) {
  const objects = new Map<string, Uint8Array>();
  const removed: string[] = [];
  const store: QuarantineStore = {
    async put(key, body) {
      if (options.failPut) throw new Error("store down");
      if (objects.has(key)) {
        await body.cancel().catch(() => undefined);
        throw new QuarantineConflict();
      }
      const chunks: Uint8Array[] = [];
      const reader = body.getReader();
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        chunks.push(value);
      }
      objects.set(key, new Uint8Array(Buffer.concat(chunks)));
    },
    async read(key) { return objects.get(key) ?? null; },
    async remove(keys) { for (const key of keys) { removed.push(key); objects.delete(key); } },
  };
  return { store, objects, removed };
}

export function streamOf(chunks: Array<string | Uint8Array>, delayMilliseconds = 0) {
  const encoder = new TextEncoder();
  let index = 0;
  return new ReadableStream<Uint8Array>({
    async pull(controller) {
      if (delayMilliseconds) await new Promise((resolve) => setTimeout(resolve, delayMilliseconds));
      if (index >= chunks.length) { controller.close(); return; }
      const chunk = chunks[index++]!;
      controller.enqueue(typeof chunk === "string" ? encoder.encode(chunk) : chunk);
    },
  });
}

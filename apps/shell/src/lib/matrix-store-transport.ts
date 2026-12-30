import { signStoreAssertion } from '@atum/protocol/store-contract';
import { MatrixAuthorityError } from './matrix-authority.ts';
import type { MatrixStoreConfig } from './matrix-store.ts';
export function storeSender(configured: MatrixStoreConfig, principal: string, request: Request,
 caps: readonly string[], transport: typeof fetch) {
  return async (
      method: "GET" | "POST",
      path: string,
      body: string,
      assistantId: string | null,
      idempotencyKey?: string,
    ): Promise<Response> => {
      try {
        return await transport(configured.origin + path, {
          method,
          redirect: "error",
          signal: AbortSignal.any([
            request.signal,
            AbortSignal.timeout(20_000),
          ]),
          headers: {
            Accept: "application/json",
            "X-Atum-Store-Assertion": signStoreAssertion(
              { method, path, body, principal, assistantId,
                ...(caps.length ? { caps: [...caps] } : {}) },
              configured.key,
            ),
            ...(body ? { "Content-Type": "application/json" } : {}),
            // The Marketplace refuses a purchase unless this header equals the body's
            // idempotencyKey (atum-store/purchases/route.ts). The signed body carries the key.
            ...(idempotencyKey ? { "Idempotency-Key": idempotencyKey } : {}),
          },
          ...(body ? { body } : {}),
        });
      } catch {
        throw new MatrixAuthorityError(503);
      }
    };
}

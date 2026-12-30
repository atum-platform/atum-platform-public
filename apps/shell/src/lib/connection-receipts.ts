import { AsyncLocalStorage } from 'node:async_hooks';
import { BoundaryError, type ConnectionReceipts } from './connection-device-flow.ts';
import { openProviderKey, sealProviderKey, type ProviderCustody } from './provider-connection-custody.ts';

export type ConnectionRpc = (name: string, input: Record<string, unknown>) => Promise<unknown>;
const receiptContext = new AsyncLocalStorage<{key:string;attempt:string}>();
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
function object(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new BoundaryError(503);
  return value as Record<string, unknown>;
}
/** Every claim/result is a separate committed RPC. Lifecycle failures close their
 * attempt fence; only idempotent G14 Stop retries an unresolved claim. */
export function durableConnectionReceipts(rpc: ConnectionRpc, custody: ProviderCustody): ConnectionReceipts {
  return {
    async execute(key, fingerprint, work, options = {}) {
      const owner = key.split(':')[1];
      if (!owner || !uuid.test(owner)) throw new BoundaryError(503);
      const call = (action: string, extra: Record<string, unknown> = {}) => rpc('shell_connection_receipt', {
        p_owner: owner, p_key: key, p_fingerprint: fingerprint, p_action: action, ...extra,
      });
      const claim = object(await call('claim', {p_retry: options.retryFailed === true}));
      if (claim.state === 'failed') throw new BoundaryError(503);
      if (claim.state === 'conflict') throw new BoundaryError(409);
      if (claim.state === 'completed' && typeof claim.sealed === 'string') {
        return JSON.parse(openProviderKey(claim.sealed, custody, 'openai_codex_device', owner));
      }
      if (claim.state !== 'claimed' || typeof claim.attempt !== 'string') throw new BoundaryError(503);
      const attempt = claim.attempt;
      let value: unknown;
      try {
        value = await receiptContext.run({key,attempt},work);
      } catch (error) {
        // A definite rate-limit response preceded exchange. All other failures stay ambiguous.
        if (error instanceof BoundaryError && error.status === 429) {
          await call('release', {p_attempt:attempt});
        } else if (['connect','disconnect','poll'].includes(key.split(':')[0]!)) {
          // Terminal identity prevents an automatic duplicate exchange; a fresh
          // owner request can retry after this attempt's fence is closed.
          await call('fail', {p_attempt:attempt});
        }
        throw error;
      }
      if (options.retain && !options.retain(value)) {
        if (await call('release', {p_attempt:attempt}) !== true) throw new BoundaryError(503);
      } else {
        const sealed = sealProviderKey(JSON.stringify(value),custody,'openai_codex_device',owner);
        if (await call('finish', {p_attempt:attempt,p_sealed:sealed}) !== true) {
          if (['connect','disconnect','poll'].includes(key.split(':')[0]!)) await call('fail',{p_attempt:attempt});
          throw new BoundaryError(503);
        }
      }
      return value;
    },
  };
}
/** SQL rechecks lifecycle custody in the same transaction as the G13 operation. */
export function serializedOAuthRpc(rpc: ConnectionRpc): ConnectionRpc {
  return (name,input) => {
    const context = receiptContext.getStore();
    return rpc('shell_connection_oauth', {p_name:name,p_input:input,
      p_key:context?.key ?? null,p_attempt:context?.attempt ?? null});
  };
}
export function connectionStatus(value: unknown): {state:string;connection_id?:string;revision?:number} {
  const row = object(value);
  if (row.state === 'disconnected') return {state:'disconnected'};
  if (!['connected','degraded','reconnect'].includes(String(row.state))
    || typeof row.connection_id !== 'string' || !Number.isSafeInteger(row.revision) || Number(row.revision) < 1) {
    throw new BoundaryError(503);
  }
  return {state:String(row.state),connection_id:row.connection_id,revision:Number(row.revision)};
}

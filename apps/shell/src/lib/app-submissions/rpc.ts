import "server-only";

import { IntakeHttpError, intakeErrorFromDatabase } from "./http";

interface RpcResult { data: unknown; error: unknown }
/** The narrow service-role surface the intake uses: `atum` RPCs only, plus Storage (quarantine.ts). */
export interface IntakeRpcClient {
  schema(name: "atum"): { rpc(name: string, args?: Record<string, unknown>): PromiseLike<RpcResult> };
}

/** Calls one 0653 function; a database refusal becomes the mapped C1a error. */
export async function intakeRpc<T = Record<string, unknown>>(client: IntakeRpcClient, name: string, args: Record<string, unknown>): Promise<T> {
  let result: RpcResult;
  try {
    result = await client.schema("atum").rpc(name, args);
  } catch {
    throw new IntakeHttpError("temporarily_unavailable");
  }
  if (result.error) throw intakeErrorFromDatabase(result.error);
  if (result.data === null || typeof result.data !== "object") throw new IntakeHttpError("temporarily_unavailable");
  return result.data as T;
}

/** Removes the database-only `replayed` marker before a strict developer payload. */
export function withoutReplayed<T extends Record<string, unknown>>(value: T): { body: Omit<T, "replayed">; replayed: boolean } {
  const { replayed, ...body } = value;
  return { body, replayed: replayed === true };
}

import {
  matrixCollector,
  MatrixCollectorError,
  type MatrixCollectorDeps,
  type MatrixCollectResult,
  type MatrixCollectorCheckpointInfo,
  type MatrixCollectOptions,
  type MatrixCollectorRuntime,
  type MatrixConnectionRotation,
  type MatrixConnectionRotationOptions,
  type MatrixRoomRearm,
} from "./matrix-collector.ts";
import type { ChatViewOwner } from "./chat-view-session.ts";
import { managedBrainRuntime } from "./managed-brain-runtime.ts";

// The explicit one-shot operator composition. It is NOT wired to runtime
// startup, a route, a timer or a queue. A trusted operator invocation supplies
// the owner/session identity from its existing authority and calls one method;
// nothing here authenticates a user or creates a public surface. The configured
// runtime is the same lazy `managedBrainRuntime` the recall fronts use; tests
// may inject the same runtime shape for a synthetic proof.

export interface MatrixCollectorOperatorDeps extends MatrixCollectorDeps {
  runtime?: MatrixCollectorRuntime | null;
}

export function matrixCollectorOperator(deps: MatrixCollectorOperatorDeps) {
  const collector = matrixCollector(deps);
  async function runtime(): Promise<MatrixCollectorRuntime> {
    const resolved = deps.runtime ?? await managedBrainRuntime.runtime();
    if (!resolved) throw new MatrixCollectorError("not_configured");
    return resolved;
  }
  return {
    /** One bounded owner collection pass. Call again for continuation. */
    async collectOnce(owner: ChatViewOwner, options: MatrixCollectOptions = {}): Promise<MatrixCollectResult> {
      return collector.collect(await runtime(), owner, options);
    },
    /** Safe operator view: revision/connection/counts only, never a cursor token. */
    async inspect(owner: ChatViewOwner, options: MatrixCollectOptions = {}): Promise<MatrixCollectorCheckpointInfo> {
      return collector.inspect(await runtime(), owner, options);
    },
    /** Explicit account-bound connection rotation with the reviewed revision. */
    async rotateConnection(owner: ChatViewOwner, options: MatrixConnectionRotationOptions): Promise<MatrixConnectionRotation> {
      return collector.rotateConnection(await runtime(), owner, options);
    },
    /** Clear one diagnosed poison and retry its original token. */
    async rearmPoisonedRoom(owner: ChatViewOwner, roomId: string,
      options: MatrixCollectOptions = {}): Promise<MatrixRoomRearm> {
      return collector.rearmPoisonedRoom(await runtime(), owner, roomId, options);
    },
  };
}

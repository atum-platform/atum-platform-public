import type { DomainIdentity, MasAuthority, Rpc } from "./matrix-authority.ts";

/**
 * Records a person's own Matrix user ID once (migration 0177), so the alias directory can
 * return it when someone looks up their @handle. The ID is read from MAS's admin API for
 * the MAS-resolved owner, the verified issuer and subject the domain already holds; a
 * client never supplies it. Resolves within `waitMs` and never rejects: a person's request
 * never fails, or waits on MAS for long, because of this.
 */
export type MatrixHumanUserRecorder = (owner: DomainIdentity) => Promise<void>;

export type MatrixHumanUserFailure = "state_unavailable" | "mas_unavailable" | "record_refused";

export interface MatrixHumanUserOptions {
  /** How long a request waits for a recording in progress before answering without it. */
  waitMs?: number;
  /** After a failure, this process leaves that person alone for this long. */
  retryAfterMs?: number;
  /** Bounds each in-process memo; a full memo is simply forgotten. */
  maxEntries?: number;
  now?: () => number;
  /** A fixed reason code only: never an identifier, Matrix ID or provider response. */
  report?: (reason: MatrixHumanUserFailure) => void;
}

// The grammar 0177 stores, which is also what userMatrixId accepts from MAS.
const MATRIX_USER = /^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/;

const consoleReport = (reason: MatrixHumanUserFailure) => {
  console.warn("atum_matrix_human_user_unrecorded", { reason });
};

export function matrixHumanUserRecorder(
  rpc: Rpc,
  mas: Pick<MasAuthority, "userMatrixId">,
  options: MatrixHumanUserOptions = {},
): MatrixHumanUserRecorder {
  const waitMs = options.waitMs ?? 1500;
  const retryAfterMs = options.retryAfterMs ?? 5 * 60_000;
  const maxEntries = options.maxEntries ?? 10_000;
  const now = options.now ?? Date.now;
  const report = options.report ?? consoleReport;
  const recorded = new Set<string>();
  const retryAt = new Map<string, number>();
  const pending = new Map<string, Promise<void>>();

  async function record(owner: DomainIdentity, userMatrixId: NonNullable<MasAuthority["userMatrixId"]>) {
    let stage: MatrixHumanUserFailure = "state_unavailable";
    try {
      const state = await rpc("matrix_human_user_recorded", { p_owner: owner.principal });
      if (state !== true) {
        if (state !== false) throw new Error("unexpected state");
        stage = "mas_unavailable";
        const matrixUser = await userMatrixId({ issuer: owner.issuer, masUser: owner.subject });
        if (typeof matrixUser !== "string" || matrixUser.length > 1024 || !MATRIX_USER.test(matrixUser))
          throw new Error("unexpected Matrix user");
        stage = "record_refused";
        const result = await rpc("matrix_human_user_record", {
          p_owner: owner.principal,
          p_issuer: owner.issuer,
          p_mas_user: owner.subject,
          p_matrix_user: matrixUser,
        });
        if (result === null || typeof result !== "object" || result.matrixUser !== matrixUser)
          throw new Error("unexpected record");
      }
      if (recorded.size >= maxEntries) recorded.clear();
      recorded.add(owner.principal);
      retryAt.delete(owner.principal);
    } catch {
      if (retryAt.size >= maxEntries) retryAt.clear();
      retryAt.set(owner.principal, now() + retryAfterMs);
      try { report(stage); } catch { /* diagnostics never change an outcome */ }
    }
  }

  return (owner) => {
    const userMatrixId = mas.userMatrixId;
    const key = owner.principal;
    if (!userMatrixId || recorded.has(key)) return Promise.resolve();
    const until = retryAt.get(key);
    if (until !== undefined && until > now()) return Promise.resolve();
    let recording = pending.get(key);
    if (!recording) {
      recording = record(owner, userMatrixId).finally(() => { pending.delete(key); });
      pending.set(key, recording);
    }
    return within(recording, waitMs);
  };
}

/** `promise` never rejects (record catches everything); a slow one keeps running unwaited. */
function within(promise: Promise<void>, waitMs: number): Promise<void> {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, waitMs);
    void promise.then(() => { clearTimeout(timer); resolve(); });
  });
}

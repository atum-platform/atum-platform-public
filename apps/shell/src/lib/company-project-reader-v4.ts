import "server-only";
import {
  CompanyProjectBrainCheckpointRequestV41Schema,
  CompanyProjectBrainCheckpointResponseV41Schema,
  CompanyProjectBrainFileGrantRequestV41Schema,
  CompanyProjectBrainFileGrantResponseV41Schema,
  CompanyProjectBrainReceiptResponseV4Schema,
  CompanyProjectBrainReceiptV4Schema,
  CompanyProjectBrainSnapshotRequestV41Schema,
  CompanyProjectBrainSnapshotResponseV41Schema,
  CompanyProjectBrainSummaryCommitResponseV4Schema,
  CompanyProjectBrainSummaryCommitV4Schema,
  CompanyProjectBrainWorkPageV4Schema,
  type CompanyProjectBrainControllerHandlersV4,
  type CompanyProjectBrainControllerHandlersV41,
} from "@atum/protocol/company-project-brain";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const CURSOR = /^[A-Za-z0-9_-]{1,512}$/u;
const ROOM = /^![!-9;-~]{1,255}:[!-~]{1,255}$/u;
function parse<T>(schema: { safeParse(value: unknown): { success: boolean; data?: T } }, value: unknown): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new MatrixAuthorityError(503);
  return result.data as T;
}
function requestValue<T>(schema: { safeParse(value: unknown): { success: boolean; data?: T } }, value: unknown): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new MatrixAuthorityError(400);
  return result.data as T;
}
function cursor(value: string | null): { companyId: string | null; projectId: string | null } {
  if (value === null) return { companyId: null, projectId: null };
  if (!CURSOR.test(value)) throw new MatrixAuthorityError(400);
  try {
    const decoded = JSON.parse(Buffer.from(value, "base64url").toString("utf8")) as unknown;
    if (decoded === null || typeof decoded !== "object" || Array.isArray(decoded)) throw new Error();
    const item = decoded as Record<string, unknown>;
    if (Object.keys(item).sort().join(",") !== "companyId,projectId"
      || !UUID.test(String(item.companyId)) || !UUID.test(String(item.projectId))) throw new Error();
    return { companyId: String(item.companyId), projectId: String(item.projectId) };
  } catch { throw new MatrixAuthorityError(400); }
}

/** Negotiated v4 reader work/receipt/summary seam. Existing v2/v3 paths remain separate. */
export function createCompanyProjectReaderHandlersV4(
  controller: string, credentialDigest: string, rpc: Rpc,
): CompanyProjectBrainControllerHandlersV4 {
  if (!UUID.test(controller) || !/^[a-f0-9]{64}$/u.test(credentialDigest)) throw new MatrixAuthorityError(403);
  return {
    async work(cursorValue) {
      const after = cursor(cursorValue);
      return parse(CompanyProjectBrainWorkPageV4Schema, await rpc("company_project_reader_work_v4", {
        p_controller: controller, p_credential_digest: credentialDigest,
        p_after_company: after.companyId, p_after_project: after.projectId,
      }));
    },
    async receipt(executorId, input) {
      if (!UUID.test(executorId)) throw new MatrixAuthorityError(400);
      const request = requestValue(CompanyProjectBrainReceiptV4Schema, input);
      const result = parse(CompanyProjectBrainReceiptResponseV4Schema,
        await rpc("company_project_reader_receipt_commit_v4", {
          p_controller: controller, p_credential_digest: credentialDigest,
          p_executor: executorId, p_input: request,
        }));
      if (result.sourceId !== request.sourceId || result.sourceEpoch !== request.sourceEpoch
        || result.publicationGeneration !== request.publicationGeneration) throw new MatrixAuthorityError(503);
      return result;
    },
    async summary(executorId, input) {
      if (!UUID.test(executorId)) throw new MatrixAuthorityError(400);
      const request = requestValue(CompanyProjectBrainSummaryCommitV4Schema, input);
      const result = parse(CompanyProjectBrainSummaryCommitResponseV4Schema,
        await rpc("company_project_summary_commit_v4", {
          p_controller: controller, p_credential_digest: credentialDigest,
          p_executor: executorId, p_input: request,
        }));
      if (result.boardRevision !== request.boardRevision || result.projectionRevision !== request.projectionRevision
        || result.cardRevisionDigest !== request.cardRevisionDigest || result.evidenceDigest !== request.evidenceDigest) {
        throw new MatrixAuthorityError(503);
      }
      return result;
    },
  };
}


/** Platform-only checkpoint target; roomId never reaches the controller wire. */
export const CompanyProjectReaderCheckpointTargetV41Schema = {
  safeParse(value: unknown): { success: boolean; data?: {
    schemaVersion: 4; companyId: string; projectId: string; sourceId: string;
    sourceEpoch: number; publicationGeneration: number; roomId: string;
  } } {
    const item = value as Record<string, unknown> | null;
    if (!item || typeof item !== "object" || Array.isArray(item)
      || Object.keys(item).sort().join(",") !== "companyId,projectId,publicationGeneration,roomId,schemaVersion,sourceEpoch,sourceId"
      || item.schemaVersion !== 4 || !UUID.test(String(item.companyId)) || !UUID.test(String(item.projectId))
      || !UUID.test(String(item.sourceId)) || !ROOM.test(String(item.roomId))
      || !Number.isSafeInteger(item.sourceEpoch) || Number(item.sourceEpoch) < 1
      || !Number.isSafeInteger(item.publicationGeneration) || Number(item.publicationGeneration) < 1) {
      return { success: false };
    }
    return { success: true, data: item as never };
  },
};

export interface CompanyProjectReaderCheckpointTargetV41 {
  schemaVersion: 4; companyId: string; projectId: string; sourceId: string;
  sourceEpoch: number; publicationGeneration: number; roomId: string;
}

export const CompanyProjectReaderCheckpointRecordV41Schema = {
  safeParse(value: unknown): { success: boolean; data?: Record<string, unknown> } {
    const item = value as Record<string, unknown> | null;
    const keys = ['assignmentEpoch','authorityGeneration','companyId','executorId','factsStreamPosition',
      'observedAt','observedStreamPosition','projectId','provenance','publicationGeneration',
      'schemaVersion','sourceEpoch','sourceGeneration','sourceId','syncTokenDigest','checkpointValidUntil'];
    if (!item || typeof item !== "object" || Array.isArray(item)
      || Object.keys(item).sort().join(",") !== [...keys].sort().join(",")
      || item.schemaVersion !== 4 || item.provenance !== "matrix_sync"
      || !UUID.test(String(item.companyId)) || !UUID.test(String(item.projectId))
      || !UUID.test(String(item.sourceId)) || !UUID.test(String(item.executorId))
      || !Number.isSafeInteger(item.sourceEpoch) || !Number.isSafeInteger(item.publicationGeneration)
      || !Number.isSafeInteger(item.authorityGeneration) || !Number.isSafeInteger(item.sourceGeneration)
      || !Number.isSafeInteger(item.assignmentEpoch)
      || !Number.isSafeInteger(item.observedStreamPosition) || Number(item.observedStreamPosition) < 0
      || !Number.isSafeInteger(item.factsStreamPosition) || Number(item.factsStreamPosition) < 0
      || typeof item.syncTokenDigest !== "string" || !/^[a-f0-9]{64}$/u.test(item.syncTokenDigest)
      || typeof item.observedAt !== "string" || typeof item.checkpointValidUntil !== "string") {
      return { success: false };
    }
    return { success: true, data: item };
  },
};

export interface CompanyProjectReaderHandlersV41 extends CompanyProjectBrainControllerHandlersV41 {
  checkpointTarget(executorId: string, input: unknown): Promise<CompanyProjectReaderCheckpointTargetV41>;
  checkpointRecord(executorId: string, input: unknown): Promise<ReturnType<typeof CompanyProjectBrainCheckpointResponseV41Schema.parse>>;
}

/** Negotiated 4.1 facts over the same controller credential and work binding. */
export function createCompanyProjectReaderHandlersV41(
  controller: string, credentialDigest: string, rpc: Rpc,
  driveServerUrl: () => string | undefined = () => process.env.ATUM_DRIVE_SERVER_URL,
): CompanyProjectReaderHandlersV41 {
  const v4 = createCompanyProjectReaderHandlersV4(controller, credentialDigest, rpc);
  if (!UUID.test(controller) || !/^[a-f0-9]{64}$/u.test(credentialDigest)) throw new MatrixAuthorityError(403);
  const checked = (executorId: string, input: { executorId: string }): void => {
    if (!UUID.test(executorId) || input.executorId !== executorId) throw new MatrixAuthorityError(400);
  };
  return {
    ...v4,
    async projectSnapshot(executorId, input) {
      const request = requestValue(CompanyProjectBrainSnapshotRequestV41Schema, input);
      checked(executorId, request);
      const result = parse(CompanyProjectBrainSnapshotResponseV41Schema,
        await rpc("company_project_reader_snapshot_v41", {
          p_controller: controller, p_credential_digest: credentialDigest,
          p_executor: executorId, p_input: request,
        }));
      if (result.companyId !== request.companyId || result.projectId !== request.projectId) {
        throw new MatrixAuthorityError(503);
      }
      return result;
    },
    async sourceCheckpoint(executorId, input) {
      const request = requestValue(CompanyProjectBrainCheckpointRequestV41Schema, input);
      checked(executorId, request);
      const result = parse(CompanyProjectBrainCheckpointResponseV41Schema,
        await rpc("company_project_reader_checkpoint_read_v41", {
          p_controller: controller, p_credential_digest: credentialDigest,
          p_executor: executorId, p_input: request,
        }));
      if (result.companyId !== request.companyId || result.projectId !== request.projectId
        || result.sourceId !== request.sourceId) throw new MatrixAuthorityError(503);
      return result;
    },
    async fileGrant(executorId, input) {
      const request = requestValue(CompanyProjectBrainFileGrantRequestV41Schema, input);
      if (!UUID.test(executorId)) throw new MatrixAuthorityError(400);
      const raw = await rpc("company_project_reader_file_grant_v4", {
        p_controller: controller, p_credential_digest: credentialDigest,
        p_executor: executorId, p_input: request,
      });
      const result = raw as Record<string, unknown> | null;
      if (!result || typeof result !== "object" || Array.isArray(result)
        || Object.keys(result).sort().join(",") !== "downloadGrantId,expiresAt,file,schemaVersion,sourceId"
        || result.schemaVersion !== 4 || result.sourceId !== request.sourceId
        || !Number.isSafeInteger(result.expiresAt)
        || Number(result.expiresAt) * 1000 <= Date.now()) throw new MatrixAuthorityError(503);
      return parse(CompanyProjectBrainFileGrantResponseV41Schema, {
        schemaVersion: 4, state: "ready", sourceId: result.sourceId, file: result.file,
        serverUrl: driveOrigin(driveServerUrl()),
        downloadGrant: { token: result.downloadGrantId, expiresAtMs: Number(result.expiresAt) * 1000 },
      });
    },
    async checkpointTarget(executorId, input) {
      const request = requestValue(CompanyProjectBrainCheckpointRequestV41Schema, input);
      checked(executorId, request);
      return parse(CompanyProjectReaderCheckpointTargetV41Schema,
        await rpc("company_project_reader_checkpoint_source_v41", {
          p_controller: controller, p_credential_digest: credentialDigest,
          p_executor: executorId, p_input: request,
        }));
    },
    async checkpointRecord(executorId, input) {
      const request = requestValue(CompanyProjectReaderCheckpointRecordV41Schema, input);
      if (!UUID.test(executorId) || request.executorId !== executorId) throw new MatrixAuthorityError(400);
      const result = parse(CompanyProjectBrainCheckpointResponseV41Schema,
        await rpc("company_project_reader_checkpoint_record_v41", {
          p_controller: controller, p_credential_digest: credentialDigest,
          p_executor: executorId, p_input: request,
        }));
      return result;
    },
  };
}

function driveOrigin(value: string | undefined): string {
  if (!value) throw new MatrixAuthorityError(503);
  let url: URL;
  try { url = new URL(value); } catch { throw new MatrixAuthorityError(503); }
  if (url.protocol !== "https:" || url.username || url.password || url.pathname !== "/" || url.search || url.hash) {
    throw new MatrixAuthorityError(503);
  }
  return url.origin;
}

import { commitGrantedFile, readGrantedFile, type FileAuthorization, type FileReceipt,
  type OpenCloudFileConfig } from "./opencloud-files.ts";
import { OpenCloudPrivateError } from "./opencloud-private.ts";

/** Bound by the trusted caller to its authenticated controller and executor. */
export type TaskFileOperation = (input: Record<string, unknown>) => Promise<any>;
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
function authorized(value: any): FileAuthorization {
  if (value?.state !== "active" || !value.authorization) throw new OpenCloudPrivateError("file_grant_revoked");
  return value.authorization as FileAuthorization;
}
function subject(grantId: string, invocationId: string) {
  if (!uuid.test(grantId) || !uuid.test(invocationId)) throw new OpenCloudPrivateError("file_authority_invalid");
  return {grantId,invocationId};
}

/** DA is consulted again before every real private storage network step. */
export async function readTaskFile(config: OpenCloudFileConfig, operation: TaskFileOperation,
  grantId: string, invocationId: string) {
  const target=subject(grantId,invocationId);
  return readGrantedFile(config,async()=>authorized(await operation({...target,operation:"read"})));
}

export interface TaskFileWriteResult {
  artifactId: string;
  state: "committed" | "conflict" | "unknown";
  receipt?: FileReceipt;
}
/**
 * Consume once, perform one conditional write, then retain its result in DA.
 * A lost admission or finish response never authorizes another storage attempt.
 * The controller must retain staged bytes/its operation journal until publication.
 */
export async function writeTaskFile(config: OpenCloudFileConfig, operation: TaskFileOperation,
  grantId: string, invocationId: string, artifactId: string, bytes: Buffer): Promise<TaskFileWriteResult> {
  const target=subject(grantId,invocationId);
  if (!uuid.test(artifactId) || !Buffer.isBuffer(bytes) || bytes.length>5*1024*1024)
    throw new OpenCloudPrivateError("file_authority_invalid");
  let admissionId: string | undefined;
  let result: Awaited<ReturnType<typeof commitGrantedFile>>;
  try { result=await commitGrantedFile(config,bytes,async payload=>{
    const admitted=await operation({...target,operation:"admit",artifactId,...payload});
    const auth=authorized(admitted);
    if (admitted.artifactId!==artifactId || !uuid.test(admitted.admissionId))
      throw new OpenCloudPrivateError("file_authority_invalid");
    admissionId=admitted.admissionId;
    return auth;
  },async()=>authorized(await operation({...target,operation:"check",artifactId,admissionId}))); }
  catch { return {artifactId,state:"unknown"}; }
  try {
    const retained=await operation({...target,operation:"finish",artifactId,admissionId,state:result.state,
      ...(result.state==="committed"?{receipt:result.receipt}:{})});
    if (retained?.artifactId!==artifactId || retained.state!==result.state
      || result.state==="committed" && (retained.receipt?.etag!==result.receipt.etag
        || retained.receipt?.sha256!==result.receipt.sha256 || retained.receipt?.size!==result.receipt.size
        || retained.receipt?.resource?.storage!==result.receipt.resource.storage
        || retained.receipt?.resource?.space!==result.receipt.resource.space
        || retained.receipt?.resource?.opaque!==result.receipt.resource.opaque))
      return {artifactId,state:"unknown"};
    return {artifactId,...result};
  } catch { return {artifactId,state:"unknown"}; }
}

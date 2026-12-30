import {createHash} from 'node:crypto';
import {z} from 'zod';
import {BoundaryError,reply} from './connection-device-flow.ts';
import {CompanyErasureWitnessSchema,canonicalJson,type NativeErasureWitnessVerifier} from './company-private-cos-erasure-worker.ts';
import type {SupervisorEnrollment} from './connection-mint.ts';
import type {Rpc} from './matrix-authority.ts';
const id=z.string().regex(/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u);
const revision=z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const common={physicalIncarnation:id,inventoryRevision:revision};
const envelope=z.strictObject({profile:z.literal('atum.company-host/1'),operationId:id,effectId:id,
  call:z.discriminatedUnion('operation',[
    z.strictObject({operation:z.literal('erasure.witness'),payload:z.strictObject({...common,witness:z.unknown()})}),
    z.strictObject({operation:z.literal('erasure.local_cleanup'),payload:z.strictObject({...common,witnessOperationId:id})})])});
type ErasureRequest=z.infer<typeof envelope>;
const receipt=z.strictObject({profile:z.literal('atum.company-erasure-witness/1'),operationId:id,
  witnessDigest:z.string().regex(/^[a-f0-9]{64}$/u),inventoryRevision:revision,physicalIncarnation:id,localCleanup:z.literal(true)});
export function hostErasureRequest(raw:unknown):ErasureRequest|null {
  const op=(raw as {call?:{operation?:unknown}})?.call?.operation;
  if(op!=='erasure.witness'&&op!=='erasure.local_cleanup')return null;
  const parsed=envelope.safeParse(raw);
  if(!parsed.success||parsed.data.operationId!==parsed.data.effectId)throw new BoundaryError(400);
  if(parsed.data.call.operation==='erasure.witness'){
    const w=CompanyErasureWitnessSchema.safeParse(parsed.data.call.payload.witness);
    if(!w.success||w.data.operationId!==parsed.data.operationId)throw new BoundaryError(400);
  }
  return parsed.data;
}
export async function executeHostErasure(
  deps: { rpc: Rpc }, authenticate: () => Promise<SupervisorEnrollment>, input: ErasureRequest, runtimeEnabled: boolean,
): Promise<Response> {
  const raw=input.call.operation==='erasure.witness'?input.call.payload.witness:null;
  const witness = raw ? CompanyErasureWitnessSchema.parse(raw) : null;
  const authorize = async () => {
    const host = await authenticate();
    if (host.incarnation !== input.call.payload.physicalIncarnation ||
        (witness && (witness.runtime.hostId !== host.computer || !host.owners.includes(witness.scope.companyId))))
      throw new BoundaryError(403);
    return host;
  };
  const host = await authorize();
  const canonical=raw?canonicalJson(raw):null;
  const result=receipt.safeParse(await deps.rpc('company_host_erasure',{p_computer:host.computer,p_incarnation:host.incarnation,
    p_digest:host.digest,p_request:input,p_canonical:canonical}));
  // Runtime placement can withdraw a company while the pilot host stays enrolled.
  if (runtimeEnabled) await authorize();
  else await authenticate();
  const witnessId=input.call.operation==='erasure.witness'?input.operationId:input.call.payload.witnessOperationId;
  if(!result.success||result.data.operationId!==witnessId||result.data.inventoryRevision!==input.call.payload.inventoryRevision
    ||result.data.physicalIncarnation!==host.incarnation||canonical!==null&&result.data.witnessDigest!==createHash('sha256').update(canonical).digest('hex'))
    throw new BoundaryError(503);
  return reply(result.data);
}
/** SQL returns only enrolled, exact-generation receipts at the current inventory revision.
 * D5 still compares every observation against its independently supplied inventory. */
export function companyHostErasureVerifier(rpc:Rpc):NativeErasureWitnessVerifier {
  let records:Array<{witness:unknown;receipt:z.infer<typeof receipt>}>=[];
  return {witnesses:async item=>{
    const value=await rpc('company_host_erasure_witnesses',{p_erasure:item.erasureId});
    const parsed=z.array(z.strictObject({witness:z.unknown(),receipt})).parse(value);
    records=parsed;return parsed.map(r=>r.witness);
  },verify:async(raw,runtime)=>{
    const w=CompanyErasureWitnessSchema.safeParse(raw);
    return w.success&&w.data.runtime.hostId===runtime.hostId&&w.data.runtime.agentId===runtime.agentId
      &&w.data.runtime.runtimeGeneration===runtime.runtimeGeneration&&records.some(r=>r.receipt.operationId===w.data.operationId
        &&r.receipt.witnessDigest===createHash('sha256').update(canonicalJson(raw)).digest('hex'));
  }};
}

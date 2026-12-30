import { z } from 'zod';
import { utf16Max } from "./utf16-string-bounds.ts";
import { CompanyBoardListRequestV11Schema, CompanyBoardSearchRequestV11Schema,
  CompanyBoardActivityRequestV11Schema, CompanyBoardEvidenceRequestV11Schema,
  CompanyBoardReminderWorkItemV11Schema, CompanyBoardReminderCommitRequestV11Schema } from './company-board.js';
import { CompanyProjectBrainSnapshotRequestV41Schema, CompanyProjectBrainCheckpointRequestV41Schema,
  CompanyProjectBrainSummaryCommitV4Schema, CompanyProjectBrainReceiptV4Schema } from './company-project-brain.js';
import { CompanyAIFileRefV2Schema } from './company-ai.js';

export const COMPANY_HOST_PROFILE = 'atum.company-host/1' as const;
export const COMPANY_HOST_HEADER = 'X-Atum-Company-Host' as const;
const uuid = z.string().regex(/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u);
const generation = z.number().int().min(1).max(9007199254740990);
const id = z.string().min(1).check(utf16Max(512));
const digest = z.string().regex(/^[a-f0-9]{64}$/u);
const empty = z.object({}).strict();
export const CompanyHostSourceSchema = z.discriminatedUnion('kind', [
  z.object({kind:z.literal('owner_turn'),room:id.regex(/^!/u),event:id.regex(/^\$/u)}).strict(),
  z.object({kind:z.literal('schedule'),job:id,purpose:z.enum(['company-attention','company-project-refresh',
    'company-reminders','company-welcome']),scheduledAt:z.number().int().min(0).max(Number.MAX_SAFE_INTEGER)}).strict(),
]);
export const CompanyHostAudienceSchema = z.discriminatedUnion('kind', [
  z.object({kind:z.literal('company'),id:uuid}).strict(),
  z.object({kind:z.literal('member'),id:uuid}).strict(),
  z.object({kind:z.literal('company_agent'),id:uuid}).strict(),
]);
const commonBinding = {
  owner:uuid,agent:uuid,computer:uuid,incarnation:uuid,generation,
  companyId:uuid,authorityGeneration:generation,bindingRevision:generation,
  payer:uuid,budgetScope:uuid,
};
const memberBinding = z.object({...commonBinding,
  memberPrincipal:uuid,membershipIncarnation:uuid.nullable(),membershipEpoch:generation,
  audience:z.union([z.object({kind:z.literal('company'),id:uuid}).strict(),
    z.object({kind:z.literal('member'),id:uuid}).strict()]),
}).strict().superRefine((v,c)=>{
  if(v.owner!==v.companyId || v.payer!==v.companyId
    || v.audience.kind==='company' && (v.audience.id!==v.companyId || v.membershipIncarnation!==null || v.budgetScope!==v.companyId)
    || v.audience.kind==='member' && (v.audience.id!==v.memberPrincipal || v.membershipIncarnation===null || v.budgetScope!==v.membershipIncarnation))
    c.addIssue({code:'custom',message:'company/member/payer binding mismatch'});
});
export const CompanyHostAgentBindingSchema = z.object({...commonBinding,
  audience:z.object({kind:z.literal('company_agent'),id:uuid}).strict(),
  companyRole:z.literal('company-agent'),hireId:uuid,
  offerId:id,offerVersion:id,definitionRevision:id,admissionRevision:generation,channelId:uuid,
}).strict().superRefine((v,c)=>{
  if(v.owner!==v.companyId || v.payer!==v.companyId || v.budgetScope!==v.companyId || v.audience.id!==v.agent)
    c.addIssue({code:'custom',message:'specialist/company/payer binding mismatch'});
});
// The specialist variant has no human membership fields, even with null values.
export const CompanyHostBindingSchema = z.union([memberBinding,CompanyHostAgentBindingSchema]);
export type CompanyHostBinding = z.infer<typeof CompanyHostBindingSchema>;
export const CompanyHostBindingResponseSchema = z.object({profile:z.literal(COMPANY_HOST_PROFILE),binding:CompanyHostBindingSchema}).strict();
export const CompanyHostFailureSchema = z.object({state:z.enum(['refused','unavailable']),
  effectOutcome:z.enum(['unknown','completed']).optional(),operationId:id.optional(),effectId:id.optional(),
}).strict().refine(v=>v.effectOutcome!==undefined ? v.operationId!==undefined && v.effectId!==undefined
  : v.operationId===undefined && v.effectId===undefined,'effect outcome requires its exact operation/effect identity');
// Native-only additive work fields close the frozen 1.1 feed's missing ACK
// generation. They describe an existing platform work claim, not a runtime lease.
export const CompanyHostReminderWorkItemSchema = CompanyBoardReminderWorkItemV11Schema.safeExtend({
  claimGeneration:generation,transactionId:id,
});
export const CompanyHostReminderWorkPageSchema = z.object({schemaVersion:z.literal(1),
  items:z.array(CompanyHostReminderWorkItemSchema).max(100),nextCursor:id.nullable()}).strict();

// The lease-free schemas retain all native domain fields and refinements. Nothing
// is translated into a reader lease or a controller/model-funding claim.
const {holderId:_holder,leaseToken:_lease,...summaryShape}=CompanyProjectBrainSummaryCommitV4Schema.shape;
const summary = z.object(summaryShape).strict().refine(v=>v.acceptedTasks.every(t=>t.accepted && t.status!=='suggested')
  && v.suggestedTasks.every(t=>!t.accepted && t.status==='suggested'),'tasks retain board authority');
const {holderId:_channelHolder,leaseToken:_channelLease,...channelReceiptShape}=CompanyProjectBrainReceiptV4Schema.options[0].shape;
const {holderId:_fileHolder,leaseToken:_fileLease,...fileReceiptShape}=CompanyProjectBrainReceiptV4Schema.options[1].shape;
const receipt = z.union([
  z.object(channelReceiptShape).strict().refine(v=>v.factsStreamPosition>=v.observedStreamPosition,'caught up'),
  z.object(fileReceiptShape).strict(),
]);
const page = z.object({cursor:z.object({rank:z.number().int().min(0).max(2147483647),createdAt:z.string().datetime({offset:true}),id:uuid}).strict().nullable(),limit:z.number().int().min(1).max(100)}).strict();
const file = z.object({file:CompanyAIFileRefV2Schema,audienceGeneration:generation,viewerAdmissionEpoch:generation}).strict();
const operation = <N extends string,S extends z.ZodType>(name:N,payload:S) => z.object({operation:z.literal(name),payload}).strict();
export const CompanyHostCallSchema = z.discriminatedUnion('operation', [
  operation('company.read',empty),
  operation('channels.list',page),
  operation('members.list',page),
  operation('channel.members',page.extend({channelId:uuid}).strict()),
  operation('board.list',CompanyBoardListRequestV11Schema),
  operation('board.revision',empty),
  operation('board.card',z.object({cardId:uuid}).strict()),
  operation('board.search',CompanyBoardSearchRequestV11Schema),
  operation('board.activity',CompanyBoardActivityRequestV11Schema),
  operation('board.evidence',CompanyBoardEvidenceRequestV11Schema),
  operation('project.work',z.object({cursor:uuid.nullable()}).strict()),
  operation('project.snapshot',CompanyProjectBrainSnapshotRequestV41Schema),
  operation('project.checkpoint',CompanyProjectBrainCheckpointRequestV41Schema),
  operation('project.receipt',receipt),
  operation('project.summary',summary),
  operation('files.status',file),operation('files.download',file.extend({requestId:uuid}).strict()),
  operation('files.preview',file.extend({requestId:uuid,transformVersion:generation}).strict()),
  operation('reminders.work',z.object({cursor:uuid.nullable()}).strict()),
  operation('reminders.commit',CompanyBoardReminderCommitRequestV11Schema),
  operation('welcome.work',z.object({cursor:uuid.nullable()}).strict()),
  operation('welcome.commit',z.object({schemaVersion:z.literal(1),intentId:uuid,transactionId:id,
    roomId:id.regex(/^!/u),eventId:id.regex(/^\$/u)}).strict()),
]);
export type CompanyHostCall = z.infer<typeof CompanyHostCallSchema>;
export const CompanyHostRequestSchema = z.object({
  profile:z.literal(COMPANY_HOST_PROFILE),binding:CompanyHostBindingSchema,
  processCredentialId:digest,operationId:id,effectId:id,source:CompanyHostSourceSchema,call:CompanyHostCallSchema,
}).strict();
export type CompanyHostRequest = z.infer<typeof CompanyHostRequestSchema>;
export function companyHostSourceAllows(source:z.infer<typeof CompanyHostSourceSchema>,call:CompanyHostCall,
  audience:CompanyHostBinding['audience']):boolean {
  const op=call.operation;
  // Governance operations are never specialist capabilities. Channel turns use the source/turn seam.
  if(audience.kind!=='company' && audience.kind!=='member') return false;
  if(audience.kind==='member') return source.kind==='owner_turn' && ![
    'board.evidence','project.work','project.snapshot','project.checkpoint','project.receipt',
    'project.summary','reminders.work','reminders.commit','welcome.work','welcome.commit',
  ].includes(op);
  if(source.kind==='owner_turn') return !op.startsWith('reminders.') && !op.startsWith('welcome.');
  if(source.purpose==='company-reminders') return op.startsWith('reminders.');
  if(source.purpose==='company-welcome') return op.startsWith('welcome.');
  if(source.purpose==='company-attention') return !['board.evidence','project.receipt','project.summary'].includes(op)
    && !op.startsWith('reminders.') && !op.startsWith('welcome.');
  return !op.startsWith('reminders.') && !op.startsWith('welcome.');
}

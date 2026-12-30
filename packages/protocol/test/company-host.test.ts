import {describe,it,expect} from 'vitest';
import {CompanyHostRequestSchema,CompanyHostBindingSchema,companyHostSourceAllows,type CompanyHostCall} from '../src/company-host.js';
import {hostCalls,hostRequest,hostBinding,otherId} from '../../../spec/company-host/fixtures.js';

describe('company G4/G14 closed contract',()=>{
  for(const call of hostCalls) it(`${call.operation}: native payload, closed envelope and authority`,()=>{
    const request=hostRequest(call);
    const value=CompanyHostRequestSchema.parse(request);
    expect(companyHostSourceAllows(value.source,value.call,value.binding.audience)).toBe(true);
    expect(CompanyHostRequestSchema.safeParse({...request,verifiedEvent:{}}).success).toBe(false);
    expect(CompanyHostRequestSchema.safeParse({...request,binding:{...hostBinding,payer:otherId}}).success).toBe(false);
    expect(CompanyHostRequestSchema.safeParse({...request,call:{...call,url:'https://foreign.invalid'}}).success).toBe(false);
  });
  it('pair cannot borrow another member/incarnation or company budget',()=>{
    expect(CompanyHostBindingSchema.safeParse({...hostBinding,audience:{kind:'member',id:otherId}}).success).toBe(false);
    expect(CompanyHostBindingSchema.safeParse({...hostBinding,companyId:otherId}).success).toBe(false);
  });
  it('attention is read-only and cannot become a summary publisher',()=>{
    const request=CompanyHostRequestSchema.parse(hostRequest(hostCalls.find(c=>c.operation==='project.summary')));
    expect(companyHostSourceAllows({kind:'schedule',job:'000000000001',purpose:'company-attention',scheduledAt:0},request.call,request.binding.audience)).toBe(false);
  });
  it('lease/controller/vague company proxies are not operations',()=>{
    for(const operation of ['rpc','sql','url','company','funding.reserve','executor.lease','board.command'])
      expect(CompanyHostRequestSchema.safeParse(hostRequest({operation,payload:{}})).success).toBe(false);
  });
  it('preserves opaque native cron IDs separately from verified seed purpose',()=>{
    const value=CompanyHostRequestSchema.parse({...hostRequest(hostCalls[0]),source:{kind:'schedule',job:'bb3e9f102a61',purpose:'company-attention',scheduledAt:0}});
    expect(value.source.kind==='schedule' && value.source.job).toBe('bb3e9f102a61');
    expect(companyHostSourceAllows(value.source,value.call,value.binding.audience)).toBe(true);
  });
  it('attention retains scoped file reads and project snapshots, never publication',()=>{
    for(const operation of ['files.status','files.download','files.preview','project.work','project.snapshot','project.checkpoint']) {
      const value=CompanyHostRequestSchema.parse(hostRequest(hostCalls.find(c=>c.operation===operation)));
      expect(companyHostSourceAllows({kind:'schedule',job:'bb3e9f102a61',purpose:'company-attention',scheduledAt:0},value.call,value.binding.audience)).toBe(true);
    }
  });
  it('rejects malformed native collection cursors before SQL timestamp casting',()=>{
    expect(CompanyHostRequestSchema.safeParse(hostRequest({operation:'channels.list',payload:{cursor:{rank:0,createdAt:'not-a-date',id:otherId},limit:100}})).success).toBe(false);
  });
});

describe('lean company specialist binding',()=>{
  const specialist = {
    owner:hostBinding.owner,agent:hostBinding.agent,computer:hostBinding.computer,
    incarnation:hostBinding.incarnation,generation:1,companyId:hostBinding.companyId,
    authorityGeneration:1,bindingRevision:1,payer:hostBinding.companyId,budgetScope:hostBinding.companyId,
    audience:{kind:'company_agent',id:hostBinding.agent},companyRole:'company-agent',
    hireId:otherId,offerId:'05440000-0000-4000-8000-000000000001',offerVersion:'1',definitionRevision:'published-revision',
    admissionRevision:1,channelId:otherId,
  };
  it('accepts specialist without reservations or human membership',()=>{
    expect(CompanyHostBindingSchema.safeParse(specialist).success).toBe(true);
    expect(CompanyHostBindingSchema.safeParse({...specialist,reservationId:otherId}).success).toBe(false);
    expect(CompanyHostBindingSchema.safeParse({...specialist,memberPrincipal:otherId}).success).toBe(false);
    expect(CompanyHostBindingSchema.safeParse({...specialist,payer:otherId}).success).toBe(false);
  });
  it('denies every governance call for specialists',()=>{
    for(const call of hostCalls) expect(companyHostSourceAllows({kind:'owner_turn',room:'!room:test',event:'$event'},call as CompanyHostCall,specialist.audience as {kind:'company_agent';id:string})).toBe(false);
  });
});

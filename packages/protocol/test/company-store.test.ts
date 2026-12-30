import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { CompanyStorePurchaseRequestSchema, CompanyStoreResultSchema, CompanyStoreCatalogSchema, CompanyStoreAgentsSchema } from '../src/company-store.js';
const f = JSON.parse(readFileSync(new URL('../../../spec/company-store/v1/examples.json',import.meta.url),'utf8'));
describe('company Store frozen profile', () => {
 it('accepts hire and a retained agent renewal', () => {
  expect(CompanyStorePurchaseRequestSchema.parse(f.request)).toEqual(f.request);
  expect(CompanyStorePurchaseRequestSchema.safeParse({...f.request,target:{agentId:f.purchase.assistantId}}).success).toBe(true);
 });
 it('rejects caller prices, payer, mixed targets, malformed keys and consent false', () => {
  for (const change of [{principal:f.purchase.assistantId},{priceMicroProtons:1},{target:{hire:{},agentId:f.purchase.assistantId}},{target:{hire:{name:'x'}}},{idempotencyKey:'bad'},{consentRenewal:false}])
   expect(CompanyStorePurchaseRequestSchema.safeParse({...f.request,...change}).success).toBe(false);
 });
 it('reuses closed Store purchase validation', () => {
  expect(CompanyStoreResultSchema.safeParse({outcome:'purchased',purchase:f.purchase,entitlement:f.entitlement,agentId:f.purchase.assistantId}).success).toBe(true);
  for (const value of [{outcome:'refused',code:'unknown'},{outcome:'refused',code:'insufficient_protons',shortfallMicroProtons:-1}]) expect(CompanyStoreResultSchema.safeParse(value).success).toBe(false);
 });
 it('accepts empty dark catalogs and member viewer; requires readiness', () => {
  expect(CompanyStoreCatalogSchema.safeParse({profile:'atum.company-store/1',viewer:{canAct:false},items:[]}).success).toBe(true);
  expect(CompanyStoreCatalogSchema.safeParse({profile:'atum.company-store/1',viewer:{canAct:true},items:[f.item]}).success).toBe(false);
 });
 it('roster carries no payer balance or credentials', () => {
  expect(CompanyStoreAgentsSchema.safeParse({agents:[{agentId:f.purchase.assistantId,matrixUserId:null,name:'Researcher',avatar:null,itemId:f.item.itemId,state:'preparing',renewAt:null}]}).success).toBe(true);
  expect(CompanyStoreAgentsSchema.safeParse({agents:[],balance:10}).success).toBe(false);
 });
});

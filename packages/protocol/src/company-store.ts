import { z } from 'zod';
import { storeItem, storeResult, storeEntitlementWithSource } from '@atum/store-contract';
export const COMPANY_STORE_HEADER = 'X-Atum-Company-Store';
export const COMPANY_STORE_VERSION = '1';
export const CompanyStorePurchaseRequestSchema = z.strictObject({
 idempotencyKey: z.uuid(), offerId: z.uuid(), offerVersion: z.number().int().positive(),
 target: z.union([z.strictObject({ agentId: z.uuid() }), z.strictObject({ hire: z.strictObject({}) })]),
 consentRenewal: z.literal(true).optional(),
});
export type CompanyStorePurchaseRequest = z.infer<typeof CompanyStorePurchaseRequestSchema>;
function publicSchema<T>(parse: (value: unknown) => T) {
 return z.unknown().transform((value, ctx) => {
  try { return parse(value); } catch { ctx.addIssue({ code: 'custom', message: 'Invalid Store value' }); return z.NEVER; }
 });
}
export const CompanyStoreItemSchema = z.intersection(publicSchema(storeItem), z.object({
 deliverable: z.boolean(), ownership: z.strictObject({
 state:z.enum(['owned','visiting','available']),source:z.enum(['purchase','gift','compensation','promo','visit']).nullable(),
 assistantIds:z.array(z.uuid()),until:z.iso.datetime().nullable(),
 }),
}));
export const CompanyStoreCatalogSchema = z.strictObject({
 profile: z.literal('atum.company-store/1'), viewer: z.strictObject({ canAct: z.boolean() }),
 items: z.array(CompanyStoreItemSchema),
});
export const CompanyStoreResultSchema = z.intersection(publicSchema(storeResult), z.object({
 agentId: z.uuid().optional(), shortfallMicroProtons: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER).optional(),
}));
export const CompanyStoreEntitlementsSchema = z.strictObject({ entitlements: z.array(publicSchema(storeEntitlementWithSource)) });
export const CompanyStoreAgentSchema = z.strictObject({
 agentId: z.uuid(), matrixUserId: z.string().nullable(), name: z.string(), avatar: z.string().nullable(),
 itemId: z.string(), state: z.enum(['preparing','ready','paused','ending']), renewAt: z.iso.datetime().nullable(),
});
export const CompanyStoreAgentsSchema = z.strictObject({ agents: z.array(CompanyStoreAgentSchema) });

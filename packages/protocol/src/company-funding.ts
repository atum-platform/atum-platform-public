import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";
import { COMPANY_AI_PROFILE, CompanyAIAnswerScopeSchema } from "./company-ai.js";

/** Frozen by `spec/company-funding/v2`. */
export const COMPANY_FUNDING_PROFILE = "atum.company-funding/2" as const;
export const COMPANY_FUNDING_SCHEMA_VERSION = 2 as const;
export const COMPANY_FUNDING_WIRE_HEADER = "X-Atum-Company-Funding" as const;
export const COMPANY_FUNDING_WIRE_VALUE = "2" as const;
export const MICRO_PROTONS_PER_PROTON = 1_000_000 as const;

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const positiveInteger = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const nonnegativeInteger = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const microProtons = nonnegativeInteger;
const positiveMicroProtons = positiveInteger;
const sha256 = z.string().regex(/^[0-9a-f]{64}$/u);
const packId = z.string().min(1).check(utf16Max(64)).regex(/^[a-z0-9][a-z0-9-]*$/u);
const requestKey = z.string().min(1).check(utf16Max(128)).regex(/^[A-Za-z0-9._:-]+$/u);
const timestampMs = nonnegativeInteger;
const trustedPayOSUrl = z.string().trim().check(utf16Max(2048)).url().refine(value => {
  const url = new URL(value);
  return url.protocol === "https:" && url.hostname === "pay.payos.vn"
    && url.username === "" && url.password === "" && /^\/web\/[A-Za-z0-9_-]+$/u.test(url.pathname)
    && url.search === "" && url.hash === "";
}, "checkoutUrl must be an exact PayOS HTTPS web URL");

export const CompanyWalletBalancesV2Schema = z.object({
  paid: microProtons, earned: microProtons, promo: microProtons,
  held: microProtons, available: microProtons,
}).strict();
export type CompanyWalletBalancesV2 = z.infer<typeof CompanyWalletBalancesV2Schema>;

export const CompanyWalletV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  companyId: uuid,
  unit: z.literal("micro_proton"),
  balances: CompanyWalletBalancesV2Schema,
  checkoutOpen: z.boolean(),
  canTopUp: z.boolean(),
  aiEnabled: z.boolean(),
  policyRevision: positiveInteger,
}).strict().superRefine((value, context) => {
  const available = value.balances.paid + value.balances.earned + value.balances.promo - value.balances.held;
  if (!Number.isSafeInteger(available) || value.balances.available !== available) {
    context.addIssue({ code: "custom", path: ["balances", "available"], message: "available balance must equal funded buckets less holds" });
  }
});
export type CompanyWalletV2 = z.infer<typeof CompanyWalletV2Schema>;

export const CompanyFundingErrorSchema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  error: z.object({ code: z.enum(["denied", "budget_exhausted", "conflict", "unavailable"]) }).strict(),
}).strict();
export type CompanyFundingError = z.infer<typeof CompanyFundingErrorSchema>;

/**
 * `spec/company-funding/v2.1`: additive over /2. An active owner or admin funds the
 * company wallet from their own Protons (owner decision D2, 2026-11-02). The request
 * names only a request ID and whole Protons; the platform derives actor, company,
 * buckets and split. Promo Protons move first, then paid, each into the company's
 * bucket of the same kind; earned Protons never move. The route negotiates the same
 * `X-Atum-Company-Funding: 2` header; a server without 2.1 answers 404.
 */
export const COMPANY_FUNDING_PROFILE_V21 = "atum.company-funding/2.1" as const;
export const COMPANY_MEMBER_FUND_MAX_PROTONS = 1_000_000 as const;

export const CompanyMemberFundRequestV21Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  requestId: uuid,
  protons: z.number().int().min(1).max(COMPANY_MEMBER_FUND_MAX_PROTONS),
}).strict();
export type CompanyMemberFundRequestV21 = z.infer<typeof CompanyMemberFundRequestV21Schema>;

export const CompanyMemberFundV21Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  companyId: uuid,
  requestId: uuid,
  protons: z.number().int().min(1).max(COMPANY_MEMBER_FUND_MAX_PROTONS),
  amountMicroProtons: positiveMicroProtons,
  fromPromoMicroProtons: microProtons,
  fromPaidMicroProtons: microProtons,
  wallet: CompanyWalletV2Schema,
}).strict().superRefine((value, context) => {
  if (value.amountMicroProtons !== value.protons * MICRO_PROTONS_PER_PROTON) {
    context.addIssue({ code: "custom", path: ["amountMicroProtons"], message: "one Proton is exactly 1,000,000 micro-Protons" });
  }
  if (value.fromPromoMicroProtons + value.fromPaidMicroProtons !== value.amountMicroProtons) {
    context.addIssue({ code: "custom", path: ["fromPaidMicroProtons"], message: "the bucket split must sum to the amount" });
  }
  if (value.wallet.companyId !== value.companyId) {
    context.addIssue({ code: "custom", path: ["wallet", "companyId"], message: "the wallet must be the funded company's" });
  }
});
export type CompanyMemberFundV21 = z.infer<typeof CompanyMemberFundV21Schema>;

/** The /2 error object with one added code: the actor's own wallet is short. */
export const CompanyFundingErrorV21Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  error: z.object({
    code: z.enum(["denied", "budget_exhausted", "conflict", "unavailable", "insufficient_protons"]),
  }).strict(),
}).strict();
export type CompanyFundingErrorV21 = z.infer<typeof CompanyFundingErrorV21Schema>;

export const CompanyFundingPolicyV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  revision: positiveInteger,
  modelPolicyDigest: sha256,
  taskLimitMicroProtons: positiveMicroProtons,
  computeSeconds: positiveInteger,
  companyDailyLimitMicroProtons: positiveMicroProtons.nullable(),
  requesterDailyLimitMicroProtons: positiveMicroProtons.nullable(),
}).strict();
export type CompanyFundingPolicyV2 = z.infer<typeof CompanyFundingPolicyV2Schema>;

export const CompanyProtonPackV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  packId,
  protons: positiveInteger,
  paidMicroProtons: positiveMicroProtons,
  promoMicroProtons: microProtons,
  totalMicroProtons: positiveMicroProtons,
  amountVnd: positiveInteger,
}).strict().superRefine((value, context) => {
  if (value.totalMicroProtons !== value.paidMicroProtons + value.promoMicroProtons) {
    context.addIssue({ code: "custom", path: ["totalMicroProtons"], message: "pack buckets must sum exactly" });
  }
  if (value.totalMicroProtons !== value.protons * MICRO_PROTONS_PER_PROTON) {
    context.addIssue({ code: "custom", path: ["protons"], message: "one Proton is exactly 1,000,000 micro-Protons" });
  }
});
export type CompanyProtonPackV2 = z.infer<typeof CompanyProtonPackV2Schema>;

export const CompanyProtonPackCatalogV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  companyId: uuid,
  packs: z.array(CompanyProtonPackV2Schema).max(16),
}).strict().superRefine((value, context) => {
  if (new Set(value.packs.map(pack => pack.packId)).size !== value.packs.length) {
    context.addIssue({ code: "custom", path: ["packs"], message: "pack ids must be unique" });
  }
});
export type CompanyProtonPackCatalogV2 = z.infer<typeof CompanyProtonPackCatalogV2Schema>;

export const CompanyProtonOrderCreateRequestV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION), requestId: uuid, packId,
}).strict();
export type CompanyProtonOrderCreateRequestV2 = z.infer<typeof CompanyProtonOrderCreateRequestV2Schema>;

export const CompanyProtonOrderV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION), companyId: uuid,
  orderId: uuid, packId, protons: positiveInteger,
  state: z.enum(["creating", "pending", "paid", "cancelled", "expired"]),
  credited: z.boolean(), checkoutUrl: trustedPayOSUrl.optional(),
}).strict().superRefine((value, context) => {
  if (value.credited && value.state !== "paid") {
    context.addIssue({ code: "custom", path: ["credited"], message: "only a verified paid order is credited" });
  }
  if (value.checkoutUrl !== undefined && value.state !== "pending") {
    context.addIssue({ code: "custom", path: ["checkoutUrl"], message: "only a pending order carries checkoutUrl" });
  }
});
export type CompanyProtonOrderV2 = z.infer<typeof CompanyProtonOrderV2Schema>;

const reservationCommon = {
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  reservationId: uuid,
  companyId: uuid,
  payer: z.object({ kind: z.literal("company"), companyId: uuid }).strict(),
  policyRevision: positiveInteger,
  ceilingMicroProtons: positiveMicroProtons,
  modelCeilingMicroProtons: positiveMicroProtons,
  computeSeconds: positiveInteger,
  state: z.enum(["reserved", "revoked", "closed"]),
  chargedMicroProtons: microProtons.nullable(),
};

export const CompanyFundingLegacyProjectScopeV2Schema = z.object({
  ...reservationCommon,
  scopeKind: z.literal("legacy_project"),
  actorPrincipal: uuid,
  projectId: uuid,
  audienceGeneration: positiveInteger,
}).strict().superRefine((value, context) => {
  if (value.payer.companyId !== value.companyId) {
    context.addIssue({ code: "custom", path: ["payer", "companyId"], message: "company pays its own reservation" });
  }
  if (value.modelCeilingMicroProtons > value.ceilingMicroProtons) {
    context.addIssue({ code: "custom", path: ["modelCeilingMicroProtons"], message: "model ceiling must fit the one company hold" });
  }
  if ((value.state === "closed") !== (value.chargedMicroProtons !== null)) {
    context.addIssue({ code: "custom", path: ["chargedMicroProtons"], message: "only a closed reservation carries a final charge" });
  }
  if (value.chargedMicroProtons !== null && value.chargedMicroProtons > value.ceilingMicroProtons) {
    context.addIssue({ code: "custom", path: ["chargedMicroProtons"], message: "final charge must fit the held ceiling" });
  }
});

export const CompanyFundingChannelScopeV2Schema = z.object({
  ...reservationCommon,
  scopeKind: z.literal("company_channel"),
  requesterPrincipal: uuid,
  requesterMembershipEpoch: positiveInteger,
  channelId: uuid,
  channelAdmissionGeneration: positiveInteger,
  taskId: uuid,
  agentPrincipal: uuid,
  authorityGeneration: positiveInteger,
  channelGeneration: positiveInteger,
  sourceGeneration: nonnegativeInteger,
  publicationScopeDigest: sha256,
  cloudAdmissionReservationId: uuid,
}).strict().superRefine((value, context) => {
  if (value.payer.companyId !== value.companyId) {
    context.addIssue({ code: "custom", path: ["payer", "companyId"], message: "company pays its own reservation" });
  }
  if (value.modelCeilingMicroProtons > value.ceilingMicroProtons) {
    context.addIssue({ code: "custom", path: ["modelCeilingMicroProtons"], message: "model ceiling must fit the one company hold" });
  }
  if ((value.state === "closed") !== (value.chargedMicroProtons !== null)) {
    context.addIssue({ code: "custom", path: ["chargedMicroProtons"], message: "only a closed reservation carries a final charge" });
  }
  if (value.chargedMicroProtons !== null && value.chargedMicroProtons > value.ceilingMicroProtons) {
    context.addIssue({ code: "custom", path: ["chargedMicroProtons"], message: "final charge must fit the held ceiling" });
  }
});

export const CompanyFundingReservationV2Schema = z.discriminatedUnion("scopeKind", [
  CompanyFundingLegacyProjectScopeV2Schema,
  CompanyFundingChannelScopeV2Schema,
]);
export type CompanyFundingReservationV2 = z.infer<typeof CompanyFundingReservationV2Schema>;

/** Dispatch names only the canonical task and bounded ceilings; scope and payer are server-derived. */
export const CompanyFundingReserveRequestV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION), taskId: uuid,
  modelCeilingMicroProtons: positiveMicroProtons, computeSeconds: positiveInteger,
}).strict();
export type CompanyFundingReserveRequestV2 = z.infer<typeof CompanyFundingReserveRequestV2Schema>;

export const CompanyFundingReserveReplayVectorSchema = z.object({
  first: CompanyFundingReserveRequestV2Schema,
  replay: CompanyFundingReserveRequestV2Schema,
  expected: z.enum(["new_task", "exact_replay", "conflict"]),
}).strict();
export type CompanyFundingReserveReplayOutcome = z.infer<typeof CompanyFundingReserveReplayVectorSchema>["expected"];
export function companyFundingReserveReplayOutcome(
  first: z.infer<typeof CompanyFundingReserveRequestV2Schema>,
  replay: z.infer<typeof CompanyFundingReserveRequestV2Schema>,
): CompanyFundingReserveReplayOutcome {
  if (first.taskId !== replay.taskId) return "new_task";
  return first.modelCeilingMicroProtons === replay.modelCeilingMicroProtons
    && first.computeSeconds === replay.computeSeconds ? "exact_replay" : "conflict";
}

export const CompanyFundingCheckRequestV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION), reservationId: uuid,
}).strict();
export type CompanyFundingCheckRequestV2 = z.infer<typeof CompanyFundingCheckRequestV2Schema>;

export const CompanyFundingModelReceiptV2Schema = z.object({
  requestKey,
  alias: z.literal("default"),
  state: z.enum(["known", "uncertain"]),
  chargedMicroProtons: microProtons,
}).strict();

export const CompanyFundingSettleRequestV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION),
  reservationId: uuid,
  receipts: z.array(CompanyFundingModelReceiptV2Schema).max(32),
  computeSeconds: nonnegativeInteger,
  idempotencyKey: requestKey,
}).strict().superRefine((value, context) => {
  if (new Set(value.receipts.map(receipt => receipt.requestKey)).size !== value.receipts.length) {
    context.addIssue({ code: "custom", path: ["receipts"], message: "model receipt request keys must be unique" });
  }
});
export type CompanyFundingSettleRequestV2 = z.infer<typeof CompanyFundingSettleRequestV2Schema>;

export const CompanyFundingSettlementV2Schema = z.object({
  schemaVersion: z.literal(COMPANY_FUNDING_SCHEMA_VERSION), reservationId: uuid,
  state: z.literal("closed"), chargedMicroProtons: microProtons, releasedMicroProtons: microProtons,
}).strict();
export type CompanyFundingSettlementV2 = z.infer<typeof CompanyFundingSettlementV2Schema>;

/** Internal accounting proof over the unchanged reservation and settlement wire objects. */
export const CompanyFundingSettlementAccountingV2Schema = z.object({
  reservation: CompanyFundingReservationV2Schema,
  settlement: CompanyFundingSettlementV2Schema,
}).strict().superRefine((value, context) => {
  if (value.reservation.reservationId !== value.settlement.reservationId) {
    context.addIssue({ code: "custom", path: ["settlement", "reservationId"], message: "settlement must name its reservation" });
  }
  if (value.reservation.state !== "closed"
    || value.reservation.chargedMicroProtons !== value.settlement.chargedMicroProtons) {
    context.addIssue({ code: "custom", path: ["settlement", "chargedMicroProtons"], message: "settlement charge must equal the closed reservation" });
  }
  const total = value.settlement.chargedMicroProtons + value.settlement.releasedMicroProtons;
  if (!Number.isSafeInteger(total) || total !== value.reservation.ceilingMicroProtons) {
    context.addIssue({ code: "custom", path: ["settlement", "releasedMicroProtons"], message: "charged plus released must equal the held ceiling" });
  }
  if (value.settlement.chargedMicroProtons > value.reservation.ceilingMicroProtons) {
    context.addIssue({ code: "custom", path: ["settlement", "chargedMicroProtons"], message: "settlement charge must not exceed the ceiling" });
  }
});
export type CompanyFundingSettlementAccountingV2 = z.infer<typeof CompanyFundingSettlementAccountingV2Schema>;

export const CompanyFundingCheckResponseV2Schema = z.union([
  CompanyFundingReservationV2Schema, CompanyFundingErrorSchema,
]);
export type CompanyFundingCheckResponseV2 = z.infer<typeof CompanyFundingCheckResponseV2Schema>;

export const CompanyAIGatewayGrantLeaseSchema = z.object({
  executorId: uuid, homeId: uuid, homeEpoch: positiveInteger, executorTerm: positiveInteger,
  leaseId: uuid, leaseExpiresAtMs: timestampMs,
}).strict();

/**
 * Closed gateway result for Company AI. Personal gateway results have neither
 * `grantProfile` nor organization owner/payer branches and therefore cannot
 * parse this object (or vice versa).
 */
export const CompanyAIGatewayGrantSchema = z.object({
  state: z.literal("active"),
  grantProfile: z.literal(COMPANY_AI_PROFILE),
  owner: z.object({ kind: z.literal("company"), companyId: uuid }).strict(),
  payer: z.object({ kind: z.literal("company_wallet"), companyId: uuid }).strict(),
  requesterPrincipal: uuid,
  taskId: uuid,
  agentPrincipal: uuid,
  reservationId: uuid,
  funding: z.literal("company_wallet"),
  scope: CompanyAIAnswerScopeSchema,
  lease: CompanyAIGatewayGrantLeaseSchema,
  expiresAt: timestampMs,
  aliases: z.tuple([z.literal("default")]),
  alias: z.literal("default"),
  model: z.literal("nguyet-thuc"),
  effort: z.enum(["low", "medium", "high"]),
  policyDigest: sha256,
  contextBudget: positiveInteger,
  outputBudget: positiveInteger,
  maxTurnMicroProtons: positiveMicroProtons,
  ceilingMicroProtons: positiveMicroProtons,
  tools: z.tuple([]),
}).strict().superRefine((value, context) => {
  if (value.owner.companyId !== value.payer.companyId || value.owner.companyId !== value.scope.companyId) {
    context.addIssue({ code: "custom", path: ["owner"], message: "owner, payer and answer scope must name one company" });
  }
  if (value.maxTurnMicroProtons > value.ceilingMicroProtons) {
    context.addIssue({ code: "custom", path: ["maxTurnMicroProtons"], message: "turn maximum must fit its reservation" });
  }
});
export type CompanyAIGatewayGrant = z.infer<typeof CompanyAIGatewayGrantSchema>;

export interface CompanyFundingNativeHandlers {
  wallet(companyId: string): Promise<CompanyWalletV2>;
  packs(companyId: string): Promise<CompanyProtonPackCatalogV2>;
  createOrder(companyId: string, input: CompanyProtonOrderCreateRequestV2): Promise<CompanyProtonOrderV2>;
  order(companyId: string, orderId: string): Promise<CompanyProtonOrderV2>;
  /** 2.1: an owner or admin moves their own Protons into the company wallet. */
  fundFromMember(companyId: string, input: CompanyMemberFundRequestV21): Promise<CompanyMemberFundV21>;
}

export interface CompanyFundingControllerHandlers {
  reserve(input: CompanyFundingReserveRequestV2): Promise<CompanyFundingReservationV2>;
  check(input: CompanyFundingCheckRequestV2): Promise<CompanyFundingCheckResponseV2>;
  settle(input: CompanyFundingSettleRequestV2): Promise<CompanyFundingSettlementV2>;
}

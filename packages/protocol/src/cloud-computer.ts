import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

const uuidSchema = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const userIdSchema = z.string().check(utf16Min(4)).check(utf16Max(1_024)).regex(/^@[!-9;-~]+:[!-~]+$/u);
const keyIdSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const signatureSchema = z.string().regex(/^[A-Za-z0-9_-]{86}$/u);
const b64uSha256Schema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const safePositiveIntegerSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const timestampSchema = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);

export const CloudOwnerBindingSchema = z.object({
  ownerUserId: userIdSchema,
  agentPrincipal: uuidSchema,
  computerId: uuidSchema,
}).strict();
export type CloudOwnerBinding = z.infer<typeof CloudOwnerBindingSchema>;

export const CloudSignedMetaSchema = z.object({
  requestId: uuidSchema,
  commandId: uuidSchema,
  signer: z.enum(["platform_controller", "cloud_workload", "owner_client"]),
  signerKeyId: keyIdSchema,
  sequence: safePositiveIntegerSchema,
  issuedAt: timestampSchema,
  expiresAt: timestampSchema,
  nonce: b64uSha256Schema,
  signature: signatureSchema,
}).strict();
export type CloudSignedMeta = z.infer<typeof CloudSignedMetaSchema>;

const ErasedStep = <S extends string>(scope: S) =>
  z.object({ scope: z.literal(scope), outcome: z.literal("erased"), erasedAt: timestampSchema }).strict();

export const CloudEraseReceiptSchema = z.object({
  requestId: uuidSchema,
  commandId: uuidSchema,
  binding: CloudOwnerBindingSchema,
  scope: z.enum(["agent_deletion", "account_deletion"]),
  outcome: z.literal("erased"),
  steps: z.tuple([
    ErasedStep("per_agent_disk"),
    ErasedStep("all_sealed_checkpoint_generations"),
    ErasedStep("all_snapshots"),
    ErasedStep("package_layers"),
    ErasedStep("retained_browser_session_store"),
  ]),
}).strict();

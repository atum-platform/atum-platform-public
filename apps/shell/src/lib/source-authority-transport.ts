import { createPublicKey, verify } from "node:crypto";
import { z } from "zod";
import { DeviceEnvelopeSchema, TurnGrantSchema, deviceSignedBytes } from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import { cloudBody, cloudReply } from "./matrix-cloud-domain.ts";
const safe = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
export const SourceAuthorityInput = z.object({ gate: z.enum(["google", "folders", "messages", "browser", "location", "team_spaces"]),
  expectedRevision: safe.nullable() }).strict();
export const SourceAuthorityReply = z.object({ profile: z.literal("atum.agent-source-authority/1"),
  ownerPrincipal: z.string().uuid(), agentPrincipal: z.string().uuid(), gate: SourceAuthorityInput.shape.gate,
  revision: safe, allowed: z.boolean() }).strict();
export function checkedAuthority(value: unknown, owner: string, agent: string, gate: string, expected: number | null) {
  const result = SourceAuthorityReply.safeParse(value);
  if (!result.success || result.data.ownerPrincipal !== owner || result.data.agentPrincipal !== agent
    || result.data.gate !== gate || (result.data.allowed && expected !== null && result.data.revision !== expected))
    throw new CloudAuthorityError(503, "store_unavailable");
  return result.data;
}
export const MacSourceFacts = z.object({ messages: z.enum(["ready", "needs_permission", "off"]),
  browser: z.enum(["ready", "needs_permission", "off"]), location: z.enum(["ready", "needs_permission", "off"]),
  folders: z.enum(["ready", "needs_permission", "off"]) }).strict();
export const FleetInput = z.object({ operation: z.enum(["connect", "refresh", "close"]), deviceServiceId: z.string().uuid(),
  connectionId: z.string().uuid(), connectionStartedAt: safe,
  presence: z.object({ connected: z.boolean(), lastSeenAt: safe }).strict(),
  sourceProtocol: z.literal(1).optional(), sources: MacSourceFacts.optional() }).strict()
  .refine(v => (v.sourceProtocol === undefined) === (v.sources === undefined));
/** Account identity comes from the executor binding, never from signed user-ID selectors. */
export async function controllerSourceAuthority(input: ControllerAuthorityInput & { request: Request }) {
  if (input.request.method !== "POST" || new URL(input.request.url).search) throw new CloudAuthorityError(400, "invalid");
  const body = SourceAuthorityInput.extend({ grant: DeviceEnvelopeSchema }).strict().safeParse(await cloudBody(input.request));
  if (!body.success || body.data.grant.type !== "TurnGrant") throw new CloudAuthorityError(400, "invalid");
  const grant = TurnGrantSchema.safeParse(body.data.grant.body);
  if (!grant.success || (!grant.data.invocationId && !grant.data.occurrenceId)) throw new CloudAuthorityError(400, "invalid");
  const binding = await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas, input.issuer, binding);
  if (!input.mas.userMatrixId) throw new CloudAuthorityError(503, "binding_invalid");
  const ownerUserId = await input.mas.userMatrixId({ issuer: input.issuer, masUser: binding.ownerMasUser });
  const agentUserId = await input.mas.userMatrixId({ issuer: input.issuer, masUser: binding.masUser });
  if (grant.data.agentPrincipal !== binding.agentPrincipal || grant.data.ownerUserId !== ownerUserId
    || grant.data.agentUserId !== agentUserId) throw new CloudAuthorityError(403, "wrong_owner");
  const key = z.object({ kid: z.string(), publicKey: z.string().regex(/^[A-Za-z0-9_-]{59}$/u) }).strict()
    .safeParse(await input.rpc("cloud_controller_source_key", { p_controller: input.controller,
      p_credential_digest: input.digest, p_executor: input.executor, p_kid: body.data.grant.kid }));
  if (!key.success || key.data.kid !== body.data.grant.kid) throw new CloudAuthorityError(403);
  let valid = false;
  try {
    const publicKey = createPublicKey({ key: Buffer.from(key.data.publicKey, "base64url"), format: "der", type: "spki" });
    valid = publicKey.asymmetricKeyType === "ed25519" && verify(null, deviceSignedBytes("TurnGrant", grant.data),
      publicKey, Buffer.from(body.data.grant.sig, "base64url"));
  } catch { /* malformed key/signature is a refusal */ }
  if (!valid) throw new CloudAuthorityError(403, "bad_signature");
  const value = await input.rpc("cloud_controller_source_authority", { p_controller: input.controller,
    p_credential_digest: input.digest, p_executor: input.executor, p_kid: body.data.grant.kid,
    p_grant: grant.data, p_gate: body.data.gate, p_expected_revision: body.data.expectedRevision });
  return cloudReply(checkedAuthority(value, binding.ownerPrincipal, binding.agentPrincipal,
    body.data.gate, body.data.expectedRevision));
}
export async function controllerFleet(input: ControllerAuthorityInput & { request: Request }) {
  if (input.request.method !== "POST" || new URL(input.request.url).search) throw new CloudAuthorityError(400, "invalid");
  const body = FleetInput.safeParse(await cloudBody(input.request));
  if (!body.success) throw new CloudAuthorityError(400, "invalid");
  const binding = await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas, input.issuer, binding);
  const result = z.object({ accepted: z.boolean() }).strict().safeParse(await input.rpc("cloud_controller_device_fleet", {
    p_controller: input.controller, p_credential_digest: input.digest, p_executor: input.executor, p_input: body.data }));
  if (!result.success) throw new CloudAuthorityError(503, "store_unavailable");
  return cloudReply(result.data);
}

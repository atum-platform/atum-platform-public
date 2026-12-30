import { createHash } from "node:crypto";
import { validPortableAssistantDefinition } from "./assistant-portability.ts";
import { CloudAuthorityError, cloudExecutionAuthority } from "./cloud-execution-authority.ts";
import { MatrixAuthorityError, type MasAuthority, type MatrixDiagnostics, type Rpc } from "./matrix-authority.ts";
import { unavailableReasonOf } from "./matrix-503-log.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const MAS_USER = /^[A-Za-z0-9]{1,64}$/;
const SOUL_BYTES = 65_536;
// JSON may escape every character as \uXXXX: six bytes each, plus the envelope.
const BODY_BYTES = SOUL_BYTES * 6 + 1024;
const LONE_SURROGATE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/;

export interface ControllerAuthorityInput {
  controller: string; digest: string; executor: string; issuer: string;
  rpc: Rpc; mas: MasAuthority; ownerAllowed(principal: string): boolean;
}

/** The credential's controller holds this cloud executor, for an allowlisted owner. */
export async function controllerCloudBinding(input: Omit<ControllerAuthorityInput, "mas">) {
  const binding = await cloudExecutionAuthority(input.rpc).controllerMasBinding(input.controller, input.digest, input.executor) as any;
  if (binding?.kind !== "cloud") throw new CloudAuthorityError(403);
  if (binding.issuer !== input.issuer || !UUID.test(binding.ownerPrincipal ?? "") || !UUID.test(binding.agentPrincipal ?? "")
    || !MAS_USER.test(binding.masUser ?? "") || !MAS_USER.test(binding.ownerMasUser ?? "")) throw new CloudAuthorityError(503, "binding_invalid");
  if (!input.ownerAllowed(binding.ownerPrincipal)) throw new CloudAuthorityError(403);
  return binding as { kind: "cloud"; issuer: string; ownerPrincipal: string; agentPrincipal: string; masUser: string;
    ownerMasUser: string; deviceId?: string; userId?: string };
}

/** Both MAS participants are active. Unknown provider status is never "active". */
export async function activeCloudParticipants(mas: Pick<MasAuthority, "userStatus">, issuer: string,
  binding: { ownerMasUser: string; masUser: string }, diagnostics?: { route: string; report: MatrixDiagnostics }) {
  const entries = [["owner", binding.ownerMasUser], ["agent", binding.masUser]] as const;
  const settled = await Promise.allSettled(
    entries.map(([, masUser]) => mas.userStatus({ issuer, masUser })),
  );
  for (let i = 0; i < entries.length; i++) {
    const [participant] = entries[i]!;
    const outcome = settled[i]!;
    if (outcome.status === "rejected") {
      diagnostics?.report("atum_cloud_participant_status", {
        route: diagnostics.route, participant, outcome: "failed", reason: unavailableReasonOf(outcome.reason),
      });
      throw outcome.reason;
    }
    const status = outcome.value;
    if (status === "locked" || status === "deactivated") throw new CloudAuthorityError(403);
    if (status !== "active") {
      diagnostics?.report("atum_cloud_participant_status", {
        route: diagnostics.route, participant, outcome: "invalid_status", reason: "binding_invalid",
      });
      throw new CloudAuthorityError(503, "binding_invalid");
    }
  }
}

type Outcome = "ok" | "saved" | "unchanged" | "conflict" | "invalid" | "missing" | "denied" | "unavailable";
const soulDigest = (soul: unknown) => typeof soul === "string" ? createHash("sha256").update(soul, "utf8").digest("hex").slice(0, 12) : "none";

/** One closed-code line per request: revisions and a 12-hex digest prefix, never the text or an ID. */
export function cloudDefinitionLogLine(fields: { op: "read" | "write"; outcome: Outcome; expected?: number | undefined;
  revision?: number | undefined; soul?: string | undefined }): string {
  const revision = (value: number | undefined) => Number.isSafeInteger(value) ? String(value) : "none";
  return `cloud_definition op=${fields.op} outcome=${fields.outcome}` + (fields.op === "write" ? ` expected=${revision(fields.expected)}` : "")
    + ` revision=${revision(fields.revision)} soul=${fields.soul ?? "none"}`;
}

function envelope(value: unknown, executor: string, agent: string) {
  const v = value as any;
  if (!v || typeof v !== "object" || Array.isArray(v) || Object.keys(v).sort().join(",") !== "agentPrincipal,definition,definitionRevision,executorId"
    || v.executorId !== executor || v.agentPrincipal !== agent || !Number.isSafeInteger(v.definitionRevision) || v.definitionRevision < 0
    || !(v.definition === null || validPortableAssistantDefinition(v.definition))) throw new CloudAuthorityError(503);
  return v as { executorId: string; agentPrincipal: string; definitionRevision: number; definition: { soul: string } | null };
}

function failure(error: unknown): [Response, Outcome] {
  const status = error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error.status : 503;
  if (status === 400) return [cloudReply({ error: "invalid" }, 400), "invalid"];
  if (status === 404) return [cloudReply({ error: "missing" }, 404), "missing"];
  if (status === 403) return [cloudFailure(new CloudAuthorityError(403)), "denied"];
  // A skill bundle or name the card's write refuses, a provider outage or a malformed
  // snapshot: the agent keeps its home copy and retries next turn.
  // It names the closed reason it already had (matrix-503-log.ts); matrixCloudController writes the one line.
  return [cloudFailure(new CloudAuthorityError(503, unavailableReasonOf(error)), true), "unavailable"];
}

export function instructionsInput(value: Record<string, unknown>): { expected: number; soul: string } {
  const { expectedDefinitionRevision: expected, soul } = value;
  if (Object.keys(value).sort().join(",") !== "expectedDefinitionRevision,soul" || !Number.isSafeInteger(expected) || Number(expected) < 0
    || typeof soul !== "string" || soul.trim() === "" || Buffer.byteLength(soul, "utf8") > SOUL_BYTES
    || soul.includes("\u0000") || LONE_SURROGATE.test(soul)) throw new CloudAuthorityError(400, "invalid");
  return { expected: Number(expected), soul };
}

/**
 * GET `executors/{id}/definition` and PUT `executors/{id}/definition/instructions`
 * (atum.cloud-execution/1.2 A5, A6). The agent's instructions are its one platform
 * definition's soul, the same record the owner's card edits; SQL (0213) re-authenticates the
 * credential, requires a live executor and an active assistant, and reuses the card's write.
 */
export async function controllerDefinition(input: ControllerAuthorityInput & { request: Request; write: boolean;
  log?: (line: string) => void }): Promise<Response> {
  const { controller, digest, executor, issuer, rpc, mas, request, write } = input;
  const log = input.log ?? ((line: string) => { console.info(line); });
  let expected: number | undefined, soul: string | undefined;
  try {
    // No query string, an executor UUID, and no body on the read.
    if (new URL(request.url).search || !UUID.test(executor) || !write && request.body !== null) throw new CloudAuthorityError(400, "invalid");
    if (write) ({ expected, soul } = instructionsInput(await cloudBody(request, BODY_BYTES)));
    const binding = await controllerCloudBinding(input);
    await activeCloudParticipants(mas, issuer, binding);
    if (!write) {
      const value = envelope(await rpc("cloud_controller_definition", { p_controller: controller, p_executor: executor,
        p_credential_digest: digest }), executor, binding.agentPrincipal);
      log(cloudDefinitionLogLine({ op: "read", outcome: "ok", revision: value.definitionRevision, soul: soulDigest(value.definition?.soul) }));
      return cloudReply(value);
    }
    const result = await rpc("cloud_controller_definition_soul", { p_controller: controller, p_executor: executor,
      p_credential_digest: digest, p_expected_definition_revision: expected, p_soul: soul }) as any;
    if (result && typeof result === "object" && !Array.isArray(result) && result.error === "revision_conflict") {
      if (Object.keys(result).sort().join(",") !== "definitionRevision,error" || !Number.isSafeInteger(result.definitionRevision)
        || result.definitionRevision < 0) throw new CloudAuthorityError(503);
      log(cloudDefinitionLogLine({ op: "write", outcome: "conflict", expected, revision: result.definitionRevision, soul: soulDigest(soul) }));
      return cloudReply({ error: "revision_conflict", definitionRevision: result.definitionRevision }, 409);
    }
    const value = envelope(result, executor, binding.agentPrincipal);
    if (value.definition?.soul !== soul) throw new CloudAuthorityError(503);
    log(cloudDefinitionLogLine({ op: "write", outcome: value.definitionRevision === expected ? "unchanged" : "saved", expected,
      revision: value.definitionRevision, soul: soulDigest(soul) }));
    return cloudReply(value);
  } catch (error) {
    const [response, outcome] = failure(error);
    log(cloudDefinitionLogLine({ op: write ? "write" : "read", outcome, expected, soul: write && soul !== undefined ? soulDigest(soul) : undefined }));
    return response;
  }
}

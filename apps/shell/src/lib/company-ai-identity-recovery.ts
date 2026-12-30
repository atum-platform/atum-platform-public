import type { CompanyAIRpc } from "./company-ai-identity.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
const OPERATOR = /^[A-Za-z0-9._@:+-]{1,128}$/u;
const MAS_USER = /^[A-Za-z0-9]{1,64}$/u;
const MATRIX_USER = /^@[!-9;-~]{1,255}:[!-~]{1,255}$/u;
const SESSION = /^[A-Za-z0-9]{1,255}$/u;

type ObjectValue = Record<string, unknown>;

const object = (value: unknown): value is ObjectValue =>
  value !== null && typeof value === "object" && !Array.isArray(value);

function exact(value: ObjectValue, keys: readonly string[]): boolean {
  const actual = Object.keys(value).sort();
  const expected = [...keys].sort();
  return actual.length === expected.length && actual.every((key, index) => key === expected[index]);
}

export interface CompanyAIIdentityRecoveryInput {
  operator: string;
  requestId: string;
  companyId: string;
  agentPrincipal: string;
  executorId: string;
  reason: string;
}

export interface CompanyAIIdentityRecoveryMas {
  userStatus(binding: { issuer: string; masUser: string }): Promise<"active" | "locked" | "deactivated">;
  userMatrixId?(binding: { issuer: string; masUser: string }): Promise<string>;
  personalSessionStatus?(sessionId: string): Promise<"active" | "revoked">;
}

interface RecoveryPreconditions {
  agentState: string;
  executorState: string;
  enrollmentState: string;
  trustState: string;
  leaseState: string;
  unresolvedSessionOperation: boolean;
  revokedOperation: boolean;
  bindingExact: boolean;
}

interface RecoveryPlan {
  state: "eligible" | "refused" | "replayed";
  assignmentEpoch: number;
  leaseGeneration: number;
  preconditions: RecoveryPreconditions;
  retained: ObjectValue;
  result: ObjectValue | null;
  issuer: string | null;
  masUser: string | null;
  matrixUser: string | null;
  sessionId: string | null;
}

export interface CompanyAIIdentityRecoveryReport {
  ok: boolean;
  state: "dry_run" | "applied" | "replayed" | "refused";
  code: string | null;
  assignmentEpoch: number;
  leaseGeneration: number;
  preconditions: RecoveryPreconditions;
  provider: {
    identity: "active" | "not_checked";
    matrixBinding: "matches" | "not_checked";
    session: "revoked" | "not_checked";
  };
  result: ObjectValue | null;
}

function args(input: CompanyAIIdentityRecoveryInput): Record<string, unknown> {
  if (!OPERATOR.test(input.operator) || input.operator.startsWith("migration:")
    || !UUID.test(input.requestId) || !UUID.test(input.companyId) || !UUID.test(input.agentPrincipal)
    || !UUID.test(input.executorId) || input.reason.length < 1 || input.reason.length > 500) {
    throw new Error("company_ai_recovery_invalid");
  }
  return {
    p_operator: input.operator,
    p_request: input.requestId,
    p_company: input.companyId,
    p_agent: input.agentPrincipal,
    p_executor: input.executorId,
    p_reason: input.reason,
  };
}

function parsePreconditions(value: unknown): RecoveryPreconditions {
  if (!object(value) || !exact(value, ["agentState", "executorState", "enrollmentState", "trustState",
    "leaseState", "unresolvedSessionOperation", "revokedOperation", "bindingExact"])
    || !["attention", "preparing", "ready", "paused"].includes(String(value.agentState))
    || !["creating", "active", "rotating", "revoking", "revoked"].includes(String(value.executorState))
    || typeof value.enrollmentState !== "string" || typeof value.trustState !== "string"
    || !["absent", "expired", "live"].includes(String(value.leaseState))
    || typeof value.unresolvedSessionOperation !== "boolean" || typeof value.revokedOperation !== "boolean"
    || typeof value.bindingExact !== "boolean") throw new Error("company_ai_recovery_plan_invalid");
  return value as unknown as RecoveryPreconditions;
}

function parsePlan(value: unknown, input: CompanyAIIdentityRecoveryInput, issuer: string): RecoveryPlan {
  if (!object(value) || !exact(value, ["schemaVersion", "state", "companyId", "agentPrincipal", "executorId",
    "assignmentEpoch", "leaseGeneration", "preconditions", "retained", "result", "_issuer", "_masUser",
    "_matrixUser", "_sessionId"]) || value.schemaVersion !== 1
    || !["eligible", "refused", "replayed"].includes(String(value.state))
    || value.companyId !== input.companyId || value.agentPrincipal !== input.agentPrincipal
    || value.executorId !== input.executorId || !Number.isSafeInteger(value.assignmentEpoch)
    || Number(value.assignmentEpoch) < 1 || !Number.isSafeInteger(value.leaseGeneration)
    || Number(value.leaseGeneration) < 1 || !object(value.retained)
    || !(value.result === null || object(value.result))) throw new Error("company_ai_recovery_plan_invalid");
  const state = value.state as RecoveryPlan["state"];
  if (state === "eligible") {
    if (value._issuer !== issuer || typeof value._masUser !== "string" || !MAS_USER.test(value._masUser)
      || typeof value._matrixUser !== "string" || !MATRIX_USER.test(value._matrixUser)
      || typeof value._sessionId !== "string" || !SESSION.test(value._sessionId)) {
      throw new Error("company_ai_recovery_plan_invalid");
    }
  } else if (value._issuer !== null || value._masUser !== null || value._matrixUser !== null || value._sessionId !== null) {
    throw new Error("company_ai_recovery_plan_invalid");
  }
  return {
    state,
    assignmentEpoch: Number(value.assignmentEpoch),
    leaseGeneration: Number(value.leaseGeneration),
    preconditions: parsePreconditions(value.preconditions),
    retained: value.retained,
    result: value.result as ObjectValue | null,
    issuer: value._issuer as string | null,
    masUser: value._masUser as string | null,
    matrixUser: value._matrixUser as string | null,
    sessionId: value._sessionId as string | null,
  };
}

function parseResult(value: unknown, input: CompanyAIIdentityRecoveryInput): ObjectValue {
  if (!object(value) || !exact(value, ["schemaVersion", "companyId", "agentPrincipal", "executorId",
    "assignmentEpoch", "leaseGeneration", "state", "retainedIdentity", "retainedHome",
    "retainedCustodyRows", "replayed"]) || value.schemaVersion !== 1 || value.companyId !== input.companyId
    || value.agentPrincipal !== input.agentPrincipal || value.executorId !== input.executorId
    || !Number.isSafeInteger(value.assignmentEpoch) || Number(value.assignmentEpoch) < 2
    || !Number.isSafeInteger(value.leaseGeneration) || Number(value.leaseGeneration) < 2
    || value.state !== "preparing" || value.retainedIdentity !== true || value.retainedHome !== true
    || !Number.isSafeInteger(value.retainedCustodyRows) || Number(value.retainedCustodyRows) < 1
    || typeof value.replayed !== "boolean") throw new Error("company_ai_recovery_result_invalid");
  return value;
}

/**
 * One exact operator recovery. MAS facts are derived here and are never sent to
 * SQL as caller assertions; SQL rechecks every database fence before mutation.
 */
export async function runCompanyAIIdentityRecovery(options: {
  input: CompanyAIIdentityRecoveryInput;
  apply: boolean;
  issuer: string;
  mas: CompanyAIIdentityRecoveryMas;
  rpc: CompanyAIRpc;
}): Promise<CompanyAIIdentityRecoveryReport> {
  const rpcArgs = args(options.input);
  const plan = parsePlan(await options.rpc("company_ai_identity_recovery_plan", rpcArgs), options.input, options.issuer);
  const base = {
    assignmentEpoch: plan.assignmentEpoch,
    leaseGeneration: plan.leaseGeneration,
    preconditions: plan.preconditions,
  };
  if (plan.state === "replayed") {
    if (!options.apply) return { ok: true, state: "replayed", code: null, ...base,
      provider: { identity: "not_checked", matrixBinding: "not_checked", session: "not_checked" },
      result: plan.result };
    const result = parseResult(await options.rpc("company_ai_identity_recover", rpcArgs), options.input);
    return { ok: true, state: "replayed", code: null,
      assignmentEpoch: Number(result.assignmentEpoch), leaseGeneration: Number(result.leaseGeneration),
      preconditions: plan.preconditions,
      provider: { identity: "not_checked", matrixBinding: "not_checked", session: "not_checked" }, result };
  }
  if (plan.state !== "eligible") return { ok: false, state: "refused", code: "database_preconditions",
    ...base, provider: { identity: "not_checked", matrixBinding: "not_checked", session: "not_checked" }, result: null };
  if (!plan.issuer || !plan.masUser || !plan.matrixUser || !plan.sessionId
    || !options.mas.userMatrixId || !options.mas.personalSessionStatus) {
    return { ok: false, state: "refused", code: "provider_check_unavailable", ...base,
      provider: { identity: "not_checked", matrixBinding: "not_checked", session: "not_checked" }, result: null };
  }
  const binding = { issuer: plan.issuer, masUser: plan.masUser };
  const status = await options.mas.userStatus(binding);
  if (status !== "active") return { ok: false, state: "refused", code: "provider_identity_inactive", ...base,
    provider: { identity: "not_checked", matrixBinding: "not_checked", session: "not_checked" }, result: null };
  const matrixUser = await options.mas.userMatrixId(binding);
  if (matrixUser !== plan.matrixUser) return { ok: false, state: "refused", code: "provider_identity_mismatch", ...base,
    provider: { identity: "active", matrixBinding: "not_checked", session: "not_checked" }, result: null };
  const session = await options.mas.personalSessionStatus(plan.sessionId);
  if (session !== "revoked") return { ok: false, state: "refused", code: "provider_session_not_revoked", ...base,
    provider: { identity: "active", matrixBinding: "matches", session: "not_checked" }, result: null };
  const provider = { identity: "active" as const, matrixBinding: "matches" as const, session: "revoked" as const };
  if (!options.apply) return { ok: true, state: "dry_run", code: null, ...base, provider, result: null };
  const result = parseResult(await options.rpc("company_ai_identity_recover", rpcArgs), options.input);
  return { ok: true, state: result.replayed === true ? "replayed" : "applied", code: null,
    assignmentEpoch: Number(result.assignmentEpoch), leaseGeneration: Number(result.leaseGeneration),
    preconditions: plan.preconditions, provider, result };
}

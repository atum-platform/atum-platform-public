import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import { cloudBody } from "./matrix-cloud-domain.ts";

/**
 * `POST /cloud/controller/executors/{executorId}/routines/commands` (atum.agent-routines/1.3).
 *
 * The agent (the cloud `cronjob` proxy) edits the same routines the owner sees. The shapes are closed in both
 * directions: a request that is not exactly one contract variant never reaches the RPC, and an RPC answer that
 * is not exactly one contract result is a 503 instead of being forwarded. Identity is the authenticated executor
 * binding; the body carries none and any extra key (owner, agent, cron, state, secret...) is simply not a variant.
 */
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const INSTANT = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?(?:Z|[+-][0-9]{2}(?::[0-9]{2})?)$/;
const LONE_SURROGATE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/;
const REQUEST_PROFILE = "atum.agent-routine-command/1";
const RESULT_PROFILE = "atum.agent-routine-command-result/1";
const OPERATIONS = ["list", "create", "update", "run", "delete", "import"] as const;
const IMPORT_JOBS = 16;
const HOME_JOB_ID = /^[A-Za-z0-9_-]{1,64}$/;
/** Instruction is at most 65,536 octets of text; JSON escaping can multiply that, so the body bound is wider. */
const BODY_LIMIT = 524_288;

export type RoutineCommandOperation = (typeof OPERATIONS)[number];
export interface RoutineCommand extends Record<string, unknown> { profile: typeof REQUEST_PROFILE; operation: RoutineCommandOperation }
export interface RoutineCommandResult extends Record<string, unknown> { profile: typeof RESULT_PROFILE; operation: RoutineCommandOperation }

const invalid = () => new CloudAuthorityError(400, "invalid");
const unavailable = () => new CloudAuthorityError(503, "store_unavailable");
const object = (value: unknown): value is Record<string, unknown> => !!value && typeof value === "object" && !Array.isArray(value);
const exact = (value: Record<string, unknown>, keys: readonly string[]) =>
  Object.keys(value).sort().join(",") === [...keys].sort().join(",");
const integer = (value: unknown, min: number, max = Number.MAX_SAFE_INTEGER): value is number =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= min && value <= max;
const text = (value: unknown, min: number, max: number): value is string =>
  typeof value === "string" && !LONE_SURROGATE.test(value) && [...value].length >= min && [...value].length <= max;

function scheduleValid(value: unknown): boolean {
  if (!object(value)) return false;
  const time = () => integer(value.hour, 0, 23) && integer(value.minute, 0, 59);
  switch (value.kind) {
    case "once": return exact(value, ["kind", "runAt"]) && typeof value.runAt === "string" && value.runAt.length >= 20
      && value.runAt.length <= 40 && INSTANT.test(value.runAt) && Number.isFinite(Date.parse(value.runAt));
    case "daily": return exact(value, ["kind", "hour", "minute"]) && time();
    case "weekly": return exact(value, ["kind", "hour", "minute", "weekdays"]) && time() && Array.isArray(value.weekdays)
      && value.weekdays.length >= 1 && value.weekdays.length <= 7 && new Set(value.weekdays).size === value.weekdays.length
      && value.weekdays.every(day => integer(day, 1, 7));
    case "monthly": return exact(value, ["kind", "day", "hour", "minute"]) && integer(value.day, 1, 28) && time();
    case "interval": return exact(value, ["kind", "everyHours"]) && integer(value.everyHours, 1, 8760);
    default: return false;
  }
}

const importDraftKeys = ["homeJobId", "title", "instruction", "schedule", "timezone", "notifications", "enableOnClear"];
const importUnsupportedKeys = ["homeJobId", "title", "unsupportedReason"];

/** One import draft is exactly a routine draft or an unsupported-job draft, never a mixture (1.3 `import_draft`). */
function importDraftValid(value: unknown): value is Record<string, unknown> & { homeJobId: string } {
  if (!object(value) || typeof value.homeJobId !== "string" || !HOME_JOB_ID.test(value.homeJobId)
    || !text(value.title, 1, 120) || !value.title.trim()) return false;
  if (exact(value, importUnsupportedKeys)) return text(value.unsupportedReason, 1, 400) && !!value.unsupportedReason.trim();
  return exact(value, importDraftKeys) && text(value.instruction, 1, 20_000) && !!value.instruction.trim()
    && Buffer.byteLength(value.instruction.trim(), "utf8") <= 65_536 && text(value.timezone, 1, 64)
    && typeof value.notifications === "boolean" && typeof value.enableOnClear === "boolean" && scheduleValid(value.schedule);
}

function importInput(value: Record<string, unknown>): RoutineCommand {
  if (!exact(value, ["profile", "operation", "requestId", "generation", "jobs"])
    || typeof value.requestId !== "string" || !UUID.test(value.requestId) || !integer(value.generation, 0)
    || !Array.isArray(value.jobs) || value.jobs.length < 1 || value.jobs.length > IMPORT_JOBS
    || !value.jobs.every(importDraftValid)
    || new Set(value.jobs.map(job => (job as { homeJobId: string }).homeJobId)).size !== value.jobs.length) throw invalid();
  return value as RoutineCommand;
}

/** The closed request: exactly one of the six contract variants. */
export function routineCommandInput(value: unknown): RoutineCommand {
  if (!object(value) || value.profile !== REQUEST_PROFILE || !OPERATIONS.includes(value.operation as RoutineCommandOperation)) throw invalid();
  const op = value.operation as RoutineCommandOperation;
  if (op === "import") return importInput(value);
  const definition = ["title", "instruction", "schedule", "timezone", "enabled", "notifications"];
  const keys = op === "list" ? ["profile", "operation"]
    : op === "create" ? ["profile", "operation", "requestId", ...definition]
      : op === "update" ? ["profile", "operation", "requestId", "routineId", "expectedRevision", ...definition]
        : ["profile", "operation", "requestId", "routineId", "expectedRevision"];
  if (!exact(value, keys)) throw invalid();
  if (op === "list") return value as RoutineCommand;
  if (typeof value.requestId !== "string" || !UUID.test(value.requestId)) throw invalid();
  if (op !== "create" && (typeof value.routineId !== "string" || !UUID.test(value.routineId) || !integer(value.expectedRevision, 1))) throw invalid();
  if (op === "create" || op === "update") {
    if (!text(value.title, 1, 120) || !value.title.trim() || !text(value.instruction, 1, 20_000) || !value.instruction.trim()
      || Buffer.byteLength(value.instruction.trim(), "utf8") > 65_536
      || !text(value.timezone, 1, 64) || typeof value.enabled !== "boolean" || typeof value.notifications !== "boolean"
      || !scheduleValid(value.schedule)) throw invalid();
  }
  return value as RoutineCommand;
}

function lastRunValid(value: unknown): boolean {
  if (value === null) return true;
  if (!object(value) || typeof value.occurrenceId !== "string" || !UUID.test(value.occurrenceId) || !integer(value.scheduledAt, 0)
    || !["claimed", "dispatched", "skipped", "completed"].includes(String(value.state))) return false;
  const optional = Object.keys(value).filter(key => !["occurrenceId", "scheduledAt", "state"].includes(key));
  return optional.every(key => key === "outcome" ? ["answered", "stopped", "failed", "uncertain"].includes(String(value.outcome))
    : key === "skipReason" && typeof value.skipReason === "string" && value.skipReason.length >= 1 && value.skipReason.length <= 64);
}

function routineValid(value: unknown): boolean {
  return object(value) && exact(value, ["id", "title", "instruction", "schedule", "timezone", "enabled", "notifications", "revision", "nextRunAt", "lastRun"])
    && typeof value.id === "string" && UUID.test(value.id) && text(value.title, 1, 120) && text(value.instruction, 1, 20_000)
    && scheduleValid(value.schedule) && text(value.timezone, 1, 64) && typeof value.enabled === "boolean"
    && typeof value.notifications === "boolean" && integer(value.revision, 1)
    && (value.nextRunAt === null || integer(value.nextRunAt, 0)) && lastRunValid(value.lastRun);
}

const REFUSALS = ["request_conflict", "legacy_schedules_present", "quota", "not_found", "denied"];

/** The import answer accounts for every draft sent exactly once: created, or skipped with a reason (1.3). */
function importResultValid(value: Record<string, unknown>, sent: readonly string[]): boolean {
  if (value.outcome === "refused") return exact(value, ["profile", "operation", "outcome", "reason"])
    && (value.reason === "request_conflict" || value.reason === "stale_generation");
  if (value.outcome === "error") return exact(value, ["profile", "operation", "outcome", "reason"])
    && (value.reason === "invalid" || value.reason === "unavailable");
  if (!exact(value, ["profile", "operation", "receiptId", "generation", "imported", "skipped"])
    || typeof value.receiptId !== "string" || !UUID.test(value.receiptId) || !integer(value.generation, 0)
    || !Array.isArray(value.imported) || !Array.isArray(value.skipped)) return false;
  const imported = value.imported.every(item => object(item) && exact(item, ["homeJobId", "routineId"])
    && typeof item.homeJobId === "string" && HOME_JOB_ID.test(item.homeJobId) && typeof item.routineId === "string" && UUID.test(item.routineId));
  const skipped = value.skipped.every(item => object(item) && exact(item, ["homeJobId", "reason", "note"])
    && typeof item.homeJobId === "string" && HOME_JOB_ID.test(item.homeJobId)
    && ["unsupported", "invalid", "quota"].includes(String(item.reason)) && text(item.note, 1, 400));
  if (!imported || !skipped) return false;
  const named = [...value.imported, ...value.skipped].map(item => (item as { homeJobId: string }).homeJobId).sort();
  return named.length === sent.length && named.every((id, index) => id === [...sent].sort()[index])
    && new Set((value.imported as Array<{ routineId: string }>).map(item => item.routineId)).size === value.imported.length;
}

/** The closed result for `operation`; anything else is the authority misbehaving (503), never forwarded. */
export function routineCommandResult(value: unknown, operation: RoutineCommandOperation, sentJobs: readonly string[] = []): RoutineCommandResult {
  if (!object(value) || value.profile !== RESULT_PROFILE || value.operation !== operation) throw unavailable();
  if (operation === "import") {
    if (!importResultValid(value, sentJobs)) throw unavailable();
    return value as RoutineCommandResult;
  }
  const ok = (() => {
    if (value.outcome === "refused") {
      if (typeof value.reason !== "string") return false;
      if (value.reason === "revision_conflict") return operation !== "list" && operation !== "create"
        && exact(value, ["profile", "operation", "outcome", "reason", "revision"]) && integer(value.revision, 1);
      if (!exact(value, ["profile", "operation", "outcome", "reason"])) return false;
      if (value.reason === "unsupported_schedule") return operation === "create" || operation === "update";
      return REFUSALS.includes(value.reason);
    }
    if (value.outcome === "error") return exact(value, ["profile", "operation", "outcome", "reason"])
      && (value.reason === "invalid" || value.reason === "unavailable");
    if (operation === "list") return exact(value, ["profile", "operation", "serverTime", "legacyState", "routines"])
      && integer(value.serverTime, 0) && ["unknown", "clear", "present"].includes(String(value.legacyState))
      && Array.isArray(value.routines) && value.routines.length <= 64 && value.routines.every(routineValid)
      && new Set(value.routines.map(routine => (routine as { id: string }).id)).size === value.routines.length;
    if (operation === "delete") return exact(value, ["profile", "operation", "outcome", "routineId", "revision"])
      && value.outcome === "deleted" && typeof value.routineId === "string" && UUID.test(value.routineId) && integer(value.revision, 1);
    return exact(value, ["profile", "operation", "routine"]) && routineValid(value.routine);
  })();
  if (!ok) throw unavailable();
  return value as RoutineCommandResult;
}

/** `error` results carry a closed reason on a 4xx/5xx; a command outcome or refusal is a 200. */
export function routineCommandStatus(result: RoutineCommandResult): number {
  return result.outcome !== "error" ? 200 : result.reason === "invalid" ? 400 : 503;
}

export async function controllerRoutineCommand(input: ControllerAuthorityInput & { request: Request }) {
  if (input.request.method !== "POST" || new URL(input.request.url).search || !UUID.test(input.executor)) throw invalid();
  const command = routineCommandInput(await cloudBody(input.request, BODY_LIMIT));
  const binding = await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas, input.issuer, binding);
  const sentJobs = command.operation === "import" ? (command.jobs as Array<{ homeJobId: string }>).map(job => job.homeJobId) : [];
  return routineCommandResult(await input.rpc(command.operation === "import" ? "cloud_controller_agent_routine_import" : "cloud_controller_agent_routine_command", {
    p_controller: input.controller, p_executor: input.executor, p_credential_digest: input.digest, p_input: command,
  }), command.operation, sentJobs);
}

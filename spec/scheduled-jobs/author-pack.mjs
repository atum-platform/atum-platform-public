#!/usr/bin/env node
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const family = dirname(fileURLToPath(import.meta.url));
const root = join(family, "v1");
const check = process.argv.includes("--check");
const object = required => ({ type: "object", required, optional: {}, additional: false });
const ref = name => ({ ref: name });
const nullable = schema => ({ anyOf: [schema, { type: "null" }] });
const json = value => `${JSON.stringify(value, null, 2)}\n`;
const id = "ar_22800000000040008000000000000005";
const routine = "22800000-0000-4000-8000-000000000005";
const agent = "22800000-0000-4000-8000-000000000004";
const sha = "a".repeat(64);

const schedule = {
  anyOf: [
    object({ kind: { const: "once" }, run_at: ref("instant"), display: ref("display") }),
    object({ kind: { const: "interval" }, minutes: { type: "integer", min: 1, max: 525600 }, display: ref("display") }),
    object({ kind: { const: "cron" }, expr: { type: "string", min: 9, max: 160 }, display: ref("display") }),
  ],
};
const routineSchedule = {
  anyOf: [
    object({ kind: { const: "once" }, runAt: ref("instant") }),
    object({ kind: { const: "daily" }, hour: ref("hour"), minute: ref("minute") }),
    object({ kind: { const: "weekly" }, hour: ref("hour"), minute: ref("minute"), weekdays: { type: "array", min: 1, max: 7, unique: true, items: { type: "integer", min: 1, max: 7 } } }),
    object({ kind: { const: "monthly" }, day: { type: "integer", min: 1, max: 28 }, hour: ref("hour"), minute: ref("minute") }),
  ],
};
const types = {
  uuid: { type: "string", pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" },
  sha256: { type: "string", pattern: "[a-f0-9]{64}" },
  job_id: { type: "string", min: 1, max: 64, pattern: "[A-Za-z0-9][A-Za-z0-9_-]*" },
  instant: { type: "string", min: 20, max: 40 },
  display: { type: "string", min: 1, max: 160 },
  hour: { type: "integer", min: 0, max: 23 },
  minute: { type: "integer", min: 0, max: 59 },
  millis: { type: "integer", min: 0, max: 9007199254740991 },
  nullable_millis: nullable(ref("millis")),
  schedule,
  routine_schedule: routineSchedule,
  native_definition: object({
    id: ref("job_id"), name: { type: "string", min: 1, max: 120 }, prompt: { type: "string", min: 1, max: 20000 },
    skills: { type: "array", min: 0, max: 32, unique: true, items: { type: "string", min: 1, max: 128 } },
    skill: nullable({ type: "string", min: 1, max: 128 }), model: nullable({ type: "string", min: 1, max: 256 }),
    provider: nullable({ type: "string", min: 1, max: 128 }), base_url: nullable({ type: "string", min: 1, max: 4096 }),
    script: nullable({ type: "string", min: 1, max: 65536 }), no_agent: { type: "boolean" },
    monitor_script: nullable({ type: "string", min: 1, max: 65536 }), monitor_url: nullable({ type: "string", min: 1, max: 4096 }),
    context_from: nullable({ type: "array", min: 0, max: 32, unique: true, items: ref("job_id") }), schedule: ref("schedule"),
    schedule_display: ref("display"), repeat: object({ times: nullable({ type: "integer", min: 1, max: 9007199254740991 }), completed: { const: 0 } }),
    deliver: { const: "origin" }, origin: object({ platform: { const: "atum" }, kind: { const: "managed_job" }, job_id: ref("job_id") }),
    enabled_toolsets: nullable({ type: "array", min: 0, max: 64, unique: true, items: { type: "string", min: 1, max: 128 } }),
    workdir: nullable({ type: "string", min: 1, max: 4096 }), attach_to_session: { const: false },
    reasoning_effort: nullable({ enum: ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"] }),
    failure_deliver: nullable({ type: "string", min: 1, max: 4096 }), interpreter: nullable({ type: "string", min: 1, max: 4096 }),
  }),
  atum_extension: object({
    profile: { const: "atum.managed-job-extension/1" }, source: object({ kind: { const: "routine" }, routineId: ref("uuid") }),
    creator: object({ kind: { enum: ["user", "system", "import"] }, templateKey: nullable({ type: "string", min: 1, max: 32 }), originalHomeJobId: nullable(ref("job_id")) }),
    routine: object({ schedule: ref("routine_schedule"), timezone: { type: "string", min: 1, max: 64 }, notifications: { type: "boolean" } }),
    execution: object({ class: { const: "agent_turn" }, budgetClass: { const: "scheduled_occurrence" }, audiencePolicyRef: { const: "agent-room/current" }, sourcePolicyRef: { const: "agent-runtime/current" } }),
  }),
  definition: object({ jobId: ref("job_id"), definitionRevision: { type: "integer", min: 1, max: 9007199254740991 }, definitionDigest: ref("sha256"), nativeDefinition: ref("native_definition"), atumExtension: ref("atum_extension") }),
  runtime: object({
    enabled: { type: "boolean" }, state: { enum: ["scheduled", "paused", "completed"] }, scheduledNextRunAt: ref("nullable_millis"),
    manualRunAt: ref("nullable_millis"), nextOccurrenceAt: ref("nullable_millis"), nextTrigger: nullable({ enum: ["scheduled", "manual"] }),
  }),
  job: object({
    jobId: ref("job_id"), definitionRevision: { type: "integer", min: 1, max: 9007199254740991 }, definitionDigest: ref("sha256"),
    nativeDefinition: ref("native_definition"), atumExtension: ref("atum_extension"), executionGeneration: { const: 0 },
    clockState: { const: "projection_only" }, runtime: ref("runtime"),
  }),
  snapshot: object({ profile: { const: "atum.controller-jobs/1" }, agentPrincipal: ref("uuid"), legacyState: { enum: ["unknown", "clear", "present"] }, jobs: { type: "array", min: 0, max: 64, unique: true, items: ref("job") } }),
  resolve_request: object({ profile: { const: "atum.controller-job-resolve/1" }, jobId: ref("job_id"), definitionRevision: { type: "integer", min: 1, max: 9007199254740991 }, definitionDigest: ref("sha256") }),
  definition_response: object({ profile: { const: "atum.controller-job-definition/1" }, agentPrincipal: ref("uuid"), jobId: ref("job_id"), definitionRevision: { type: "integer", min: 1, max: 9007199254740991 }, definitionDigest: ref("sha256"), nativeDefinition: ref("native_definition"), atumExtension: ref("atum_extension") }),
};

const nativeDefinition = {
  id, name: "Morning brief", prompt: "Summarize my priorities.", skills: [], skill: null, model: null, provider: null,
  base_url: null, script: null, no_agent: false, monitor_script: null, monitor_url: null, context_from: null,
  schedule: { kind: "cron", expr: "30 9 * * *", display: "daily at 09:30" }, schedule_display: "daily at 09:30",
  repeat: { times: null, completed: 0 }, deliver: "origin", origin: { platform: "atum", kind: "managed_job", job_id: id },
  enabled_toolsets: null, workdir: null, attach_to_session: false, reasoning_effort: null, failure_deliver: null, interpreter: null,
};
const atumExtension = {
  profile: "atum.managed-job-extension/1", source: { kind: "routine", routineId: routine },
  creator: { kind: "system", templateKey: "hoi_tham", originalHomeJobId: null },
  routine: { schedule: { kind: "daily", hour: 9, minute: 30 }, timezone: "America/New_York", notifications: true },
  execution: { class: "agent_turn", budgetClass: "scheduled_occurrence", audiencePolicyRef: "agent-room/current", sourcePolicyRef: "agent-runtime/current" },
};
const definition = { jobId: id, definitionRevision: 3, definitionDigest: sha, nativeDefinition, atumExtension };
const fixtures = new Map([
  ["fixtures/controller-jobs.snapshot.json", { profile: "atum.controller-jobs/1", agentPrincipal: agent, legacyState: "clear", jobs: [{ ...definition, executionGeneration: 0, clockState: "projection_only", runtime: { enabled: true, state: "scheduled", scheduledNextRunAt: 1800000000000, manualRunAt: 1799999000000, nextOccurrenceAt: 1799999000000, nextTrigger: "manual" } }] }],
  ["fixtures/controller-job-resolve.request.json", { profile: "atum.controller-job-resolve/1", jobId: id, definitionRevision: 3, definitionDigest: sha }],
  ["fixtures/controller-job-definition.response.json", { profile: "atum.controller-job-definition/1", agentPrincipal: agent, ...definition }],
  ["fixtures/controller-jobs-armed-rejected.snapshot.json", { profile: "atum.controller-jobs/1", agentPrincipal: agent, legacyState: "clear", jobs: [{ ...definition, executionGeneration: 1, clockState: "armed", runtime: { enabled: true, state: "scheduled", scheduledNextRunAt: 1800000000000, manualRunAt: null, nextOccurrenceAt: 1800000000000, nextTrigger: "scheduled" } }] }],
]);
const contract = {
  contract_id: "atum.scheduled-jobs", version: 1, status: "frozen", protocol_release: "0.7.67",
  row: "Owner 2026-11-01 scheduling N3: lossless Hermes v0.22.5 job definitions with an inactive platform projection",
  upstream: { repository: "NousResearch/hermes-agent", version: "v0.22.5", branch: "integrate/hermes-v0.22.5", schema: "cron/jobs.py create_job and stored schedule fields" },
  compatibility: { rule: "additive controller routes; existing routine CRUD, occurrence claims and scheduler authority are unchanged", clock: "executionGeneration zero and clockState projection_only cannot arm or fire a second clock" },
  directions: {
    provider_to_controller: { forbidden_fields: ["*credential*", "*password*", "*secret*", "*token*", "apiKey", "api_key"] },
    controller_to_provider: { forbidden_fields: ["owner", "ownerPrincipal", "assistantId", "agentPrincipal", "*credential*", "*password*", "*secret*", "*token*", "apiKey", "api_key"] },
  },
  routes: { native_base: "/api/matrix/v1/cloud/controller", operations: {
    "GET /executors/{executorId}/jobs": [null, "controller-jobs.snapshot"],
    "POST /executors/{executorId}/jobs/resolve": ["controller-job.resolve", "controller-job.definition"],
  } },
  types,
  messages: {
    "controller-jobs.snapshot": { direction: "provider_to_controller", schema: ref("snapshot") },
    "controller-job.resolve": { direction: "controller_to_provider", schema: ref("resolve_request") },
    "controller-job.definition": { direction: "provider_to_controller", schema: ref("definition_response") },
  },
  semantics: {
    identity: "jobId equals nativeDefinition.id and nativeDefinition.origin.job_id",
    nextOccurrence: "nextOccurrenceAt is the earlier non-null scheduledNextRunAt/manualRunAt; ties are manual",
    schedule: "the original routine schedule and IANA timezone remain in atumExtension while the native schedule uses Hermes cron/once/interval fields",
    manualRun: "a manual request does not alter scheduledNextRunAt or definitionRevision",
  },
  invariants: [],
  fixtures: [
    { file: "fixtures/controller-jobs.snapshot.json", message: "controller-jobs.snapshot", expect: "accept" },
    { file: "fixtures/controller-job-resolve.request.json", message: "controller-job.resolve", expect: "accept" },
    { file: "fixtures/controller-job-definition.response.json", message: "controller-job.definition", expect: "accept" },
    { file: "fixtures/controller-jobs-armed-rejected.snapshot.json", message: "controller-jobs.snapshot", expect: "reject", violation: "const" },
  ],
};
contract.pack_files = ["README.md", "contract.json", ...fixtures.keys()].sort();
const readme = `# Scheduled jobs v1\n\nThis pack freezes N3's projection of owner-visible routines into the definition-bearing fields of Hermes v0.22.5 \`cron/jobs.py\`. The original routine schedule and timezone remain in the Atum extension, while the native schedule is ready for Hermes execution. Definition revisions are immutable and resolvable by ID, revision and digest.\n\nThe platform is still the only clock. Every projected job has \`executionGeneration: 0\` and \`clockState: projection_only\`; these routes cannot arm, claim or execute it. Existing routine CRUD, manual-run requests and occurrence claims are unchanged.\n\nProtocol release: \`@atum/protocol\` 0.7.67.\n`;
const generated = new Map([["README.md", readme], ["contract.json", json(contract)], ...[...fixtures].map(([file, body]) => [file, json(body)])]);
const digestBody = () => {
  const digest = createHash("sha256");
  for (const relative of contract.pack_files) {
    const name = Buffer.from(relative, "utf8");
    const body = Buffer.from(generated.get(relative), "utf8");
    const nameLength = Buffer.alloc(4); nameLength.writeUInt32BE(name.length);
    const bodyLength = Buffer.alloc(8); bodyLength.writeBigUInt64BE(BigInt(body.length));
    digest.update(nameLength).update(name).update(bodyLength).update(body);
  }
  return `${digest.digest("hex")}\n`;
};

if (check) {
  for (const [relative, body] of generated) {
    if (!existsSync(join(root, relative)) || readFileSync(join(root, relative), "utf8") !== body) throw new Error(`scheduled jobs pack drift: ${relative}`);
  }
  if (readFileSync(join(root, "PINNED-SHA256"), "utf8") !== digestBody()) throw new Error("scheduled jobs pack pin drift");
  console.log("scheduled jobs pack is current");
} else {
  rmSync(root, { recursive: true, force: true });
  for (const [relative, body] of generated) {
    const path = join(root, relative); mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, body);
  }
  writeFileSync(join(root, "PINNED-SHA256"), digestBody());
  console.log(`authored ${root}`);
}

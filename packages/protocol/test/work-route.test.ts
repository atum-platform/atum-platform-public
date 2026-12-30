import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  WORK_ADMISSION_ERRORS,
  WORK_CALL_MESSAGE_MAX_CODE_POINTS,
  WORK_DEFERRED_TOOLS,
  WORK_DERIVED_TITLE_MAX_CODE_POINTS,
  WORK_ENTITLED_AGENTS_MAX,
  WORK_GATE_PATH,
  WORK_GRANT_RANDOM_BYTES,
  WORK_LIST_MAX_THREADS,
  WORK_PROVISIONAL,
  WORK_READ_PASSTHROUGH_MAX_ENCODED_BYTES,
  WORK_REQUEST_BODY_MAX_BYTES,
  WORK_ROUTE_SURFACE_ID,
  WORK_SYNC_PAGE_CHANGES_MAX,
  WORK_TASK_MAX_CODE_POINTS,
  WORK_TERMINAL_THREAD_STATUSES,
  WORK_THREAD_ID_PREFIX,
  WORK_TOOLS,
  WORK_WAIT_ANSWER_MAX_MS,
  WORK_WAIT_MAX_MS,
  WorkAgentEnrollmentSchema,
  WorkEnrollmentFactsSchema,
  WorkGateErrorSchema,
  WorkGrantCarrySchema,
  WorkGrantRecordSchema,
  WorkInterruptResultSchema,
  WorkLaunchResultSchema,
  WorkListResultSchema,
  WorkMacEventSchema,
  WorkReadResultSchema,
  WorkReceiptSchema,
  WorkRequestResultSchema,
  WorkRpcRequestSchema,
  WorkSyncAckSchema,
  WorkSyncPageSchema,
  WorkSyncPullSchema,
  WorkT3LaunchCallSchema,
  WorkToolsCallRequestSchema,
  WorkWaitResultSchema,
  workDeadline,
  workEntitlementsFresh,
  workExpectedThreadId,
  workGateIdMatchesRecord,
  workOwnerEventAge,
  workParamsHash,
  workResultIsError,
} from "../src/work-route.js";

const pack = new URL("../../../spec/work-route/v1/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));

interface Fixture { file: string; message?: string; machine?: string; expect: "accept" | "reject" }
const contract = load("contract.json") as { fixtures: Fixture[]; parameters: Record<string, unknown>; admission_errors: Array<{ type: string; status: number }> };

const schemas = {
  "work.tools_call.request": WorkToolsCallRequestSchema,
  "work.rpc.request": WorkRpcRequestSchema,
  "work.launch.result": WorkLaunchResultSchema,
  "work.request.result": WorkRequestResultSchema,
  "work.interrupt.result": WorkInterruptResultSchema,
  "work.read.result": WorkReadResultSchema,
  "work.wait.result": WorkWaitResultSchema,
  "work.list.result": WorkListResultSchema,
  "work.gate.error": WorkGateErrorSchema,
  "work.t3.launch_call": WorkT3LaunchCallSchema,
  "work.receipt": WorkReceiptSchema,
  "work.grant.record": WorkGrantRecordSchema,
  "work.grant.carry": WorkGrantCarrySchema,
  "work.agent.enrollment": WorkAgentEnrollmentSchema,
  "work.enrollment.facts": WorkEnrollmentFactsSchema,
  "work.sync.pull": WorkSyncPullSchema,
  "work.sync.page": WorkSyncPageSchema,
  "work.sync.ack": WorkSyncAckSchema,
  "work.mac.event": WorkMacEventSchema,
} as const;

describe("work-route consumer conformance", () => {
  for (const fixture of contract.fixtures.filter(entry => entry.message && entry.message in schemas)) {
    it(`${fixture.expect}: ${fixture.file}`, () => {
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema.safeParse(load(fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }

  it("mirrors every non-vector message of the pack", () => {
    const messages = new Set(contract.fixtures.filter(entry => entry.message).map(entry => entry.message as string));
    for (const name of messages) {
      if (name.startsWith("work.vector.")) continue;
      expect(name in schemas, `${name} has a mirror`).toBe(true);
    }
  });

  it("keeps the declared parameters aligned with the mirror", () => {
    expect(contract.parameters).toMatchObject({
      tools: [...WORK_TOOLS],
      deferred_tools: [...WORK_DEFERRED_TOOLS],
      surface_id: WORK_ROUTE_SURFACE_ID,
      gate_path: WORK_GATE_PATH,
      wait_max_milliseconds: WORK_WAIT_MAX_MS,
      wait_answer_max_milliseconds: WORK_WAIT_ANSWER_MAX_MS,
      request_body_max_bytes: WORK_REQUEST_BODY_MAX_BYTES,
      task_max_code_points: WORK_TASK_MAX_CODE_POINTS,
      derived_title_max_code_points: WORK_DERIVED_TITLE_MAX_CODE_POINTS,
      call_message_max_code_points: WORK_CALL_MESSAGE_MAX_CODE_POINTS,
      read_passthrough_max_encoded_bytes: WORK_READ_PASSTHROUGH_MAX_ENCODED_BYTES,
      list_max_threads: WORK_LIST_MAX_THREADS,
      grant_random_bytes: WORK_GRANT_RANDOM_BYTES,
      entitled_agents_max: WORK_ENTITLED_AGENTS_MAX,
      sync_page_changes_max: WORK_SYNC_PAGE_CHANGES_MAX,
      thread_id_prefix: WORK_THREAD_ID_PREFIX,
      terminal_thread_statuses: [...WORK_TERMINAL_THREAD_STATUSES],
      launch_deadline_seconds: WORK_PROVISIONAL.launchDeadlineSeconds,
      clock_skew_tolerance_seconds: WORK_PROVISIONAL.clockSkewToleranceSeconds,
      owner_event_max_age_seconds: WORK_PROVISIONAL.ownerEventMaxAgeSeconds,
      entitlement_freshness_bound_seconds: WORK_PROVISIONAL.entitlementFreshnessBoundSeconds,
      entitlement_sync_interval_seconds: WORK_PROVISIONAL.entitlementSyncIntervalSeconds,
      grant_lifetime_seconds: WORK_PROVISIONAL.grantLifetimeSeconds,
      socket_path_max_bytes: WORK_PROVISIONAL.socketPathMaxBytes,
      assertion_session_duration_seconds: WORK_PROVISIONAL.assertionSessionDurationSeconds,
    });
    expect(WORK_ADMISSION_ERRORS.map(entry => ({ ...entry }))).toEqual(contract.admission_errors.map(({ type, status }) => ({ type, status })));
  });

  it("derives the plan's identifiers on the vectors", () => {
    const thread = load("fixtures/vector-thread-id.accept.json");
    expect(workExpectedThreadId(thread.t3SessionId, thread.requestId)).toBe(thread.threadId);
    const params = load("fixtures/vector-params-hash.accept.json");
    expect(workParamsHash(params.projectId, params.task, params.ownerEvent)).toBe(params.paramsHash);
  });

  it("applies the reference rules on the vectors", () => {
    for (const fixture of contract.fixtures.filter(entry => entry.expect === "accept")) {
      const body = load(fixture.file);
      if (fixture.message === "work.vector.freshness") {
        expect(workEntitlementsFresh(body.ageSeconds, body.headRegressed, body.boundSeconds) ? "fresh" : "stale", fixture.file).toBe(body.expect);
      } else if (fixture.message === "work.vector.owner_event_age") {
        expect(workOwnerEventAge(body.ageSeconds, body.maxAgeSeconds, body.skewSeconds), fixture.file).toBe(body.expect);
      } else if (fixture.message === "work.vector.deadline") {
        expect(workDeadline(body.notAfterMinusNowSeconds, body.launchDeadlineSeconds, body.skewSeconds), fixture.file).toBe(body.expect);
      }
    }
  });

  it("flags errors on every class but ok, accepted, none and pending", () => {
    for (const fixture of contract.fixtures.filter(entry => entry.expect === "accept" && entry.message?.endsWith(".result"))) {
      const body = load(fixture.file);
      expect(workResultIsError(body.structuredContent.class), fixture.file).toBe(body.isError);
    }
  });

  it("trusts a reply only from the recorded Mac, never from an older epoch", () => {
    const record = { deviceServiceId: "67000000-0000-4000-8000-0000000000d1", accountId: "67000000-0000-4000-8000-0000000000a1", routeEpoch: 3 };
    expect(workGateIdMatchesRecord({ ...record }, record)).toBe(true);
    expect(workGateIdMatchesRecord({ ...record, routeEpoch: 4 }, record)).toBe(true);
    expect(workGateIdMatchesRecord({ ...record, routeEpoch: 2 }, record)).toBe(false);
    expect(workGateIdMatchesRecord({ ...record, accountId: "67000000-0000-4000-8000-0000000000a2" }, record)).toBe(false);
  });
});

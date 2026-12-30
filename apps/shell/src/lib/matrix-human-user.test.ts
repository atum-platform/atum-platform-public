import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { matrixHumanUserRecorder, type MatrixHumanUserFailure } from "./matrix-human-user.ts";

const owner = { issuer: "https://mas.example/", subject: "01J9ZQ4X7T3H2K5M8N0P6R1S4V", principal: "17700000-0000-4000-8000-000000000001" };
const other = { issuer: "https://mas.example/", subject: "01J9ZQ4X7T3H2K5M8N0P6R1S4W", principal: "17700000-0000-4000-8000-000000000002" };
const matrixUser = "@user-0123456789abcdef0123456789abcdef:atum.example";

function fixture(options: {
  recorded?: unknown;
  matrixId?: (binding: { issuer: string; masUser: string }) => Promise<string>;
  record?: (args: Record<string, unknown>) => Promise<unknown>;
  stateError?: Error;
  withoutMas?: boolean;
  waitMs?: number;
  maxEntries?: number;
} = {}) {
  const calls: Array<{ name: string; args: unknown }> = [];
  const reports: MatrixHumanUserFailure[] = [];
  let clock = 1_000_000;
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_human_user_recorded") {
      if (options.stateError) throw options.stateError;
      return Object.hasOwn(options, "recorded") ? options.recorded : false;
    }
    if (name === "matrix_human_user_record")
      return options.record ? options.record(args) : { matrixUser: args.p_matrix_user, replayed: false };
    throw new Error(`unexpected ${name}`);
  };
  const mas = options.withoutMas ? {} : {
    async userMatrixId(binding: { issuer: string; masUser: string }) {
      calls.push({ name: "userMatrixId", args: binding });
      return options.matrixId ? options.matrixId(binding) : matrixUser;
    },
  };
  const record = matrixHumanUserRecorder(rpc, mas, {
    waitMs: options.waitMs ?? 1000, retryAfterMs: 60_000,
    ...(options.maxEntries === undefined ? {} : { maxEntries: options.maxEntries }),
    now: () => clock, report: reason => { reports.push(reason); },
  });
  return { calls, reports, record, advance: (ms: number) => { clock += ms; } };
}

test("records a person's own Matrix ID from MAS for the resolved owner, once", async () => {
  const f = fixture();
  await f.record(owner);
  assert.deepEqual(f.calls, [
    { name: "matrix_human_user_recorded", args: { p_owner: owner.principal } },
    { name: "userMatrixId", args: { issuer: owner.issuer, masUser: owner.subject } },
    { name: "matrix_human_user_record", args: {
      p_owner: owner.principal, p_issuer: owner.issuer, p_mas_user: owner.subject, p_matrix_user: matrixUser } },
  ]);
  await f.record(owner);
  await f.record(owner);
  assert.equal(f.calls.length, 3, "a recorded person costs this process nothing again");
  assert.deepEqual(f.reports, []);
});

test("an ID already recorded is never read from MAS again", async () => {
  const f = fixture({ recorded: true });
  await f.record(owner);
  await f.record(owner);
  assert.deepEqual(f.calls, [{ name: "matrix_human_user_recorded", args: { p_owner: owner.principal } }]);
});

test("without a MAS user reader nothing is asked of the database or MAS", async () => {
  const f = fixture({ withoutMas: true });
  await f.record(owner);
  assert.deepEqual(f.calls, []);
});

test("each stage's failure resolves quietly, reports one fixed reason, and waits before retrying", async () => {
  for (const [options, reason, reachedRecord] of [
    [{ stateError: new MatrixAuthorityError(503) }, "state_unavailable", false],
    [{ recorded: "yes" }, "state_unavailable", false],
    [{ matrixId: async () => { throw new MatrixAuthorityError(503); } }, "mas_unavailable", false],
    [{ matrixId: async () => "@Not-A-MAS-Name:atum.example" }, "mas_unavailable", false],
    [{ matrixId: async () => "user-0123:atum.example" }, "mas_unavailable", false],
    [{ record: async () => { throw new MatrixAuthorityError(409); } }, "record_refused", true],
    [{ record: async () => ({ matrixUser: "@someone-else:atum.example", replayed: true }) }, "record_refused", true],
  ] as const) {
    const f = fixture(options);
    await f.record(owner);
    assert.deepEqual(f.reports, [reason]);
    assert.equal(f.calls.some(call => call.name === "matrix_human_user_record"), reachedRecord);
    const attempted = f.calls.length;
    await f.record(owner);
    assert.equal(f.calls.length, attempted, "the same person is not retried at once");
    f.advance(60_001);
    await f.record(owner);
    assert.ok(f.calls.length > attempted, "but is retried after the wait");
  }
});

test("one failing person does not hold back another", async () => {
  const f = fixture({ matrixId: async ({ masUser }) => {
    if (masUser === owner.subject) throw new MatrixAuthorityError(503);
    return matrixUser;
  } });
  await f.record(owner);
  await f.record(other);
  assert.deepEqual(f.calls.filter(call => call.name === "matrix_human_user_record").map(call => (call.args as { p_owner: string }).p_owner),
    [other.principal]);
});

test("concurrent requests from one person share one recording", async () => {
  let release!: () => void;
  const gate = new Promise<void>(resolve => { release = resolve; });
  const f = fixture({ matrixId: async () => { await gate; return matrixUser; } });
  const first = f.record(owner);
  const second = f.record(owner);
  release();
  await Promise.all([first, second]);
  assert.equal(f.calls.filter(call => call.name === "matrix_human_user_recorded").length, 1);
  assert.equal(f.calls.filter(call => call.name === "matrix_human_user_record").length, 1);
});

test("a slow MAS never holds a request past the wait, and the recording still lands", async () => {
  let release!: () => void;
  const gate = new Promise<void>(resolve => { release = resolve; });
  const f = fixture({ waitMs: 5, matrixId: async () => { await gate; return matrixUser; } });
  const started = Date.now();
  await f.record(owner);
  assert.ok(Date.now() - started < 1000, "answered without the recording");
  assert.equal(f.calls.some(call => call.name === "matrix_human_user_record"), false);
  release();
  await new Promise(resolve => setTimeout(resolve, 20));
  assert.equal(f.calls.filter(call => call.name === "matrix_human_user_record").length, 1);
  const recordedCalls = f.calls.length;
  await f.record(owner);
  assert.equal(f.calls.length, recordedCalls, "and is remembered");
});

test("a throwing reporter changes nothing, and memo bounds only forget", async () => {
  const rpc: Rpc = async () => { throw new MatrixAuthorityError(503); };
  const record = matrixHumanUserRecorder(rpc, { userMatrixId: async () => matrixUser },
    { report: () => { throw new Error("reporter down"); } });
  await assert.doesNotReject(record(owner));

  const f = fixture({ recorded: true, maxEntries: 1 });
  await f.record(owner);
  await f.record(other);
  await f.record(owner);
  assert.equal(f.calls.length, 3, "a full memo is forgotten, never wrong");
});

import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import test, { type TestContext } from "node:test";
import { ScopedWorkRequest } from "@atum/protocol/scoped-work";
import { BoundaryError } from "./connection-device-flow.ts";
import { companyBaseMacCustody, mintCompanyBaseMacCredential, sealCompanyBaseMacCredential } from "./company-base-mac.ts";
import { providerCustody, sealProviderKey } from "./provider-connection-custody.ts";
import { confirmScopedWorkOriginal, scopedWorkRelay, stopWithdrawnScopedWork } from "./scoped-work-relay.ts";
import type { Rpc } from "./matrix-authority.ts";

const turn = { room: "!shared:test", event: "$message", capabilityDigest: "a".repeat(64) };
const start = { ...turn, phase: "start", message: "Conversation content" } as const;
const target = { threadId: "thread:private", runId: "run:private" };
const environmentId = randomUUID(), environmentKeySha256 = "d".repeat(64);
const grantId = randomUUID();
const wait = { ...turn, grantId, phase: "wait", timeoutMs: 1000 } as const;
const read = { ...turn, grantId, phase: "read", view: "messages", limit: 16 } as const;
const interrupt = { ...turn, grantId, phase: "interrupt" } as const;
const refused = (status: number) => (error: unknown) => error instanceof BoundaryError && error.status === status;
const stopOnly = ["initialize", "notifications/initialized", "t3_thread_interrupt", "DELETE"];
// Lower-case grant IDs in a known order, as SQL pages them.
const id = (n: number) => "00000000-0000-4000-8000-" + n.toString(16).padStart(12, "0");

function fixture(t: TestContext) {
  const previous = process.env;
  process.env = {
    ...previous, ATUM_COMPANY_BASE_MAC_ENABLED: "true",
    ATUM_PROVIDER_CONNECTION_SEALING_KEY: Buffer.alloc(32, 15).toString("base64url"),
    ATUM_COMPANY_BASE_MAC_ENDPOINT_SUFFIXES: ".relay.example",
  };
  t.after(() => { process.env = previous; });
  const owner = randomUUID(), companyId = randomUUID(), deviceServiceId = randomUUID(), turnId = randomUUID();
  const endpoint = "https://linked-mac.relay.example", url = endpoint + "/mcp";
  const expiresAt = Date.now() + 420_000, enrollmentId = "enrolled";
  const secret = "opaque-bearer";
  const sealedCredential = sealProviderKey(secret, providerCustody()!, "work_t3_mcp",
    JSON.stringify([owner, deviceServiceId, url, expiresAt]));
  const baseMacExpiresAtEpoch = Math.floor(expiresAt / 1000);
  const credentialRef = sealCompanyBaseMacCredential(mintCompanyBaseMacCredential(), companyBaseMacCustody()!, {
    companyId, deviceServiceId, enrollmentId, environmentId, epoch: 1, endpoint, expiresAt: baseMacExpiresAtEpoch,
  });
  const identity = {
    companyId, agentId: randomUUID(), roomIncarnation: randomUUID(), processGeneration: 1,
    epoch: 1, environmentId, environmentKeySha256,
  };
  const settings = {
    ready: true, supportsBinding: true, plan: "codex", revoke: "", loseLaunch: false, truncate: false,
    url, readThread: target.threadId, split: false, closed: 0, calls: [] as { name: string; args: Record<string, unknown> }[],
    // What a bound Work server answers on initialize: "v1" when capable, and
    // "verified" for a probe naming a run whose local consent still holds.
    original: "v1" as string | null, consent: true, decoy: false, offline: false,
    ack: { ...target, status: "interrupt_requested" } as Record<string, unknown> | null,
    stop: "route" as "route" | "unavailable", moved: false,
    targets: (_after?: string): unknown => ({ targets: receipt ? [route()] : [], unavailable: 0 }),
    fetches: [] as { step: string; original: string | null }[],
    rpcCalls: [] as { operation: string; args: Record<string, unknown> }[],
  };
  let opened = false;
  let latched = false;
  let receipt: typeof target | null = null;
  let issued: Record<string, unknown> | null = null;
  let token: unknown;
  const route = () => ({
    ...identity, route: "work", owner, turnId, plan: settings.plan,
    server: { deviceServiceId, url: settings.url, expiresAt, sealedCredential, keyVersion: 1 },
    grantId: opened ? grantId : null, threadId: receipt?.threadId ?? null, runId: receipt?.runId ?? null,
  });
  const rpc: Rpc = async (operation, args) => {
    settings.rpcCalls.push({ operation, args });
    if (operation === "scoped_work_stop_route") {
      assert.deepEqual(args, {
        p_credential: "runtime", p_room: turn.room, p_event: turn.event,
        p_capability_digest: turn.capabilityDigest, p_grant: args.p_grant,
      });
      // A wrong or unbound grant is denied without a latch.
      if (args.p_grant !== grantId || !receipt) throw new Error("matrix_denied");
      latched = true;
      if (settings.stop === "unavailable") return { unavailable: true };
      const repeated = settings.rpcCalls.filter(call => call.operation === operation).length > 1;
      return { ...route(), ...(settings.moved && repeated ? { epoch: 2 } : {}) };
    }
    if (operation === "scoped_work_withdrawn_targets" || operation === "scoped_work_cleared_targets") {
      // The cursor is sent only when a page asked for one.
      assert.equal(Object.hasOwn(args, "p_after"), typeof args.p_after === "string");
      return settings.targets(args.p_after as string | undefined);
    }
    if (operation === "scoped_work_route") {
      assert.equal(args.p_credential, "runtime");
      assert.equal(args.p_capability_digest, turn.capabilityDigest);
      if (args.p_grant !== (opened ? grantId : null)) throw new Error("matrix_denied");
      if (!settings.ready || latched) {
        if (opened) throw new Error("revoked");
        return { route: "wallet" };
      }
      if (args.p_thread) {
        if (receipt !== null) throw new Error("matrix_denied");
        assert.equal(args.p_thread, target.threadId);
        assert.equal(args.p_run, target.runId);
        receipt = target;
      }
      return route();
    }
    if (operation === "company_base_mac_grant_mint") {
      assert.equal(issued, null);
      assert.equal(args.p_turn_id, turnId);
      token = args.p_token_digest;
      issued = {
        ok: true, ...identity, deviceServiceId, enrollmentId, enrollmentEpoch: 1, endpoint, grantId,
        model: args.p_model, inputDigest: args.p_input_digest, expiresAt: new Date(expiresAt).toISOString(),
      };
      return issued;
    }
    assert.equal(operation, "company_base_mac_grant_redeem");
    assert.equal(args.p_token_digest, token);
    assert.equal(opened, false);
    opened = true;
    return { ...issued, credentialKeyVersion: companyBaseMacCustody()!.keyVersion, credentialRef, baseMacExpiresAtEpoch };
  };

  // Exercise the real MCP SDK transport, not a mock of its high-level API.
  t.mock.method(globalThis, "fetch", async (input: string, init: RequestInit) => {
    init.signal?.throwIfAborted();
    assert.equal(input, url);
    assert.equal(init.redirect, "error");
    const headers = new Headers(init.headers);
    assert.equal(headers.get("authorization"), "Bearer " + secret);
    assert.equal(headers.get("x-atum-work-binding"), environmentId + "." + environmentKeySha256);
    const probe = headers.get("x-atum-work-original");
    // An answer anywhere but on the initialize response must never count.
    const decoy: Record<string, string> = settings.decoy ? { "x-atum-work-original": probe ? "verified" : "v1" } : {};
    if (init.method === "DELETE") {
      assert.equal(headers.get("mcp-session-id"), "bound-mcp-session");
      settings.fetches.push({ step: "DELETE", original: probe });
      settings.closed++;
      return new Response(null, { status: 204, headers: decoy });
    }
    const { method, id, params } = JSON.parse(String(init.body));
    settings.fetches.push({ step: method === "tools/call" ? String(params.name) : method, original: probe });
    if (settings.offline) throw new TypeError("fetch failed");
    if (method === "notifications/initialized") return new Response(null, { status: 202, headers: decoy });
    let result: unknown;
    if (method === "initialize") {
      result = { protocolVersion: params.protocolVersion, serverInfo: { name: "Work", version: "1" }, capabilities: { tools: {} } };
    } else if (method === "tools/list") {
      result = { tools: Object.entries({
        orchestrator_capabilities: {}, t3_thread_launch: { unattended: {} },
        t3_thread_wait: { runId: {}, includeFinalMessage: {} }, t3_thread_read: { threadId: {} },
        t3_thread_interrupt: { runId: {} },
      }).map(([name, properties]) => ({ name, inputSchema: { type: "object", properties } })) };
    } else {
      assert.equal(method, "tools/call");
      const { name, arguments: args } = params;
      settings.calls.push({ name, args });
      if (settings.revoke === name) settings.ready = false;
      const assistant = { itemId: "item-1", type: "assistant_message", status: "completed",
        visibility: "local", sourceThreadId: target.threadId, textTruncated: false,
        runId: target.runId, text: "Scoped reply", media: [{ path: "private file" }] };
      const messages = settings.split
        ? [args.textOffset === 7 && args.itemId === assistant.itemId
            ? { ...assistant, text: "reply" }
            : { ...assistant, text: "Scoped ", textTruncated: true, nextTextOffset: 7 }]
        : [
            { ...assistant, sourceThreadId: "other" }, { ...assistant, visibility: "inherited" },
            { ...assistant, runId: "other" }, { ...assistant, type: "user_message" },
            { ...assistant, phase: "commentary" }, { ...assistant, textTruncated: true }, assistant,
          ];
      const results: Record<string, unknown> = {
        orchestrator_capabilities: {
          providers: ["codex", "claudeAgent"].map(driverKind => ({
            driverKind, providerInstanceId: driverKind, models: [{ id: "available" }],
          })),
        },
        t3_thread_launch: { ...target, private: secret },
        t3_thread_wait: { ...target, timedOut: false, status: "completed",
          finalMessage: { ...assistant, textTruncated: settings.truncate } },
        t3_thread_read: { thread: { threadId: settings.readThread }, items: messages },
        t3_thread_interrupt: settings.ack ?? { threadId: args.threadId, runId: args.runId, status: "interrupt_requested" },
      };
      if (settings.loseLaunch && name === "t3_thread_launch") throw new Error("lost receipt");
      assert.ok(Object.hasOwn(results, name));
      result = { content: [{ type: "text", text: JSON.stringify(results[name]) }] };
    }
    const answer = method !== "initialize" ? null : probe && settings.consent && settings.original ? "verified" : settings.original;
    return Response.json({ jsonrpc: "2.0", id, result }, {
      headers: settings.supportsBinding ? {
        "x-atum-work-binding": "accepted", "mcp-session-id": "bound-mcp-session",
        ...(answer ? { "x-atum-work-original": answer } : {}),
      } : {},
    });
  });
  return {
    settings, turnId, rpc, route, latched: () => latched,
    steps: (from = 0) => settings.fetches.slice(from).map(fetched => fetched.step),
    operations: (from = 0) => settings.rpcCalls.slice(from).map(call => call.operation),
    send: (body: ScopedWorkRequest, check = async () => {}) =>
      scopedWorkRelay(rpc, "runtime", body, check, new AbortController().signal),
  };
}

for (const plan of ["codex", "claude"]) {
  test("scoped relay uses the published " + plan + " plan, then reads only the granted answer", async t => {
    const { settings, send, turnId, steps, operations } = fixture(t);
    settings.plan = plan;
    assert.deepEqual(await send(start), { route: "work", grantId, ...target, inlineWait: true });
    assert.equal(settings.closed, 1);
    assert.deepEqual(settings.calls[1], { name: "t3_thread_launch", args: {
      clientRequestId: "relay:" + turnId, title: "Assistant conversation",
      hidden: true, scratch: true, unattended: true, message: start.message,
      modelSelection: { instanceId: plan === "codex" ? "codex" : "claudeAgent", model: "available" },
    } });
    assert.deepEqual(await send(wait), {
      ...target, status: "completed", timedOut: false, finalMessage: { runId: target.runId, text: "Scoped reply" },
    });
    settings.truncate = true;
    assert.equal(Object.hasOwn(await send(wait), "finalMessage"), false);
    const page = await send({ ...turn, grantId, phase: "read", view: "messages", limit: 16 });
    assert.deepEqual(JSON.parse(JSON.stringify(page)), { items: [
      { runId: target.runId, text: "Scoped reply", itemId: "item-1", type: "assistant_message", status: "completed" },
    ] });
    const fetched = settings.fetches.length, called = settings.rpcCalls.length;
    assert.deepEqual(await send(interrupt), { interrupted: true });
    assert.deepEqual(settings.calls.at(-1), {
      name: "t3_thread_interrupt", args: { ...target, clientRequestId: "relay:" + turnId + ":stop" },
    });
    // Stop-only traffic: no route resolve, tool listing, model discovery, read or wait.
    assert.deepEqual(steps(fetched), stopOnly);
    assert.deepEqual(operations(called), ["scoped_work_stop_route", "scoped_work_stop_route"]);
    assert.ok(settings.fetches.every(fetched => fetched.original === null));
    await assert.rejects(send(start), /matrix_denied/);
  });
}
test("a read must identify the thread from the grant even if a message names the right run", async t => {
  const { settings, send } = fixture(t);
  await send(start);
  settings.readThread = "other";
  await assert.rejects(send(read));
});
test("an offline or old Work server receives no prompt", async t => {
  const { settings, send, steps } = fixture(t);
  settings.ready = false;
  assert.deepEqual(await send(start), { route: "wallet" });
  assert.equal(settings.fetches.length, 0);
  settings.ready = true;
  settings.supportsBinding = false;
  assert.deepEqual(await send(start), { route: "wallet" });
  assert.deepEqual(steps(), ["initialize"]);
  assert.equal(settings.calls.length, 0);
});
test("a bound server without the late consent check gets no work and no payer switch", async t => {
  for (const decoy of [false, true]) {
    const { settings, send, steps, operations } = fixture(t);
    settings.original = null;
    settings.decoy = decoy;
    await assert.rejects(send(start), refused(503));
    // No tool probe, no grant and no second route read that could select the wallet.
    assert.deepEqual(steps(), ["initialize", "notifications/initialized", "DELETE"]);
    assert.deepEqual(operations(), ["scoped_work_route"]);
    assert.equal(settings.calls.length, 0);
  }
});
test("a peer that loses original-run support after launch receives no wait or read", async t => {
  const { settings, send, steps } = fixture(t);
  await send(start);
  settings.original = null;
  settings.decoy = true;
  for (const phase of [wait, read]) {
    const fetched = settings.fetches.length;
    await assert.rejects(send(phase), refused(503));
    assert.deepEqual(steps(fetched), ["initialize", "notifications/initialized", "DELETE"]);
  }
});
test("a lost launch reply never falls through to billing, repeats the launch or guesses a stop", async t => {
  const { settings, send, latched } = fixture(t);
  settings.loseLaunch = true;
  await assert.rejects(send(start), /lost receipt/);
  const fetched = settings.fetches.length;
  await assert.rejects(send(start), /matrix_denied/);
  assert.equal(settings.calls.filter(call => call.name === "t3_thread_launch").length, 1);
  // The launch never reached SQL, so nothing can be followed and no target exists to stop.
  await assert.rejects(send(wait));
  await assert.rejects(send(read));
  await assert.rejects(send(interrupt), /matrix_denied/);
  assert.equal(settings.fetches.length, fetched);
  assert.equal(latched(), false);
  assert.equal(await stopWithdrawnScopedWork(async () => ({ targets: [], unavailable: 0 }), "scoped_work_withdrawn_targets", {})
    .then(outcome => outcome?.stopped), 0);
  assert.equal(settings.fetches.length, fetched);
});
test("a reply lost after the bind never launches twice and stays reachable only through its grant", async t => {
  const { settings, send } = fixture(t);
  void await send(start);
  const fetched = settings.fetches.length;
  await assert.rejects(send(start), /matrix_denied/);
  for (const phase of [wait, read, interrupt])
    await assert.rejects(send({ ...phase, grantId: randomUUID() }), /matrix_denied/);
  assert.equal(settings.fetches.length, fetched);
  assert.equal(settings.calls.filter(call => call.name === "t3_thread_launch").length, 1);
  assert.deepEqual(await send(wait), {
    ...target, status: "completed", timedOut: false, finalMessage: { runId: target.runId, text: "Scoped reply" },
  });
  assert.deepEqual(await send(interrupt), { interrupted: true });
});
test("a disconnect during launch confirmation still stops the known original on the same peer", async t => {
  const { settings, rpc, turnId, steps } = fixture(t);
  const caller = new AbortController();
  await assert.rejects(scopedWorkRelay(rpc, "runtime", start, async () => {
    if (settings.calls.at(-1)?.name === "t3_thread_launch") {
      caller.abort();
      throw new BoundaryError(403);
    }
  }, caller.signal), refused(403));
  assert.deepEqual(steps().slice(-3), ["t3_thread_launch", "t3_thread_interrupt", "DELETE"]);
  assert.deepEqual(settings.calls.at(-1)?.args, { ...target, clientRequestId: "relay:" + turnId + ":stop" });
});
test("revocation across launch cancels the new run, across wait it suppresses the answer", async t => {
  const { settings, send } = fixture(t);
  settings.revoke = "t3_thread_launch";
  await assert.rejects(send(start), /revoked/);
  assert.equal(settings.calls.at(-1)?.name, "t3_thread_interrupt");
});
for (const [phase, tool] of [[wait, "t3_thread_wait"], [read, "t3_thread_read"]] as const) {
  test("do not publish a buffered answer after withdrawal during a " + phase.phase, async t => {
    const { settings, send } = fixture(t);
    await send(start);
    settings.revoke = tool;
    await assert.rejects(send(phase), /revoked/);
    assert.equal(settings.calls.at(-1)?.name, "t3_thread_interrupt");
  });
}
test("after withdrawal a wait or read sends nothing, while a stop still reaches the run without a room proof", async t => {
  const { settings, send, steps, operations } = fixture(t);
  await send(start);
  const fetched = settings.fetches.length;
  settings.ready = false;
  await assert.rejects(send(wait), /revoked/);
  await assert.rejects(send(read), /revoked/);
  assert.equal(settings.fetches.length, fetched);
  const called = settings.rpcCalls.length;
  let hostChecks = 0;
  assert.deepEqual(await send(interrupt, async () => { hostChecks++; }), { interrupted: true });
  assert.equal(hostChecks, 1);
  assert.deepEqual(steps(fetched), stopOnly);
  assert.deepEqual(operations(called), ["scoped_work_stop_route", "scoped_work_stop_route"]);
});
test("a refused host stops nothing and never reaches the stop route", async t => {
  const { settings, send, latched } = fixture(t);
  await send(start);
  const fetched = settings.fetches.length, called = settings.rpcCalls.length;
  await assert.rejects(send(interrupt, async () => { throw new BoundaryError(403); }), refused(403));
  assert.equal(settings.rpcCalls.length, called);
  assert.equal(settings.fetches.length, fetched);
  assert.equal(latched(), false);
});
test("only this exact run, pending or already finished, confirms a stop", async t => {
  const { settings, send } = fixture(t);
  await send(start);
  for (const status of ["interrupt_requested", "completed", "failed", "cancelled", "interrupted", "rolled_back"]) {
    settings.ack = { ...target, status };
    assert.deepEqual(await send(interrupt), { interrupted: true });
  }
  for (const ack of [
    { threadId: target.threadId, runId: null, status: "no_active_run" }, { ...target, status: "no_active_run" },
    { ...target, status: "running" }, { ...target }, { ...target, runId: "run:successor", status: "interrupt_requested" },
    { ...target, threadId: "thread:other", status: "interrupt_requested" }, { runId: target.runId, status: "completed" },
    { threadId: target.threadId, status: "completed" }, { interrupted: true },
  ]) {
    settings.ack = ack;
    await assert.rejects(send(interrupt), refused(503), JSON.stringify(ack));
  }
});
test("a stop fences in SQL first, then sends the target only to the same capable bound server", async t => {
  for (const [breakIt, sent, failure = refused(503)] of [
    [(s: ReturnType<typeof fixture>["settings"]) => { s.stop = "unavailable"; }, []],
    [(s: ReturnType<typeof fixture>["settings"]) => { s.original = null; }, ["initialize", "notifications/initialized", "DELETE"]],
    [(s: ReturnType<typeof fixture>["settings"]) => { s.original = null; s.decoy = true; }, ["initialize", "notifications/initialized", "DELETE"]],
    [(s: ReturnType<typeof fixture>["settings"]) => { s.supportsBinding = false; }, ["initialize"]],
    [(s: ReturnType<typeof fixture>["settings"]) => { s.moved = true; }, ["initialize", "notifications/initialized", "DELETE"]],
    // A transport failure is not a boundary refusal here; the host route answers it as unavailable.
    [(s: ReturnType<typeof fixture>["settings"]) => { s.offline = true; }, ["initialize"], /fetch failed/],
  ] as const) {
    const { settings, send, steps, latched } = fixture(t);
    await send(start);
    const fetched = settings.fetches.length;
    breakIt(settings);
    await assert.rejects(send(interrupt), failure);
    assert.deepEqual(steps(fetched), sent);
    assert.equal(settings.calls.some(call => call.name === "t3_thread_interrupt"), false);
    // The fence is committed even when cleanup cannot be delivered.
    assert.equal(latched(), true);
    await assert.rejects(send(wait), /revoked/);
  }
});
test("a withdrawal with no later caller request stops exactly the run SQL selected", async t => {
  const { settings, send, rpc, steps, turnId } = fixture(t);
  const log = t.mock.method(console, "info", () => undefined);
  await send(start);
  for (const [operation, args] of [
    ["scoped_work_withdrawn_targets", { p_owner: randomUUID(), p_plan: "codex", p_revision: 7 }],
    ["scoped_work_withdrawn_targets", { p_owner: randomUUID(), p_plan: null, p_revision: 3 }],
    ["scoped_work_cleared_targets", { p_company: randomUUID(), p_cleared_epoch: 1 }],
  ] as const) {
    const fetched = settings.fetches.length, called = settings.rpcCalls.length;
    assert.deepEqual(await stopWithdrawnScopedWork(rpc, operation, args),
      { stopped: 1, unconfirmed: 0, unavailable: 0, complete: true });
    assert.deepEqual(steps(fetched), stopOnly);
    // The selection is read once and once more immediately before the target is sent.
    assert.deepEqual(settings.rpcCalls.slice(called), [{ operation, args }, { operation, args }]);
    assert.deepEqual(settings.calls.at(-1)?.args, { ...target, clientRequestId: "relay:" + turnId + ":stop" });
  }
  assert.ok(settings.fetches.every(fetched => fetched.original === null));
  // Only coarse outcomes are recorded.
  assert.doesNotMatch(JSON.stringify(log.mock.calls.map(call => call.arguments)),
    new RegExp([grantId, turnId, target.threadId, target.runId].join("|"), "u"));
});
test("cleanup delivery never throws, never guesses and reports what stayed unconfirmed", async t => {
  t.mock.method(console, "info", () => undefined);
  t.mock.method(console, "warn", () => undefined);
  const args = { p_owner: randomUUID(), p_plan: null, p_revision: 1 };
  const run = async (breakIt: (f: ReturnType<typeof fixture>) => void) => {
    const f = fixture(t);
    await f.send(start);
    const fetched = f.settings.fetches.length;
    breakIt(f);
    const outcome = await stopWithdrawnScopedWork(f.rpc, "scoped_work_withdrawn_targets", args);
    return { outcome, steps: f.steps(fetched), interrupted: f.settings.calls.some(call => call.name === "t3_thread_interrupt") };
  };
  const unconfirmed = { stopped: 0, unconfirmed: 1, unavailable: 0, complete: true };
  const nothing = { outcome: { stopped: 0, unconfirmed: 0, unavailable: 0, complete: false }, steps: [], interrupted: false };
  assert.deepEqual(await run(f => { f.settings.targets = () => { throw new Error("database down"); }; }), nothing);
  // A page with an unbound row, an unknown key or an impossible shape is refused whole: nothing on it is acted on.
  const other = (f: ReturnType<typeof fixture>, grant: string) => ({ ...f.route(), grantId: grant });
  for (const page of [
    (f: ReturnType<typeof fixture>) => ({ targets: [{ ...f.route(), runId: null }], unavailable: 0 }),
    (f: ReturnType<typeof fixture>) => ({ targets: [f.route()], cursor: "next", unavailable: 0 }),
    (f: ReturnType<typeof fixture>) => ({ targets: [f.route()], unavailable: 0, next: grantId.toUpperCase() }),
    // A cursor is the last grant of a full page of exactly 100, never before a target on it.
    (f: ReturnType<typeof fixture>) => ({ targets: [f.route()], unavailable: 0, next: grantId }),
    (f: ReturnType<typeof fixture>) => ({ targets: [f.route()], unavailable: 100, next: grantId }),
    (f: ReturnType<typeof fixture>) => ({ targets: [other(f, id(5))], unavailable: 99, next: id(4) }),
    (f: ReturnType<typeof fixture>) => ({ targets: [other(f, id(2)), other(f, id(1))], unavailable: 0 }),
    (f: ReturnType<typeof fixture>) => ({ targets: [other(f, id(1)), other(f, id(1))], unavailable: 0 }),
    (f: ReturnType<typeof fixture>) => ({ targets: Array.from({ length: 101 }, (_, n) => other(f, id(n))), unavailable: 0 }),
    (f: ReturnType<typeof fixture>) => ({ targets: [f.route()], unavailable: -1 }),
  ]) assert.deepEqual(await run(f => { f.settings.targets = () => page(f); }), nothing);
  assert.deepEqual(await run(f => { f.settings.targets = () => ({ targets: [], unavailable: 2 }); }),
    { outcome: { stopped: 0, unconfirmed: 0, unavailable: 2, complete: true }, steps: [], interrupted: false });
  assert.deepEqual(await run(f => { f.settings.offline = true; }),
    { outcome: unconfirmed, steps: ["initialize"], interrupted: false });
  assert.deepEqual(await run(f => { f.settings.original = null; }),
    { outcome: unconfirmed, steps: ["initialize", "notifications/initialized", "DELETE"], interrupted: false });
  assert.deepEqual(await run(f => { f.settings.ack = { threadId: target.threadId, runId: null, status: "no_active_run" }; }),
    { outcome: unconfirmed, steps: stopOnly, interrupted: true });
  // The selection changed before dispatch: the run is no longer SQL's to stop.
  assert.deepEqual(await run(f => {
    let reads = 0;
    const selected = f.route();
    f.settings.targets = () => ({ targets: reads++ ? [] : [selected], unavailable: 0 });
  }), { outcome: unconfirmed, steps: ["initialize", "notifications/initialized", "DELETE"], interrupted: false });
});
test("a selection of more than 100 launches is followed page by page, and each wave rechecks its own page", async t => {
  t.mock.method(console, "info", () => undefined);
  const f = fixture(t);
  await f.send(start);
  f.settings.ack = null;
  const args = { p_company: randomUUID(), p_cleared_epoch: 1 };
  // 205 launches in grant order. Number 42 and the hundredth, which is the first cursor, cannot be reached.
  const launch = (n: number) => ({ ...f.route(), grantId: id(n), turnId: id(1000 + n), threadId: "thread:" + n, runId: "run:" + n });
  const rows = Array.from({ length: 205 }, (_, n) => n + 1);
  f.settings.targets = after => {
    const page = rows.filter(n => !after || id(n) > after).slice(0, 101);
    const reachable = page.slice(0, 100).filter(n => n !== 42 && n !== 100);
    return { targets: reachable.map(launch), unavailable: Math.min(page.length, 100) - reachable.length,
      ...(page.length > 100 ? { next: id(page[99]!) } : {}) };
  };
  const fetched = f.settings.fetches.length, called = f.settings.rpcCalls.length;
  assert.deepEqual(await stopWithdrawnScopedWork(f.rpc, "scoped_work_cleared_targets", args),
    { stopped: 203, unconfirmed: 0, unavailable: 2, complete: true });
  const stops = f.settings.calls.filter(call => call.name === "t3_thread_interrupt").map(call => call.args);
  assert.deepEqual(stops.map(stop => stop.runId).sort(), rows.filter(n => n !== 42 && n !== 100).map(n => "run:" + n).sort());
  for (const stop of stops) {
    const n = Number(String(stop.runId).slice(4));
    assert.deepEqual(stop, { threadId: "thread:" + n, runId: "run:" + n, clientRequestId: "relay:" + id(1000 + n) + ":stop" });
  }
  assert.equal(f.steps(fetched).length, 203 * stopOnly.length);
  // Three pages in order, the first without a cursor. Each is read once, then once per wave of four with that same cursor.
  const cursors = f.settings.rpcCalls.slice(called).map(call => call.args.p_after ?? null);
  assert.deepEqual(cursors, [
    ...Array.from({ length: 1 + Math.ceil(98 / 4) }, () => null),
    ...Array.from({ length: 1 + 100 / 4 }, () => id(100)),
    ...Array.from({ length: 1 + Math.ceil(5 / 4) }, () => id(200)),
  ]);
  for (const call of f.settings.rpcCalls.slice(called)) {
    const { p_after: _cursor, ...rest } = call.args;
    assert.deepEqual([call.operation, rest], ["scoped_work_cleared_targets", args]);
  }
});
test("a first page of unreachable launches only is still followed to the runs behind it", async t => {
  t.mock.method(console, "info", () => undefined);
  const f = fixture(t);
  await f.send(start);
  const called = f.settings.rpcCalls.length;
  f.settings.targets = after => after === undefined ? { targets: [], unavailable: 100, next: id(100) }
    : after === id(100) ? { targets: [{ ...f.route(), grantId: id(101) }], unavailable: 3 } : assert.fail("unexpected cursor");
  assert.deepEqual(await stopWithdrawnScopedWork(f.rpc, "scoped_work_withdrawn_targets", { p_owner: randomUUID(), p_plan: null, p_revision: 9 }),
    { stopped: 1, unconfirmed: 0, unavailable: 103, complete: true });
  assert.deepEqual(f.settings.rpcCalls.slice(called).map(call => call.args.p_after ?? null), [null, id(100), id(100)]);
});
test("a cursor that does not move forward, or a later page that reaches back, ends the traversal with what was confirmed", async t => {
  t.mock.method(console, "info", () => undefined);
  const warned = t.mock.method(console, "warn", () => undefined);
  for (const second of [
    { targets: [], unavailable: 100, next: id(100) }, { targets: [], unavailable: 100, next: id(99) },
    (f: ReturnType<typeof fixture>) => ({ targets: [{ ...f.route(), grantId: id(100) }], unavailable: 0 }),
    (f: ReturnType<typeof fixture>) => ({ targets: [{ ...f.route(), grantId: id(7) }, { ...f.route(), grantId: id(150) }], unavailable: 0 }),
    () => { throw new Error("database down"); },
  ]) {
    const f = fixture(t);
    await f.send(start);
    const fetched = f.settings.fetches.length, called = f.settings.rpcCalls.length;
    f.settings.targets = after => after === undefined ? { targets: [{ ...f.route(), grantId: id(1) }], unavailable: 99, next: id(100) }
      : typeof second === "function" ? second(f) : second;
    assert.deepEqual(await stopWithdrawnScopedWork(f.rpc, "scoped_work_cleared_targets", {}),
      { stopped: 1, unconfirmed: 0, unavailable: 99, complete: false });
    assert.deepEqual(f.steps(fetched), stopOnly);
    // First page, its recheck, then the refused page: no retry and no further page.
    assert.deepEqual(f.settings.rpcCalls.slice(called).map(call => call.args.p_after ?? null), [null, null, id(100)]);
  }
  assert.equal(warned.mock.callCount(), 5);
});
test("a target altered before dispatch is not stopped, while changes to other rows of its page do not matter", async t => {
  t.mock.method(console, "info", () => undefined);
  const f = fixture(t);
  await f.send(start);
  f.settings.ack = null;
  const [kept, altered, gone] = [1, 2, 3].map(n => ({ ...f.route(), grantId: id(n), threadId: "thread:" + n, runId: "run:" + n }));
  let reads = 0;
  // After the handshakes: one route names another base epoch, one row is gone, a new row and an unreachable one appear.
  f.settings.targets = () => reads++ === 0 ? { targets: [kept, altered, gone], unavailable: 0 }
    : { targets: [kept, { ...altered!, epoch: 2 }, { ...f.route(), grantId: id(9) }], unavailable: 1 };
  assert.deepEqual(await stopWithdrawnScopedWork(f.rpc, "scoped_work_cleared_targets", {}),
    { stopped: 1, unconfirmed: 2, unavailable: 0, complete: true });
  assert.deepEqual(f.settings.calls.filter(call => call.name === "t3_thread_interrupt").map(call => call.args.runId), ["run:1"]);
  assert.equal(reads, 2);
});
test("the one deadline also ends a selection query that never answers", async t => {
  t.mock.method(console, "info", () => undefined);
  t.mock.method(console, "warn", () => undefined);
  const f = fixture(t);
  await f.send(start);
  const deadline = new AbortController();
  const timeout = t.mock.method(AbortSignal, "timeout", () => deadline.signal);
  const fetched = f.settings.fetches.length;
  let asked = 0;
  f.settings.targets = after => after === undefined ? { targets: [{ ...f.route(), grantId: id(1) }], unavailable: 99, next: id(100) }
    : new Promise(() => { asked++; queueMicrotask(() => deadline.abort(new Error("deadline"))); });
  assert.deepEqual(await stopWithdrawnScopedWork(f.rpc, "scoped_work_withdrawn_targets", {}),
    { stopped: 1, unconfirmed: 0, unavailable: 99, complete: false });
  assert.deepEqual([asked, timeout.mock.callCount()], [1, 1]);
  // Past the deadline nothing more is asked or sent, also when the selection itself would answer.
  const called = f.settings.rpcCalls.length, sent = f.settings.fetches.length;
  f.settings.targets = () => ({ targets: [f.route()], unavailable: 0 });
  assert.deepEqual(await stopWithdrawnScopedWork(f.rpc, "scoped_work_withdrawn_targets", {}),
    { stopped: 0, unconfirmed: 0, unavailable: 0, complete: false });
  assert.deepEqual([f.settings.rpcCalls.length - called, f.settings.fetches.length - sent, f.steps(fetched).length], [0, 0, stopOnly.length]);
});
test("the late consent check is one bound initialization naming the original run, with no tool and no content", async t => {
  const { settings, send, route, steps, turnId } = fixture(t);
  await send(start);
  const signal = new AbortController().signal;
  const fetched = settings.fetches.length, called = settings.rpcCalls.length, tools = settings.calls.length;
  await confirmScopedWorkOriginal(route(), signal);
  assert.deepEqual(steps(fetched), ["initialize", "notifications/initialized", "DELETE"]);
  // The private header rides the initialize request alone.
  const [probe, ...others] = settings.fetches.slice(fetched).map(fetched => fetched.original);
  assert.match(probe!, /^[A-Za-z0-9_-]+$/u);
  assert.deepEqual(JSON.parse(Buffer.from(probe!, "base64url").toString()), [turnId, target.threadId, target.runId]);
  assert.deepEqual(others, [null, null]);
  assert.equal(settings.rpcCalls.length, called);
  assert.equal(settings.calls.length, tools);

  // Consent withdrawn on the Mac only: a capable server answers "v1", never "verified".
  settings.consent = false;
  await assert.rejects(confirmScopedWorkOriginal(route(), signal), refused(403));
  settings.consent = true;
  for (const breakIt of [
    () => { settings.original = null; }, () => { settings.original = null; settings.decoy = true; },
  ]) {
    breakIt();
    await assert.rejects(confirmScopedWorkOriginal(route(), signal), refused(403));
  }
  settings.original = "v1";
  settings.decoy = false;
  settings.supportsBinding = false;
  await assert.rejects(confirmScopedWorkOriginal(route(), signal), refused(503));
  settings.supportsBinding = true;
  const before = settings.fetches.length;
  for (const unbound of [{ ...route(), runId: null }, { ...route(), threadId: null }, { ...route(), grantId: null },
    { ...route(), extra: true }, { route: "wallet" }, null])
    await assert.rejects(confirmScopedWorkOriginal(unbound, signal));
  assert.equal(settings.fetches.length, before);
  assert.equal(settings.calls.length, tools);
});
test("with the flag off a start is the unbilled wallet sentinel before any SQL, and nothing else answers", async t => {
  const { settings, send } = fixture(t);
  process.env.ATUM_COMPANY_BASE_MAC_ENABLED = "false";
  // The sentinel is no allocation: no route, reserve, grant or Work request is made for it.
  assert.deepEqual(await send(start), { route: "wallet" });
  assert.deepEqual(await send(start), { route: "wallet" });
  for (const phase of [wait, read, interrupt]) await assert.rejects(send(phase), refused(503));
  assert.equal(settings.rpcCalls.length, 0);
  assert.equal(settings.fetches.length, 0);
});
test("turning the flag off after a bound start changes nothing that was launched", async t => {
  const { settings, send } = fixture(t);
  await send(start);
  const fetched = settings.fetches.length, called = settings.rpcCalls.length;
  process.env.ATUM_COMPANY_BASE_MAC_ENABLED = "false";
  assert.deepEqual(await send(start), { route: "wallet" });
  for (const phase of [wait, read, interrupt]) await assert.rejects(send(phase), refused(503));
  assert.equal(settings.rpcCalls.length, called);
  assert.equal(settings.fetches.length, fetched);
});
test("refuse destination, credential and target injection", async t => {
  const { settings, send } = fixture(t);
  settings.url = "https://outside.example/mcp";
  await assert.rejects(send(start));
  assert.equal(settings.calls.length, 0);
  for (const field of ["threadId", "runId", "credential", "endpoint", "modelSelection", "mcpServers"]) {
    for (const body of [start, wait]) assert.equal(ScopedWorkRequest.safeParse({ ...body, [field]: "injected" }).success, false);
  }
});

const staged = process.env.ATUM_STAGED_HERMES_ROOT;
test("staged Hermes sends the broker real start, wait and paginated read bytes", {
  skip: staged ? false : "Set ATUM_STAGED_HERMES_ROOT to the assembled controller workspace",
  timeout: 150_000,
}, async t => {
  const { spawn } = await import("node:child_process");
  const { createInterface } = await import("node:readline");
  const { join } = await import("node:path");
  const { settings, send } = fixture(t);
  settings.truncate = true;
  settings.split = true;
  const client = spawn(join(staged!, ".venv/bin/python"), ["-u", "-c", `
import asyncio, json, sys
from atum_work.work_client import WorkClient

def post(fields, timeout):
    print(json.dumps(fields, ensure_ascii=False), flush=True)
    return json.loads(sys.stdin.readline())

messages = [dict(role='system', content='Channel context'), dict(role='user', content='Which café?')]
client = WorkClient()
try:
    reply = asyncio.run(client.run_scoped(post, messages, stopped=lambda: False, touch=lambda: None))
    assert reply.choices[0].message.content == 'Scoped reply'
finally:
    client.close()
`], {
    cwd: staged,
    env: {
      ...process.env, PYTHONDONTWRITEBYTECODE: "1",
      PYTHONPATH: [staged, join(staged!, "packages/cloud-controller/hermes-plugin")].join(":"),
    },
    stdio: ["pipe", "pipe", "inherit"],
    signal: t.signal,
  });
  const exited = once(client, "close");
  const phases: string[] = [];
  try {
    for await (const line of createInterface({ input: client.stdout })) {
      const request = ScopedWorkRequest.parse({ ...turn, ...JSON.parse(line) });
      phases.push(request.phase);
      if (request.phase === "start") {
        assert.match(request.message, /Channel context/);
        assert.match(request.message, /Which café/);
      }
      const reply = await send(request);
      client.stdin.write(JSON.stringify(reply) + "\n");
    }
    assert.equal((await exited)[0], 0);
    assert.deepEqual(phases, ["start", "wait", "read", "read"]);
    assert.equal(settings.calls.at(-1)?.args.textOffset, 7);
    assert.equal(settings.calls.at(-1)?.args.itemId, "item-1");
  } finally {
    client.stdin.end();
    if (client.exitCode === null) client.kill();
  }
});

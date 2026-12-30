import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import test, { type TestContext } from "node:test";
import { ScopedWorkRequest } from "@atum/protocol/scoped-work";
import { companyBaseMacCustody, mintCompanyBaseMacCredential, sealCompanyBaseMacCredential } from "./company-base-mac.ts";
import { providerCustody, sealProviderKey } from "./provider-connection-custody.ts";
import { scopedWorkRelay } from "./scoped-work-relay.ts";
import type { Rpc } from "./matrix-authority.ts";

const turn = { room: "!shared:test", event: "$message", capabilityDigest: "a".repeat(64) };
const start = { ...turn, phase: "start", message: "Conversation content" } as const;
const target = { threadId: "thread:private", runId: "run:private" };
const environmentId = randomUUID(), environmentKeySha256 = "d".repeat(64);
const grantId = randomUUID();
const wait = { ...turn, grantId, phase: "wait", timeoutMs: 1000 } as const;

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
  };
  let opened = false;
  let receipt: typeof target | null = null;
  let issued: Record<string, unknown> | null = null;
  let token: unknown;
  const rpc: Rpc = async (operation, args) => {
    if (operation === "scoped_work_route") {
      assert.equal(args.p_credential, "runtime");
      assert.equal(args.p_capability_digest, turn.capabilityDigest);
      assert.equal(args.p_grant, opened ? grantId : null);
      if (!settings.ready) {
        if (opened) throw new Error("revoked");
        return { route: "wallet" };
      }
      if (args.p_thread) {
        assert.equal(receipt, null);
        assert.equal(args.p_thread, target.threadId);
        assert.equal(args.p_run, target.runId);
        receipt = target;
      }
      return {
        ...identity, route: "work", owner, turnId, plan: settings.plan,
        server: { deviceServiceId, url: settings.url, expiresAt, sealedCredential, keyVersion: 1 },
        grantId: opened ? grantId : null, threadId: receipt?.threadId ?? null, runId: receipt?.runId ?? null,
      };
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
    assert.equal(input, url);
    assert.equal(init.redirect, "error");
    const headers = new Headers(init.headers);
    assert.equal(headers.get("authorization"), "Bearer " + secret);
    assert.equal(headers.get("x-atum-work-binding"), environmentId + "." + environmentKeySha256);
    if (init.method === "DELETE") {
      assert.equal(headers.get("mcp-session-id"), "bound-mcp-session");
      settings.closed++;
      return new Response(null, { status: 204 });
    }
    const { method, id, params } = JSON.parse(String(init.body));
    if (method === "notifications/initialized") return new Response(null, { status: 202 });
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
        t3_thread_interrupt: { ...target, status: "interrupt_requested" },
      };
      if (settings.loseLaunch && name === "t3_thread_launch") throw new Error("lost receipt");
      assert.ok(Object.hasOwn(results, name));
      result = { content: [{ type: "text", text: JSON.stringify(results[name]) }] };
    }
    return Response.json({ jsonrpc: "2.0", id, result }, {
      headers: settings.supportsBinding ? { "x-atum-work-binding": "accepted", "mcp-session-id": "bound-mcp-session" } : {},
    });
  });
  return {
    settings, turnId,
    send: (body: ScopedWorkRequest, check = async () => {}) =>
      scopedWorkRelay(rpc, "runtime", body, check, new AbortController().signal),
  };
}

for (const plan of ["codex", "claude"]) {
  test("scoped relay uses the published " + plan + " plan, then reads only the granted answer", async t => {
    const { settings, send, turnId } = fixture(t);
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
    await send({ ...turn, grantId, phase: "interrupt" });
    assert.deepEqual(settings.calls.at(-1)?.args, { ...target, clientRequestId: "relay:" + turnId + ":stop" });
    await assert.rejects(send(start));
  });
}
test("a read must identify the thread from the grant even if a message names the right run", async t => {
  const { settings, send } = fixture(t);
  await send(start);
  settings.readThread = "other";
  await assert.rejects(send({ ...turn, grantId, phase: "read", view: "messages", limit: 16 }));
});
test("an offline or old Work server receives no prompt", async t => {
  const { settings, send } = fixture(t);
  settings.ready = false;
  assert.deepEqual(await send(start), { route: "wallet" });
  settings.ready = true;
  settings.supportsBinding = false;
  assert.deepEqual(await send(start), { route: "wallet" });
  assert.equal(settings.calls.length, 0);
});
test("a lost launch reply never falls through to billing or repeats the launch", async t => {
  const { settings, send } = fixture(t);
  settings.loseLaunch = true;
  await assert.rejects(send(start));
  await assert.rejects(send(start));
  assert.equal(settings.calls.filter(call => call.name === "t3_thread_launch").length, 1);
});
test("revocation across launch cancels the new run, across wait it suppresses the answer", async t => {
  const { settings, send } = fixture(t);
  settings.revoke = "t3_thread_launch";
  await assert.rejects(send(start));
  assert.equal(settings.calls.at(-1)?.name, "t3_thread_interrupt");
});
test("do not publish after withdrawal during a poll", async t => {
  const { settings, send } = fixture(t);
  await send(start);
  settings.revoke = "t3_thread_wait";
  await assert.rejects(send(wait));
  assert.equal(settings.calls.at(-1)?.name, "t3_thread_interrupt");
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

import { createHash } from "node:crypto";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { isAllowedCompanyBaseMacEndpoint } from "@atum/protocol";
import { ScopedWorkResponses, type ScopedWorkRequest } from "@atum/protocol/scoped-work";
import { z } from "zod";
import {
  companyBaseMacAllowedEndpointSuffixes, companyBaseMacCustody, companyBaseMacEnabled,
  mintCompanyBaseMacTurnGrant, redeemCompanyBaseMacTurnGrant,
} from "./company-base-mac.ts";
import { BoundaryError } from "./connection-device-flow.ts";
import { readBoundedBytes } from "./http-body.ts";
import type { Rpc } from "./matrix-authority.ts";
import { providerCustody } from "./provider-connection-custody.ts";
import { openWorkServer, t3McpServerRow } from "./work-route.ts";

const uuid = z.string().regex(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/u);
const positive = z.number().int().positive();
const id = z.string().regex(/^[^\s\p{Cc}]{1,256}$/u);
const routeSchema = z.strictObject({
  route: z.literal("work"), companyId: uuid, agentId: uuid, turnId: uuid,
  roomIncarnation: uuid, processGeneration: positive,
  epoch: positive, environmentId: uuid, environmentKeySha256: z.string().regex(/^[a-f0-9]{64}$/u),
  owner: uuid, plan: z.enum(["codex", "claude"]), server: t3McpServerRow,
  grantId: uuid.nullable(), threadId: id.nullable(), runId: id.nullable(),
});
type Route = z.infer<typeof routeSchema>;
const wallet = { route: "wallet" } as const;
const bindingHeader = "x-atum-work-binding";
const targetSchema = z.object({ threadId: id, runId: id });
type Target = z.infer<typeof targetSchema>;
const record = z.record(z.string(), z.unknown());
const unavailable = () => new BoundaryError(503);

// Only the trusted broker sees the native Work publication. Bind every POST,
// including initialization, to this specific installation. A legacy Work server
// which ignores the binding can never receive the conversation.
function workPeer(route: Route, signal: AbortSignal) {
  const custody = providerCustody();
  const endpoint = route.server.url.slice(0, -4);
  if (!custody || !isAllowedCompanyBaseMacEndpoint(endpoint, companyBaseMacAllowedEndpointSuffixes()))
    throw unavailable();
  const server = openWorkServer(route.server, route.owner, custody);
  const client = new Client({ name: "atum-work", version: "1.0.0" });
  const transport = new StreamableHTTPClientTransport(new URL(server.url), {
    fetch: async (url, init) => {
      // No background event stream. Close any negotiated session in the caller's finally block.
      if (init?.method === "GET") return new Response(null, { status: 405 });
      const retiring = init?.method === "DELETE";
      if (String(url) !== server.url || (!retiring && init?.method !== "POST") || server.expiresAt <= Date.now())
        throw unavailable();
      const headers = new Headers(init.headers);
      headers.set("authorization", "Bearer " + server.credential);
      headers.set(bindingHeader, route.environmentId + "." + route.environmentKeySha256);
      const response = await fetch(server.url, {
        ...init, headers, redirect: "error", credentials: "omit", cache: "no-store",
        signal: init.signal ? AbortSignal.any([init.signal, signal]) : signal,
      });
      if (retiring || response.status === 202) {
        await response.body?.cancel();
        return new Response(null, { status: response.status });
      }
      if (!response.ok || response.headers.get(bindingHeader) !== "accepted") {
        await response.body?.cancel();
        throw unavailable();
      }
      const bytes = await readBoundedBytes(response, 2 * 1024 * 1024, { checkContentLength: "numeric" });
      return new Response(new Uint8Array(bytes), { headers: response.headers });
    },
  });
  async function call(name: string, args: Record<string, unknown>) {
    const result = await client.callTool({ name, arguments: args }, undefined, { signal });
    if (result.isError || !Array.isArray(result.content)) throw unavailable();
    const first = result.content[0];
    return record.parse(result.structuredContent ?? (first?.type === "text" ? JSON.parse(first.text) : null));
  }
  return { client, transport, call, endpoint };
}

async function probe(peer: ReturnType<typeof workPeer>, route: Route, signal: AbortSignal) {
  const { tools } = await peer.client.listTools({}, { signal });
  const has = (name: string, field: string) =>
    Object.hasOwn(tools.find(tool => tool.name === name)?.inputSchema.properties ?? {}, field);
  if (!has("t3_thread_launch", "unattended") || !has("t3_thread_wait", "runId")
      || !has("t3_thread_read", "threadId") || !has("t3_thread_interrupt", "runId")) throw unavailable();
  const caps = await peer.call("orchestrator_capabilities", {});
  const driver = route.plan === "codex" ? "codex" : "claudeAgent";
  const provider = z.array(record).parse(caps.providers).find(p =>
    p.driverKind === driver && p.providerInstanceId === driver && p.canRunChildTask !== false);
  const model = z.array(record).parse(provider?.models)[0]?.id;
  if (typeof model !== "string" || !/^[A-Za-z0-9._:/-]{1,190}$/u.test(model)) throw unavailable();
  return { modelSelection: { instanceId: driver, model }, inlineWait: has("t3_thread_wait", "includeFinalMessage") };
}

async function grant(rpc: Rpc, route: Route, endpoint: string, model: string, launch: object) {
  const custody = companyBaseMacCustody();
  if (!custody) throw unavailable();
  const { companyId, agentId, roomIncarnation, processGeneration, turnId, epoch, server } = route;
  const scope = {
    companyId, agentId, roomIncarnation, processGeneration, model: route.plan + ":" + model,
    inputDigest: createHash("sha256").update(JSON.stringify(launch)).digest("hex"),
  };
  const issued = await mintCompanyBaseMacTurnGrant(rpc, { ...scope, turnId, ttlSeconds: 120 });
  if (!issued.ok) throw unavailable();
  const receipt = await redeemCompanyBaseMacTurnGrant(rpc, custody, {
    ...scope, grantToken: issued.grantToken, deviceServiceId: server.deviceServiceId, epoch,
  });
  if (!receipt.ok || issued.grant.grantId !== receipt.grantId || endpoint !== receipt.endpoint ||
      route.environmentId !== receipt.environmentId || route.environmentKeySha256 !== receipt.environmentKeySha256)
    throw unavailable();
  return receipt.grantId;
}

function interrupt(peer: ReturnType<typeof workPeer>, target: Target, turnId: string) {
  return peer.call("t3_thread_interrupt", { ...target, clientRequestId: "relay:" + turnId + ":stop" });
}

// Project only the final assistant text for this run. Never return MCP envelopes,
// model metadata, attachments, user messages, tool results or unrelated runs.
async function follow(
  peer: ReturnType<typeof workPeer>, input: Exclude<ScopedWorkRequest, { phase: "start" }>,
  target: Target, turnId: string,
) {
  if (input.phase === "interrupt") {
    const ack = await interrupt(peer, target, turnId);
    if (ack.threadId !== target.threadId ||
        (ack.runId !== target.runId && !(ack.runId === null && ack.status === "no_active_run"))) throw unavailable();
    return { interrupted: true };
  }
  if (input.phase === "wait") {
    const result = await peer.call("t3_thread_wait", {
      ...target, timeoutMs: input.timeoutMs, untilDelegatedWorkSettled: false, includeFinalMessage: true,
    });
    if (result.threadId !== target.threadId || result.runId !== target.runId) throw unavailable();
    const run = result.resultRun ? record.parse(result.resultRun) : result;
    if (run.runId !== target.runId) throw unavailable();
    const message = result.finalMessage ? record.parse(result.finalMessage) : null;
    const final = message && run.status === "completed" && result.timedOut === false &&
      message.runId === target.runId && typeof message.text === "string" && message.text &&
      !message.textTruncated && !message.finalMessageTruncated && message.nextTextOffset == null;
    return {
      ...target, timedOut: result.timedOut, status: run.status,
      ...(typeof result.nextPosition === "number" && result.nextPosition >= 0 ? { nextPosition: result.nextPosition } : {}),
      ...(final ? { finalMessage: { runId: target.runId, text: message!.text } } : {}),
    };
  }
  const { view, limit, beforePosition, itemId, textOffset } = input;
  const page = await peer.call("t3_thread_read", {
    threadId: target.threadId, view, limit, maxCharsPerItem: 4000, beforePosition, itemId, textOffset,
  });
  // Work's read response carries thread metadata under "thread". A timeline
  // may include inherited messages from a different source thread.
  if (record.parse(page.thread).threadId !== target.threadId) throw unavailable();
  const items = z.array(record).max(16).parse(page.items).flatMap(item =>
    view === "messages" && item.runId === target.runId && item.sourceThreadId === target.threadId &&
    item.visibility === "local" && item.type === "assistant_message" && item.status === "completed" &&
    (item.phase == null || item.phase === "final_answer") && (!item.textTruncated || item.nextTextOffset != null) &&
    typeof item.text === "string" && (!itemId || item.itemId === itemId)
      ? [{ runId: target.runId, type: item.type, status: item.status, itemId: item.itemId,
          text: item.text, nextTextOffset: item.nextTextOffset }]
      : []);
  return { items, earlierPosition: page.earlierPosition };
}

export async function scopedWorkRelay(
  rpc: Rpc, credential: string, input: ScopedWorkRequest, authorize: () => Promise<void>,
  signal: AbortSignal,
) {
  if (!companyBaseMacEnabled()) {
    if (input.phase !== "start") throw unavailable();
    return wallet;
  }
  const resolve = async (grantId: string | null, target?: Target): Promise<Route | null> => {
    const raw = await rpc("scoped_work_route", {
      p_credential: credential, p_room: input.room, p_event: input.event,
      p_capability_digest: input.capabilityDigest, p_grant: grantId,
      p_thread: target?.threadId ?? null, p_run: target?.runId ?? null,
    });
    if (!grantId && z.strictObject({ route: z.literal("wallet") }).safeParse(raw).success) return null;
    const route = routeSchema.parse(raw);
    if (route.grantId !== grantId) throw unavailable();
    return route;
  };
  const route = await resolve(input.phase === "start" ? null : input.grantId);
  if (!route) return wallet;
  const confirm = async (grantId: string, target?: Target) => {
    await authorize();
    const current = await resolve(grantId, target);
    if (!current || JSON.stringify(current) !== JSON.stringify({
      ...route, grantId, ...(target ?? {}),
    })) throw new BoundaryError(403);
  };
  const deadline = AbortSignal.any([signal, AbortSignal.timeout(input.phase === "start" ? 20_000 : 13_000)]);
  const peer = workPeer(route, deadline);
  try {
    if (input.phase === "start") {
      let capabilities;
      try {
        await peer.client.connect(peer.transport, { signal: deadline });
        capabilities = await probe(peer, route, deadline);
      } catch {
        // Discovery carries no conversation and submits no work. Once a grant
        // exists a lost acknowledgement must never trigger a paid second run.
        deadline.throwIfAborted();
        await resolve(null);
        return wallet;
      }
      const { modelSelection, inlineWait } = capabilities;
      const launch = {
        clientRequestId: "relay:" + route.turnId, title: "Assistant conversation",
        hidden: true, scratch: true, unattended: true, modelSelection, message: input.message,
      };
      await authorize();
      const grantId = await grant(rpc, route, peer.endpoint, modelSelection.model, launch);
      await confirm(grantId);
      const target = targetSchema.parse(await peer.call("t3_thread_launch", launch));
      try {
        await confirm(grantId, target);
      } catch (error) {
        await interrupt(peer, target, route.turnId).catch(() => undefined);
        throw error;
      }
      return ScopedWorkResponses.start.parse({ route: "work", grantId, ...target, inlineWait });
    }
    const target = targetSchema.parse(route);
    await authorize();
    await peer.client.connect(peer.transport, { signal: deadline });
    const projected = await follow(peer, input, target, route.turnId);
    try {
      await confirm(input.grantId);
    } catch (error) {
      if (input.phase !== "interrupt") await interrupt(peer, target, route.turnId).catch(() => undefined);
      throw error;
    }
    return ScopedWorkResponses[input.phase].parse(projected);
  } finally {
    await peer.transport.terminateSession().catch(() => undefined);
    await peer.client.close().catch(() => undefined);
  }
}

import { createHash } from "node:crypto";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { isInitializeRequest } from "@modelcontextprotocol/sdk/types.js";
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
// Cleanup and the late consent check address one launched run. SQL names it; no caller does.
const boundSchema = routeSchema.extend({ grantId: uuid, threadId: id, runId: id });
type Bound = z.infer<typeof boundSchema>;
const stopSchema = z.union([z.strictObject({ unavailable: z.literal(true) }), boundSchema]);
// One page of a stop selection: at most 100 launches in grant order, reachable
// or not. "next" is the last grant of a full page and the cursor for the one after.
const pageSchema = z.strictObject({
  targets: z.array(boundSchema).max(100), unavailable: z.number().int().min(0).max(100), next: uuid.optional(),
}).refine(({ targets, unavailable, next }) => {
  const rows = targets.length + unavailable, last = targets.at(-1)?.grantId ?? "";
  return targets.every((row, index) => index === 0 || row.grantId > targets[index - 1]!.grantId)
    && (next === undefined ? rows <= 100 : rows === 100 && next >= last);
});
const wallet = { route: "wallet" } as const;
const bindingHeader = "x-atum-work-binding";
// Private to the broker and a bound Work server. On the initialize response "v1"
// advertises the exact-run consent check and "verified" answers one.
const originalHeader = "x-atum-work-original";
const stopAccepted = new Set(["interrupt_requested", "completed", "failed", "cancelled", "interrupted", "rolled_back"]);
const targetSchema = z.object({ threadId: id, runId: id });
type Target = z.infer<typeof targetSchema>;
const record = z.record(z.string(), z.unknown());
const unavailable = () => new BoundaryError(503);

// Only the trusted broker sees the native Work publication. Bind every POST,
// including initialization, to this specific installation. A legacy Work server
// which ignores the binding can never receive the conversation.
function workPeer(route: Route, signal: AbortSignal, original?: string) {
  const custody = providerCustody();
  const endpoint = route.server.url.slice(0, -4);
  if (!custody || !isAllowedCompanyBaseMacEndpoint(endpoint, companyBaseMacAllowedEndpointSuffixes()))
    throw unavailable();
  const server = openWorkServer(route.server, route.owner, custody);
  const client = new Client({ name: "atum-work", version: "1.0.0" });
  let answered: string | null = null;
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
      let initializing = false;
      try { initializing = !retiring && isInitializeRequest(JSON.parse(String(init.body))); } catch { /* not JSON */ }
      if (initializing && original) headers.set(originalHeader, original);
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
      // Only the accepted reply to the initialize request itself can answer.
      if (initializing) answered = response.headers.get(originalHeader);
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
  const close = async () => {
    await transport.terminateSession().catch(() => undefined);
    await client.close().catch(() => undefined);
  };
  const interrupt = async ({ threadId, runId }: Target) => {
    const ack = await call("t3_thread_interrupt", { threadId, runId, clientRequestId: "relay:" + route.turnId + ":stop" });
    if (ack.threadId !== threadId || ack.runId !== runId || typeof ack.status !== "string" || !stopAccepted.has(ack.status))
      throw unavailable();
  };
  // Once Work has answered, a disconnect during confirmation must not also
  // abort the only stop we can send before SQL knows about the run.
  const cleanup = async (target: Target) => {
    signal = AbortSignal.timeout(5_000);
    await interrupt(target).catch(() => undefined);
  };
  return { client, transport, call, endpoint, close, interrupt, cleanup, original: () => answered };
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

// All cleanup traffic is initialization, one exact interrupt and teardown. The
// target leaves only for an installation that accepted the binding, advertises
// the exact-run check and, read again after that handshake, is still SQL's.
async function ready(route: Bound, signal: AbortSignal) {
  signal.throwIfAborted();
  const peer = workPeer(route, signal);
  try {
    await peer.client.connect(peer.transport, { signal });
    if (peer.original() !== "v1") throw unavailable();
    return peer;
  } catch (error) {
    await peer.close();
    throw error;
  }
}
async function dispatch(peer: ReturnType<typeof workPeer>, route: Bound, current: () => Promise<unknown>) {
  try {
    if (JSON.stringify(await current()) !== JSON.stringify(route)) throw unavailable();
    await peer.interrupt(route);
  } finally {
    await peer.close();
  }
}

/**
 * After a committed withdrawal or manual clear, stop exactly the runs SQL
 * selected, page by page. One deadline of its own, independent of the caller,
 * covers every query and delivery. It never throws: whatever was not confirmed
 * stays unconfirmed, and the committed change is intact.
 */
export async function stopWithdrawnScopedWork(
  rpc: Rpc, operation: "scoped_work_withdrawn_targets" | "scoped_work_cleared_targets", args: Record<string, unknown>,
) {
  const outcome = { stopped: 0, unconfirmed: 0, unavailable: 0, complete: false };
  try {
    const signal = AbortSignal.timeout(5_000);
    const expired = new Promise<never>((_, reject) =>
      signal.addEventListener("abort", () => reject(signal.reason), { once: true }));
    expired.catch(() => undefined);
    // Every target lies beyond the cursor that asked for it, and a next cursor moves forward.
    const read = async (after?: string) => {
      signal.throwIfAborted();
      const page = pageSchema.parse(await Promise.race([rpc(operation, after ? { ...args, p_after: after } : args), expired]));
      if (after && (page.targets[0]?.grantId ?? page.next ?? "~") <= after) throw unavailable();
      return page;
    };
    for (let after: string | undefined, pages = 0; pages < 32; pages++) {
      const { targets, unavailable: undeliverable, next } = await read(after);
      outcome.unavailable += undeliverable;
      outcome.unconfirmed += targets.length;
      for (let index = 0; index < targets.length; index += 4) {
        const wave = targets.slice(index, index + 4);
        const peers = await Promise.all(wave.map(route => ready(route, signal).catch(() => null)));
        if (!peers.some(Boolean)) continue;
        // One read of this same page, begun after every handshake of the wave,
        // must still name each exact route. Other rows on the page may change.
        const fresh = read(after);
        await Promise.all(wave.map((route, slot) => peers[slot] && dispatch(peers[slot], route,
          async () => (await fresh).targets.find(row => row.grantId === route.grantId))
          .then(() => { outcome.stopped++; outcome.unconfirmed--; }, () => undefined)));
      }
      if (!next) { outcome.complete = true; break; }
      after = next;
    }
  } catch {
    // The deadline, a failed query or an incoherent page ends the traversal.
  }
  if (!outcome.complete) console.warn("Scoped Work cleanup incomplete", { operation, ...outcome });
  else if (outcome.stopped || outcome.unconfirmed || outcome.unavailable) console.info("Scoped Work cleanup", { operation, ...outcome });
  return outcome;
}

/**
 * Ask the original installation whether this exact run still holds its local
 * consent. A fresh bound initialization and teardown only: no tool, no content.
 */
export async function confirmScopedWorkOriginal(raw: unknown, signal: AbortSignal) {
  const route = boundSchema.parse(raw);
  const deadline = AbortSignal.any([signal, AbortSignal.timeout(8_000)]);
  const peer = workPeer(route, deadline,
    Buffer.from(JSON.stringify([route.turnId, route.threadId, route.runId])).toString("base64url"));
  try {
    await peer.client.connect(peer.transport, { signal: deadline });
    if (peer.original() !== "verified") throw new BoundaryError(403);
  } finally {
    await peer.close();
  }
}

// Project only the final assistant text for this run. Never return MCP envelopes,
// model metadata, attachments, user messages, tool results or unrelated runs.
async function follow(
  peer: ReturnType<typeof workPeer>, input: Exclude<ScopedWorkRequest, { phase: "start" | "interrupt" }>,
  target: Target,
) {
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
  const turn = {
    p_credential: credential, p_room: input.room, p_event: input.event, p_capability_digest: input.capabilityDigest,
  };
  if (input.phase === "interrupt") {
    // The stop route fences disclosure in SQL before it names the target. The
    // host is checked first. No room proof, probe, follow or content read is involved.
    await authorize();
    const read = async () => stopSchema.parse(await rpc("scoped_work_stop_route", { ...turn, p_grant: input.grantId }));
    const route = await read();
    if ("unavailable" in route || route.grantId !== input.grantId) throw unavailable();
    await dispatch(await ready(route, AbortSignal.any([signal, AbortSignal.timeout(13_000)])), route, read);
    return ScopedWorkResponses.interrupt.parse({ interrupted: true });
  }
  const resolve = async (grantId: string | null, target?: Target): Promise<Route | null> => {
    const raw = await rpc("scoped_work_route", {
      ...turn, p_grant: grantId,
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
        capabilities = peer.original() === "v1" ? await probe(peer, route, deadline) : null;
      } catch {
        // Discovery carries no conversation and submits no work. Once a grant
        // exists a lost acknowledgement must never trigger a paid second run.
        deadline.throwIfAborted();
        await resolve(null);
        return wallet;
      }
      // A bound server that cannot answer the late consent check receives no
      // work. It is reachable, so this is no reason to switch the payer either.
      if (!capabilities) throw unavailable();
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
        await peer.cleanup(target);
        throw error;
      }
      return ScopedWorkResponses.start.parse({ route: "work", grantId, ...target, inlineWait });
    }
    const target = targetSchema.parse(route);
    await authorize();
    await peer.client.connect(peer.transport, { signal: deadline });
    // A new connection can reach an older server after a rollback. Only a
    // capable peer checks the original grant and run before returning content.
    if (peer.original() !== "v1") throw unavailable();
    const projected = await follow(peer, input, target);
    try {
      await confirm(input.grantId);
    } catch (error) {
      await peer.cleanup(target);
      throw error;
    }
    return ScopedWorkResponses[input.phase].parse(projected);
  } finally {
    await peer.close();
  }
}

import "server-only";

import { randomUUID } from "node:crypto";
import { z } from "zod";
import { agentHomePublicationWorker, type AgentHomePublicationSweepResult } from "./agent-home-publication-worker.ts";
import { type Rpc } from "./matrix-authority.ts";
import { cachedMatrixAuthorityConfig, sharedMasAuthority } from "./shared-mas-authority.ts";
import { createServiceRoleClient } from "./supabase/service.ts";

const outboxIdsSchema = z.array(z.string().uuid());

const emptyResult = (): AgentHomePublicationSweepResult => ({
  claimed: 0, published: 0, refused: 0, retryScheduled: 0, completionPending: 0,
  receiptsCompleted: 0, sessionRevocationPending: 0,
});

function addResult(total: AgentHomePublicationSweepResult, result: AgentHomePublicationSweepResult) {
  total.claimed += result.claimed;
  total.published += result.published;
  total.refused += result.refused;
  total.retryScheduled += result.retryScheduled;
  total.completionPending += result.completionPending;
  total.receiptsCompleted += result.receiptsCompleted;
  total.sessionRevocationPending += result.sessionRevocationPending;
}

function publicationEnvironment() {
  const config = cachedMatrixAuthorityConfig(process.env);
  const homeserverUrl = process.env.ATUM_MATRIX_HOMESERVER_URL;
  const service = createServiceRoleClient();
  if (!config || !homeserverUrl || !service) throw new Error("agent_home_publication_not_configured");
  const rpc: Rpc = async (name, args) => {
    const { data, error } = await service.schema("atum").rpc(name, args);
    if (error) throw new Error("agent_home_publication_store_unavailable");
    return data;
  };
  return { config, homeserverUrl, rpc };
}

function runPublicationWorker(
  environment: ReturnType<typeof publicationEnvironment>,
  targetOutboxId: string | undefined,
  sweepOnly: boolean,
) {
  return agentHomePublicationWorker({
    rpc: environment.rpc,
    mas: sharedMasAuthority(environment.config),
    homeserverUrl: environment.homeserverUrl,
    workerId: `${targetOutboxId ? "inline" : "vercel"}:${randomUUID()}`,
    ...(targetOutboxId ? { targetOutboxId, claimLimit: 1 } : {}),
    ...(sweepOnly ? { receiptsSweep: false } : {}),
  });
}

export async function runAgentHomePublicationSweep() {
  return runAgentHomePublication();
}

export async function runAgentHomePublicationInline(outboxId: string) {
  if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iu.test(outboxId)) {
    throw new Error("agent_home_publication_invalid");
  }
  return runAgentHomePublication(outboxId);
}

/** Settlement-gated sweep offers use the same durable worker even before the general rollout flag. */
export async function runAgentHomeSweepPublicationInline(outboxId: string) {
  if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iu.test(outboxId)) {
    throw new Error("agent_home_publication_invalid");
  }
  return runAgentHomePublication(outboxId, true);
}

/**
 * Sweep-only durable recovery. It deliberately bypasses the general agent-home publication flag and
 * claims only settled sweep offers, so a public flag-off canary still retries a future publication
 * deadline instead of stranding the row. Non-sweep rows are never selected or claimed here.
 */
export async function runAgentSweepPublicationSweep() {
  const environment = publicationEnvironment();
  const ids = outboxIdsSchema.parse(await environment.rpc("agent_sweep_pending_publications", { p_limit: 8 }));
  const total = emptyResult();
  const settled = await Promise.allSettled(
    ids.map((outboxId) => runPublicationWorker(environment, outboxId, true)()),
  );
  let firstError: unknown;
  for (const outcome of settled) {
    if (outcome.status === "fulfilled") {
      addResult(total, outcome.value);
    } else if (firstError === undefined) {
      firstError = outcome.reason;
    }
  }
  if (firstError !== undefined) throw firstError;
  return { pending: ids.length, ...total };
}

async function runAgentHomePublication(targetOutboxId?: string, allowDisabledSweep = false) {
  if (!allowDisabledSweep && process.env.ATUM_AGENT_HOME_PUBLICATION_ENABLED !== "true") {
    throw new Error("agent_home_publication_disabled");
  }
  return runPublicationWorker(publicationEnvironment(), targetOutboxId, allowDisabledSweep)();
}

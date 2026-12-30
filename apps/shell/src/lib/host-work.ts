import { createHash, timingSafeEqual } from "node:crypto";
import { hasPartialReadFailure, type T3McpServer } from "./work-route.ts";
import { BoundaryError, failure, reply } from "./connection-device-flow.ts";
import { admitHostBackend, boundaryOf, isRecord, reauthenticateHost, type HostBackendDeps } from "./host-backend.ts";

const HOST_WORK_IDENTITY_KEYS = ["agent", "generation", "operationId", "owner", "processCredentialId"] as const;
const WORK_BUNDLE_OPTIONAL_KEYS = new Set(["sinceRevision", "includeSubscriptions"]);
const SHA256_HEX = /^[a-f0-9]{64}$/u;
const WORK_BUNDLE_REVISION_DOMAIN = "atum.host.work-bundle.v1\0";
const EXPIRY_KEYS = new Set(["expiresAt", "expires_at"]);
const WORK_BUNDLE_ELISION_EXPIRY_MARGIN_MS = 120_000;

function filterActiveT3McpServers(servers: readonly T3McpServer[], now: number): T3McpServer[] {
  return servers.filter(server =>
    isRecord(server) && typeof server.expiresAt === "number" && Number.isFinite(server.expiresAt) && server.expiresAt > now);
}

function validateWorkSelectionResult(result: unknown): { selection: unknown } {
  if (!isRecord(result) || !Object.hasOwn(result, "selection")) throw new BoundaryError(503);
  return { selection: result.selection };
}

function validateWorkSubscriptionsResult(result: unknown): { subscriptions: unknown[] } {
  if (!isRecord(result) || !Array.isArray(result.subscriptions)) throw new BoundaryError(503);
  return { subscriptions: result.subscriptions };
}

function validateBundleWorkSubscriptionsResult(result: unknown): { subscriptions: unknown[] } {
  if (hasPartialReadFailure(result)) throw new BoundaryError(503);
  return validateWorkSubscriptionsResult(result);
}

function validateT3McpServersResult(result: unknown): { servers: T3McpServer[] } {
  if (!isRecord(result) || !Array.isArray(result.servers)) throw new BoundaryError(503);
  return { servers: result.servers as T3McpServer[] };
}

function validateBundleT3McpServersResult(result: unknown): { servers: T3McpServer[] } {
  if (hasPartialReadFailure(result)) throw new BoundaryError(503);
  const validated = validateT3McpServersResult(result);
  for (const server of validated.servers) {
    if (!isRecord(server) || typeof server.expiresAt !== "number" || !Number.isFinite(server.expiresAt)) {
      throw new BoundaryError(503);
    }
  }
  return validated;
}

function canonicalJson(value: unknown): string {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map(item => (item === undefined ? "null" : canonicalJson(item))).join(",")}]`;
  const record = value as Record<string, unknown>;
  const keys = Object.keys(record).filter(key => record[key] !== undefined).sort();
  return `{${keys.map(key => `${JSON.stringify(key)}:${canonicalJson(record[key])}`).join(",")}}`;
}

function containsExpiryKey(value: unknown): boolean {
  if (value === null || typeof value !== "object") return false;
  if (Array.isArray(value)) return value.some(containsExpiryKey);
  for (const [key, entry] of Object.entries(value as Record<string, unknown>)) {
    if (EXPIRY_KEYS.has(key) && entry !== undefined) return true;
    if (containsExpiryKey(entry)) return true;
  }
  return false;
}

type BoundaryErrorInstance = InstanceType<typeof BoundaryError>;

function clientBoundaryError(error: unknown): BoundaryErrorInstance | null {
  const mapped = boundaryOf(error);
  return mapped instanceof BoundaryError && mapped.status >= 400 && mapped.status < 500 ? mapped : null;
}

function digestsEqual(left: string, right: string): boolean {
  const leftBytes = Buffer.from(left, "utf8");
  const rightBytes = Buffer.from(right, "utf8");
  return leftBytes.byteLength === rightBytes.byteLength && timingSafeEqual(leftBytes, rightBytes);
}

interface HostWorkDeps extends HostBackendDeps {
  /** workAgentEnrollments(rpc, env, providerCustody): SQL checks the agent's live runtime credential and returns the
   * sealed grants of its place on each open Mac; the grants are opened here and never leave this process but in the reply. */
  enrollments(credential: string): Promise<{ enrollments: unknown[] }>;
}

/**
 * Self-work slice A, lane P: work.agent.enrollment for the cloud stager. The same enrolled host and the same
 * runtime bearer as the Google broker (host-google.ts): the body names exactly what the bearer already says, and
 * SQL decides which Macs and grants. The reply carries bearer material, so it is never cached or logged.
 */
export function hostWork(deps: HostWorkDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential } = await admitHostBackend(request, deps, HOST_WORK_IDENTITY_KEYS);
      const result = await deps.enrollments(credential);
      // Same enrolled host, same identity: a bearer revoked or replaced while the grants were opened never releases them.
      await reauthenticateHost(request, deps, authority);
      if (!Array.isArray(result.enrollments)) throw new BoundaryError(503);
      return reply(result);
    } catch (error) { return failure(boundaryOf(error)); }
  };
}

interface HostT3McpDeps extends HostBackendDeps {
  servers(credential: string, owner: string): Promise<{ servers: T3McpServer[] }>;
}

export function hostT3McpServers(deps: HostT3McpDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential } = await admitHostBackend(request, deps, HOST_WORK_IDENTITY_KEYS);
      const raw = await deps.servers(credential, authority.owner);
      await reauthenticateHost(request, deps, authority);
      const { servers } = validateT3McpServersResult(raw);
      return reply({ servers: filterActiveT3McpServers(servers, Date.now()) });
    } catch (error) { return failure(boundaryOf(error)); }
  };
}

interface HostWorkSettlementsDeps extends HostBackendDeps {
  /** workAgentSettlements(rpc): SQL checks the agent's live runtime credential and returns only that agent's reports. */
  settlements(credential: string): Promise<{ settlements: unknown[] }>;
}

/**
 * Self-work, atum.work-route/1.1: work.agent.settlements for the cloud stager, read exactly as hostWork reads the
 * enrollments: the same enrolled host and runtime bearer, a body that is the bound identity and nothing else (the agent,
 * account and device are the bearer's, never the caller's). The reply is content-free; a bearer revoked or replaced during
 * the read releases nothing.
 */
export function hostWorkSettlements(deps: HostWorkSettlementsDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential } = await admitHostBackend(request, deps, HOST_WORK_IDENTITY_KEYS);
      const result = await deps.settlements(credential);
      await reauthenticateHost(request, deps, authority);
      if (!Array.isArray(result.settlements)) throw new BoundaryError(503);
      return reply(result);
    } catch (error) { return failure(boundaryOf(error)); }
  };
}

interface HostWorkSubscriptionsDeps extends HostBackendDeps {
  /** workAgentSubscriptions(rpc): SQL checks the agent's live runtime credential and returns only that agent's consent view. */
  subscriptions(credential: string): Promise<{ subscriptions: unknown[] }>;
}

/**
 * Self-work slice B, atum.work-route/1.2: work.agent.subscriptions for the cloud stager, read exactly as hostWork reads the enrollments: the
 * same enrolled host and runtime bearer, a body that is the bound identity and nothing else (the agent, account and Macs are the bearer's, never
 * the caller's). The reply carries no grant and nothing sealed, but it still is never cached; a bearer revoked or replaced during the read
 * releases nothing.
 */
export function hostWorkSubscriptions(deps: HostWorkSubscriptionsDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential } = await admitHostBackend(request, deps, HOST_WORK_IDENTITY_KEYS);
      const raw = await deps.subscriptions(credential);
      await reauthenticateHost(request, deps, authority);
      const result = validateWorkSubscriptionsResult(raw);
      return reply(result);
    } catch (error) { return failure(boundaryOf(error)); }
  };
}

interface HostWorkSelectionDeps extends HostBackendDeps {
  selection(credential: string): Promise<{selection: unknown}>;
}
/** 1.3 selection shares host admission and credential reauthentication. */
export function hostWorkSelection(deps: HostWorkSelectionDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const {authority,credential} = await admitHostBackend(request,deps,HOST_WORK_IDENTITY_KEYS);
      const raw = await deps.selection(credential);
      await reauthenticateHost(request,deps,authority);
      const result = validateWorkSelectionResult(raw);
      return reply(result);
    } catch(error) { return failure(boundaryOf(error)); }
  };
}

export type HostWorkBundleUnavailableReason = "unavailable" | "disabled";

export type HostWorkBundleSection<T> =
  | { status: "ok"; data: T }
  | { status: "unavailable"; reason: HostWorkBundleUnavailableReason };

export interface HostWorkBundleSections {
  workSelection: HostWorkBundleSection<{ selection: unknown }>;
  workSubscriptions: HostWorkBundleSection<{ subscriptions: unknown[] }>;
  t3McpServers: HostWorkBundleSection<{ servers: T3McpServer[] }>;
}

export type HostWorkBundleResponse =
  | { schemaVersion: 1; unchanged: true; revision: string }
  | ({ schemaVersion: 1; unchanged: false; revision: string } & HostWorkBundleSections);

export interface HostWorkBundleDeps extends HostBackendDeps {
  selection(credential: string): Promise<{ selection: unknown }>;
  subscriptions(credential: string): Promise<{ subscriptions: unknown[] }>;
  servers(credential: string, owner: string): Promise<{ servers: T3McpServer[] }>;
  now?: () => number;
}

function isWorkBundleBody(body: Record<string, unknown>): boolean {
  for (const required of HOST_WORK_IDENTITY_KEYS) {
    if (!Object.hasOwn(body, required)) return false;
  }
  for (const key of Object.keys(body)) {
    if (!(HOST_WORK_IDENTITY_KEYS as readonly string[]).includes(key) && !WORK_BUNDLE_OPTIONAL_KEYS.has(key)) {
      return false;
    }
  }
  if (Object.hasOwn(body, "sinceRevision") && (typeof body.sinceRevision !== "string" || !SHA256_HEX.test(body.sinceRevision))) {
    return false;
  }
  if (Object.hasOwn(body, "includeSubscriptions") && typeof body.includeSubscriptions !== "boolean") {
    return false;
  }
  return true;
}

export function workBundleRevision(sections: HostWorkBundleSections): string {
  return createHash("sha256")
    .update(WORK_BUNDLE_REVISION_DOMAIN)
    .update(canonicalJson(sections))
    .digest("hex");
}

function hasImminentT3McpExpiry(servers: readonly T3McpServer[], now: number): boolean {
  if (!Number.isFinite(now)) return true;
  const cutoff = now + WORK_BUNDLE_ELISION_EXPIRY_MARGIN_MS;
  for (const server of servers) {
    if (!isRecord(server)) return true;
    const { expiresAt, ...rest } = server as Record<string, unknown>;
    if (typeof expiresAt !== "number" || !Number.isFinite(expiresAt) || expiresAt <= cutoff) {
      return true;
    }
    if (containsExpiryKey(rest)) return true;
  }
  return false;
}

export function hasExpiringBundlePayload(sections: HostWorkBundleSections, now: number): boolean {
  if (sections.workSelection.status === "ok" && containsExpiryKey(sections.workSelection.data)) return true;
  if (sections.workSubscriptions.status === "ok" && containsExpiryKey(sections.workSubscriptions.data)) return true;
  if (sections.t3McpServers.status === "ok") {
    const { servers, ...rest } = sections.t3McpServers.data as Record<string, unknown>;
    if (!Array.isArray(servers) || containsExpiryKey(rest)) return true;
    return hasImminentT3McpExpiry(servers as readonly T3McpServer[], now);
  }
  return false;
}

function hasDegradedBundleSection(sections: HostWorkBundleSections): boolean {
  return (sections.workSelection.status === "unavailable" && sections.workSelection.reason === "unavailable")
    || (sections.workSubscriptions.status === "unavailable" && sections.workSubscriptions.reason === "unavailable")
    || (sections.t3McpServers.status === "unavailable" && sections.t3McpServers.reason === "unavailable");
}

/**
 * Consolidated S2 host work read (REQ-INFRA-OPT-VERCEL-POLL-01 Wave 2A): authenticates the enrolled host
 * and runtime binding once, resolves work-selection, work-subscriptions, and t3-mcp-servers in parallel via
 * their exact shared readers, re-authenticates once before releasing any state, isolates per-section 5xx
 * unavailability without masking 4xx revocation/auth denials, and elides unchanged payloads only when all
 * requested sections are healthy and no expiring credentials are present.
 */
export function hostWorkBundle(deps: HostWorkBundleDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      const { authority, credential, body } = await admitHostBackend(request, deps, isWorkBundleBody);
      const sinceRevision = typeof body.sinceRevision === "string" ? body.sinceRevision : undefined;
      const includeSubscriptions = body.includeSubscriptions !== false;

      const [selectionSettled, subscriptionsSettled, serversSettled] = await Promise.allSettled([
        Promise.resolve().then(() => deps.selection(credential)).then(validateWorkSelectionResult),
        includeSubscriptions
          ? Promise.resolve().then(() => deps.subscriptions(credential)).then(validateBundleWorkSubscriptionsResult)
          : Promise.resolve(null),
        Promise.resolve().then(() => deps.servers(credential, authority.owner)).then(validateBundleT3McpServersResult),
      ]);

      // Auth/binding/client 4xx denials from any section fail the entire bundle closed (never downgraded to partial 200).
      const clientErrors: BoundaryErrorInstance[] = [];
      for (const settled of [selectionSettled, subscriptionsSettled, serversSettled]) {
        if (settled.status === "rejected") {
          const clientError = clientBoundaryError(settled.reason);
          if (clientError) clientErrors.push(clientError);
        }
      }
      if (clientErrors.length > 0) {
        throw clientErrors.find(err => err.status === 401 || err.status === 403) ?? clientErrors[0];
      }

      // Same enrolled host, same identity: a bearer revoked or replaced during the reads releases nothing (not even unchanged:true).
      await reauthenticateHost(request, deps, authority);

      const now = deps.now ? deps.now() : Date.now();
      const workSelection: HostWorkBundleSections["workSelection"] = selectionSettled.status === "fulfilled"
        ? { status: "ok", data: selectionSettled.value }
        : { status: "unavailable", reason: "unavailable" };
      const workSubscriptions: HostWorkBundleSections["workSubscriptions"] = !includeSubscriptions
        ? { status: "unavailable", reason: "disabled" }
        : subscriptionsSettled.status === "fulfilled" && subscriptionsSettled.value !== null
          ? { status: "ok", data: subscriptionsSettled.value }
          : { status: "unavailable", reason: "unavailable" };
      const t3McpServers: HostWorkBundleSections["t3McpServers"] = serversSettled.status === "fulfilled"
        ? { status: "ok", data: { servers: filterActiveT3McpServers(serversSettled.value.servers, now) } }
        : { status: "unavailable", reason: "unavailable" };

      const sections: HostWorkBundleSections = { workSelection, workSubscriptions, t3McpServers };
      const revision = workBundleRevision(sections);

      // Never return unchanged:true when any section is degraded or carries an expiring credential/token within 120s.
      const canElide = sinceRevision !== undefined
        && !hasDegradedBundleSection(sections)
        && !hasExpiringBundlePayload(sections, now)
        && digestsEqual(sinceRevision, revision);

      if (canElide) {
        return reply({ schemaVersion: 1, unchanged: true, revision } satisfies HostWorkBundleResponse);
      }
      return reply({
        schemaVersion: 1,
        unchanged: false,
        revision,
        ...sections,
      } satisfies HostWorkBundleResponse);
    } catch (error) { return failure(boundaryOf(error)); }
  };
}

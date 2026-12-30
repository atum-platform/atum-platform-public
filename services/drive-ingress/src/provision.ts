import { provisionPersonalLayout } from "./personal-layout.ts";
import { randomBytes } from "node:crypto";
import { COMPANY_SPACE_EDITOR_ROLE, COMPANY_SPACE_MANAGER_ROLE, COMPANY_SPACE_VIEWER_ROLE, CompanySpaceError,
  companySpaceSession, type CompanySpaceConfig } from "./company-space.ts";
import { ensurePersonalHome, graphServiceToken, invalidateServiceAccountToken, OpenCloudPrivateError, type OpenCloudPrivateConfig } from "./opencloud-private.ts";
import { sameResource, validResource, type ResourceId } from "./workspace-rules.ts";

export interface DriveProvisionConfig extends OpenCloudPrivateConfig {
  issuer: string;
  graphOrigin: string;
  supabaseUrl: string;
  supabaseServiceRoleKey: string;
  /**
   * The quota every new personal space must carry, in bytes (ATUM_DRIVE_USER_QUOTA_BYTES).
   * OpenCloud stamps it on the space when the home is created (OC_SPACES_MAX_QUOTA: a space
   * created without a requested quota gets the maximum); production's render.py derives this
   * from that same setting. A new account whose space reports another quota (or none, which is
   * unlimited) is never published: the event is retried with the SQL's backoff (5 s doubling to
   * an hour) under graph_drive_quota_mismatch, so a late quota heals by itself and a wrong one
   * stays visible in the outbox's last_error_code. The worker (provision-main.ts) refuses to start
   * without it; only tests and one-off scripts may leave it unset.
   */
  userQuotaBytes?: number;
  /** Present only while Team Space company files are enabled for this worker. */
  companySpaceQuotaBytes?: number;
  companyFilesPort?: number;
  /**
   * The `atum_drive_ingress` credential (public gateway key + its short-lived role JWT) the company-file broker
   * uses for the 0279 `_v12` functions, which are not granted to service_role. Absent: the v2 file routes answer 503.
   */
  companyFilesIngress?: { apiKey: string; authorityToken: string };
  companyDataOrigin?: string;
  companyCustodianUsername?: string;
  graphApplicationId?: string;
}

export interface ClaimedDriveWork {
  id: string;
  leaseToken: string;
  action: "provision" | "suspend" | "restore";
  principal: string;
  issuer: string;
  subject: string;
  username: string;
  storageIdentity: string;
  mappingState: string;
  principalKind: string;
  principalState: string;
  opencloudUserId?: string;
  personalSpaceId?: string;
}

export class ProvisioningError extends Error {
  readonly code: string;
  readonly retry: boolean;
  constructor(code: string, retry: boolean) { super(code); this.code = code; this.retry = retry; }
}

function required(env: Record<string, string | undefined>, name: string): string {
  const value = env[name];
  if (!value || value.trim() !== value || /[\r\n\0]/.test(value)) throw new Error(`missing_${name}`);
  return value;
}

function baseUrl(value: string, label: string, allowInsecure = false): string {
  const url = new URL(value);
  if ((url.protocol !== "https:" && !(allowInsecure && url.protocol === "http:")) || url.username || url.password || url.search || url.hash) throw new Error(`invalid_${label}`);
  return url.toString();
}

/** Bytes, a whole number from 1 MiB to 16 TiB; anything else stops startup. */
function quotaBytes(value: string | undefined): number | undefined {
  if (value === undefined) return undefined;
  const bytes = Number(value);
  if (!/^[1-9][0-9]{0,13}$/.test(value) || !Number.isSafeInteger(bytes) || bytes < 2 ** 20 || bytes > 2 ** 44)
    throw new Error("invalid_ATUM_DRIVE_USER_QUOTA_BYTES");
  return bytes;
}

/**
 * The provisioning worker's configuration: driveProvisionConfig, with the per-person quota
 * required. Every account the worker publishes is open to anyone who signs in, so a worker
 * started without the quota (a stale or hand-made env file) stops instead of publishing
 * unlimited spaces.
 */
export function driveProvisionWorkerConfig(env: Record<string, string | undefined> = process.env): DriveProvisionConfig {
  const config = driveProvisionConfig(env);
  if (config.userQuotaBytes === undefined) throw new Error("missing_ATUM_DRIVE_USER_QUOTA_BYTES");
  return config;
}

/** Native OpenCloud credentials live only in the private provisioning worker. */
export function driveProvisionConfig(env: Record<string, string | undefined> = process.env,
  testOptions: { allowInsecureTransport?: boolean } = {}): DriveProvisionConfig {
  const userQuotaBytes = quotaBytes(env.ATUM_DRIVE_USER_QUOTA_BYTES);
  const companySpaceQuotaBytes = quotaBytes(env.ATUM_DRIVE_COMPANY_SPACE_QUOTA_BYTES);
  const companyFilesPort = companySpaceQuotaBytes === undefined ? undefined : Number(required(env, "ATUM_DRIVE_COMPANY_FILES_PORT"));
  if (companyFilesPort !== undefined && (!Number.isSafeInteger(companyFilesPort) || companyFilesPort < 1024 || companyFilesPort > 65535))
    throw new Error("invalid_ATUM_DRIVE_COMPANY_FILES_PORT");
  const ingressApiKey = env.ATUM_DRIVE_COMPANY_FILES_API_KEY;
  const ingressToken = env.ATUM_DRIVE_COMPANY_FILES_AUTHORITY_TOKEN;
  if ((ingressApiKey === undefined) !== (ingressToken === undefined)
    || (ingressApiKey !== undefined && (companySpaceQuotaBytes === undefined || !ingressApiKey || !ingressToken)))
    throw new Error("invalid_ATUM_DRIVE_COMPANY_FILES_INGRESS");
  const companyDataOrigin = companySpaceQuotaBytes === undefined ? undefined
    : baseUrl(required(env, "ATUM_DRIVE_OPENCLOUD_TRANSFER_ORIGIN"), "company_data_origin", true);
  if (companyDataOrigin !== undefined && new URL(companyDataOrigin).pathname !== "/")
    throw new Error("invalid_company_data_origin");
  const companyCustodianUsername = companySpaceQuotaBytes === undefined ? undefined
    : required(env, "ATUM_DRIVE_COMPANY_CUSTODIAN_USERNAME");
  if (companyCustodianUsername !== undefined && !/^[A-Z][A-Z0-9]{2,63}$/u.test(companyCustodianUsername))
    throw new Error("invalid_ATUM_DRIVE_COMPANY_CUSTODIAN_USERNAME");
  const graphApplicationId = companySpaceQuotaBytes === undefined ? undefined
    : required(env, "ATUM_DRIVE_GRAPH_APPLICATION_ID");
  if (graphApplicationId !== undefined && !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u.test(graphApplicationId))
    throw new Error("invalid_ATUM_DRIVE_GRAPH_APPLICATION_ID");
  return {
    issuer: baseUrl(required(env, "ATUM_DRIVE_MAS_ISSUER"), "issuer"),
    graphOrigin: baseUrl(required(env, "ATUM_DRIVE_GRAPH_ORIGIN"), "graph_origin", true),
    gatewayUrl: baseUrl(required(env, "ATUM_DRIVE_CS3_GATEWAY_URL"), "cs3_gateway", true),
    serviceAccountId: required(env, "ATUM_DRIVE_SERVICE_ACCOUNT_ID"),
    serviceAccountSecret: required(env, "ATUM_DRIVE_SERVICE_ACCOUNT_SECRET"),
    machineAuthKey: required(env, "ATUM_DRIVE_MACHINE_AUTH_KEY"),
    supabaseUrl: baseUrl(required(env, "ATUM_DRIVE_SUPABASE_URL"), "supabase_url", testOptions.allowInsecureTransport === true),
    supabaseServiceRoleKey: required(env, "ATUM_DRIVE_SUPABASE_SERVICE_ROLE_KEY"),
    ...(userQuotaBytes !== undefined ? { userQuotaBytes } : {}),
    ...(companySpaceQuotaBytes !== undefined ? { companySpaceQuotaBytes } : {}),
    ...(companyFilesPort !== undefined ? { companyFilesPort } : {}),
    ...(ingressApiKey !== undefined && ingressToken !== undefined
      ? { companyFilesIngress: { apiKey: ingressApiKey, authorityToken: ingressToken } } : {}),
    ...(companyDataOrigin !== undefined ? { companyDataOrigin } : {}),
    ...(companyCustodianUsername !== undefined ? { companyCustodianUsername } : {}),
    ...(graphApplicationId !== undefined ? { graphApplicationId } : {}),
  };
}

async function json(response: Response): Promise<any> {
  const data = new Uint8Array(await response.arrayBuffer());
  if (data.byteLength > 16384) throw new ProvisioningError("graph_invalid_response", false);
  try { return JSON.parse(new TextDecoder().decode(data)); }
  catch { throw new ProvisioningError("graph_invalid_response", false); }
}

function graphUrl(config: DriveProvisionConfig, path: string): URL {
  return new URL(`graph/v1.0/${path}`, config.graphOrigin);
}

function graphFailure(response: Response, operation: string): ProvisioningError {
  // No response body enters an error or log: Graph can include directory data.
  const retry = response.status === 408 || response.status === 429 || response.status >= 500;
  return new ProvisioningError(`${operation}_http_${response.status}`, retry);
}

async function graph(config: DriveProvisionConfig, token: string, path: string, init: RequestInit = {}, request = fetch): Promise<Response> {
  try {
    const response = await request(graphUrl(config, path), {
      ...init, redirect: "error", signal: AbortSignal.timeout(10000),
      headers: { "x-access-token": token, Accept: "application/json", ...(init.headers ?? {}) },
    });
    if (response.status === 401) invalidateServiceAccountToken(config, token);
    return response;
  } catch { throw new ProvisioningError("graph_transport", true); }
}

interface GraphUser { id: string; onPremisesSamAccountName: string; }
interface GraphDrive { id: string; quota?: { total?: unknown } }

function checkedUser(value: any, username: string): GraphUser {
  if (!value || typeof value.id !== "string" || !/^[A-Za-z0-9-]{1,255}$/.test(value.id)
    || value.onPremisesSamAccountName !== username) throw new ProvisioningError("graph_user_mismatch", false);
  return value as GraphUser;
}

function checkedDrive(value: any): GraphDrive {
  if (!value || typeof value.id !== "string" || value.id.length < 1 || value.id.length > 512) throw new ProvisioningError("graph_drive_invalid", false);
  return value as GraphDrive;
}

/**
 * Reconciles the exact immutable username before any POST.  An uncertain create
 * is therefore retried only through GET-by-username, never through a blind
 * second create.  These endpoints are documented by OpenCloud's v7.2 Libre
 * Graph API: POST/GET users and the user drive navigation property.
 */
export async function reconcileGraphAccount(work: ClaimedDriveWork, config: DriveProvisionConfig, request = fetch): Promise<{ userId: string; spaceId: string }> {
  if (work.action !== "provision") throw new ProvisioningError("graph_suspend_api_unverified", false);
  const published = work.mappingState === "active" && Boolean(work.opencloudUserId && work.personalSpaceId);
  if (work.mappingState !== "provisioning" && !published) throw new ProvisioningError("mapping_not_pending", false);
  const guard = () => guardWork(work, config, request);
  await guard();
  const token = await graphServiceToken(config);
  const account = encodeURIComponent(work.username);
  await guard();
  let userResponse = await graph(config, token, `users/${account}`, {}, request);
  if (userResponse.status === 404) {
    if (published) throw new ProvisioningError("graph_user_mismatch", false);
    // `passwordProfile.password` is required by the documented Graph user
    // creation shape. It is generated per request, never persisted or logged,
    // and Basic auth is disabled at the ingress/OpenCloud configuration.
    const password = randomBytes(36).toString("base64url");
    await guard();
    const create = await graph(config, token, "users", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ displayName: work.username, onPremisesSamAccountName: work.username, passwordProfile: { password } }),
    }, request);
    if (!create.ok) throw graphFailure(create, "graph_create");
    userResponse = create;
  } else if (!userResponse.ok) throw graphFailure(userResponse, "graph_lookup");
  const user = checkedUser(await json(userResponse), work.username);
  if (published && user.id !== work.opencloudUserId) throw new ProvisioningError("graph_user_mismatch", false);
  if (!published) { await guard(); await ensurePersonalHome(config, user.id, work.username); }
  await guard();
  const driveResponse = await graph(config, token, `users/${encodeURIComponent(user.id)}/drive`, {}, request);
  if (!driveResponse.ok) throw graphFailure(driveResponse, "graph_personal_space");
  const drive = checkedDrive(await json(driveResponse));
  if (published && drive.id !== work.personalSpaceId) throw new ProvisioningError("graph_drive_mismatch", false);
  // A new person's space must carry the configured quota before it is published: a space with
  // another quota or none (unlimited) could fill the shared data volume. A replay of an already
  // published account (the owner's predates quotas) is not re-judged.
  if (!published && config.userQuotaBytes !== undefined && Number(drive.quota?.total) !== config.userQuotaBytes)
    throw new ProvisioningError("graph_drive_quota_mismatch", true);
  await provisionPersonalLayout(config, { userId: user.id, spaceId: drive.id }, guard);
  return { userId: user.id, spaceId: drive.id };
}

async function reconcileGraphState(work: ClaimedDriveWork, config: DriveProvisionConfig, request = fetch): Promise<void> {
  if (!work.opencloudUserId || !work.personalSpaceId) throw new ProvisioningError("mapping_not_published", false);
  // A later domain transition may supersede an event before it is claimed.
  // The newer outbox event reconciles Graph; this stale event makes no mutation.
  const expected = work.action === "restore" ? "active" : "suspended";
  if (work.mappingState !== expected) return;
  await guardWork(work, config, request);
  const token = await graphServiceToken(config);
  const path = `users/${encodeURIComponent(work.opencloudUserId)}`;
  await guardWork(work, config, request);
  const response = await graph(config, token, path, {}, request);
  if (!response.ok) throw graphFailure(response, "graph_lookup");
  const user = checkedUser(await json(response), work.username);
  if (user.id !== work.opencloudUserId) throw new ProvisioningError("graph_user_mismatch", false);
  const enabled = work.action === "restore";
  await guardWork(work, config, request);
  const patch = await graph(config, token, path, { method: "PATCH", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ accountEnabled: enabled }) }, request);
  if (!patch.ok) throw graphFailure(patch, "graph_account_state");
  await guardWork(work, config, request);
  const check = await graph(config, token, path, {}, request);
  if (!check.ok) throw graphFailure(check, "graph_lookup");
  const confirmed = await json(check);
  if (checkedUser(confirmed, work.username).id !== user.id || confirmed.accountEnabled !== enabled)
    throw new ProvisioningError("graph_account_state_unconfirmed", true);
}

async function rpc(config: DriveProvisionConfig, name: string, body: object, request = fetch): Promise<any> {
  let response: Response;
  try {
    response = await request(new URL(`rest/v1/rpc/${name}`, config.supabaseUrl), {
      method: "POST", redirect: "error", signal: AbortSignal.timeout(10000),
      headers: { Authorization: `Bearer ${config.supabaseServiceRoleKey}`, apikey: config.supabaseServiceRoleKey,
        "Content-Type": "application/json", Accept: "application/json", "Content-Profile": "atum", "Accept-Profile": "atum" }, body: JSON.stringify(body),
    });
  } catch { throw new ProvisioningError("authority_transport", true); }
  if (!response.ok) throw new ProvisioningError(`authority_http_${response.status}`, response.status >= 500);
  return json(response);
}

async function guardWork(work: ClaimedDriveWork, config: DriveProvisionConfig, request: typeof fetch): Promise<void> {
  if (work.issuer !== config.issuer || !/^[0-9A-HJKMNP-TV-Z]{26}$/.test(work.subject)
    || work.username !== work.subject) throw new ProvisioningError("authority_identity_invalid", false);
  const facts = await rpc(config, "drive_provision_guard", { p_id: work.id, p_lease_token: work.leaseToken }, request);
  if (!facts) throw new ProvisioningError("authority_lease_lost", true);
  if (facts.issuer !== work.issuer || facts.subject !== work.subject || facts.username !== work.username)
    throw new ProvisioningError("authority_identity_invalid", false);
  if (facts.principalKind !== "human" || facts.boundAsAgent === true) throw new ProvisioningError("authority_not_human", false);
  const expected = work.action === "suspend" ? "suspended" : "active";
  if (facts.principalState !== expected || (work.action !== "provision" && facts.mappingState !== expected))
    throw new ProvisioningError("authority_state_changed", true);
  if (work.action === "provision" && !["provisioning", "active"].includes(facts.mappingState))
    throw new ProvisioningError("authority_state_changed", true);
}

/** Performs one leased work item; callers may loop it in a private worker process. */
export async function runOneDriveProvisioning(config: DriveProvisionConfig, request = fetch): Promise<"idle" | "complete" | "retry" | "blocked"> {
  let work: ClaimedDriveWork | null;
  try { work = await rpc(config, "drive_provision_claim", {}, request) as ClaimedDriveWork | null; }
  catch (error) {
    // Schema reloads and temporary transport failure must not terminate the
    // polling process. Credential/configuration failures still surface.
    if (error instanceof ProvisioningError && error.retry) return "retry";
    throw error;
  }
  if (!work) return "idle";
  if (!work.id || !work.leaseToken || !work.action || !work.principal || !work.username) throw new ProvisioningError("authority_claim_invalid", false);
  try {
    if (work.action === "provision") {
      const account = await reconcileGraphAccount(work, config, request);
      await guardWork(work, config, request);
      const finished = await rpc(config, "drive_mapping_provision_finish", {
        p_principal: work.principal, p_opencloud_user_id: account.userId, p_personal_space_id: account.spaceId,
      }, request);
      const result = Array.isArray(finished) ? finished[0] : finished;
      if (result?.state !== "active") throw new ProvisioningError("authority_finish_not_active", true);
    } else if (work.action === "suspend" || work.action === "restore") {
      await reconcileGraphState(work, config, request);
    } else throw new ProvisioningError("authority_claim_invalid", false);
    const settled = await rpc(config, "drive_provision_settle", { p_id: work.id, p_lease_token: work.leaseToken, p_result: "complete" }, request);
    const outcome = settled === true ? "complete" : "retry";
    logLine(`drive_provision action=${["provision", "suspend", "restore"].includes(work.action) ? work.action : "other"} result=${outcome}${outcome === "retry" ? " code=settle_unacknowledged" : ""}`);
    return outcome;
  } catch (error) {
    const failure = error instanceof ProvisioningError ? error : error instanceof OpenCloudPrivateError
      ? new ProvisioningError(error.code, error.code !== "cs3_identity_mismatch") : new ProvisioningError("provisioner_unexpected", true);
    const result = failure.retry ? "retry" : "blocked";
    // One line per failed item, closed codes only (no principal, subject or space): the host's
    // metrics count `result=blocked` and `result=retry` lines into the provisioning alarm.
    logLine(`drive_provision action=${["provision", "suspend", "restore"].includes(work.action) ? work.action : "other"} result=${result} code=${/^[a-z0-9_]{1,64}$/.test(failure.code) ? failure.code : "other"}`);
    const settled = await rpc(config, "drive_provision_settle", { p_id: work.id, p_lease_token: work.leaseToken,
      p_result: result, p_error_code: failure.code }, request);
    return settled === true ? result : "retry";
  }
}

/** The worker's log: journald in production (the container's output). */
function logLine(line: string): void { console.warn(line); }

/**
 * Works through the queue until it is empty (or `limit` items), so a burst of first connects is
 * not served one item per poll interval. A `retry` ends the round: whatever failed waits for its
 * SQL backoff, and the worker for its next poll.
 */
export async function drainDriveProvisioning(config: DriveProvisionConfig, request = fetch, limit = 25): Promise<number> {
  let done = 0;
  while (done < limit) {
    const result = await runOneDriveProvisioning(config, request);
    if (result === "idle" || result === "retry") break;
    done += 1;
  }
  return done;
}

export interface ClaimedCompanySpaceWork {
  schemaVersion: 1;
  id: string;
  leaseToken: string;
  action: "provision" | "reconcile";
  companyId: string;
  companyGeneration: number;
  spaceGeneration: number;
  displayName: string;
  spaceAlias: string;
  spaceId?: string;
  rootResource?: ResourceId;
  quotaBytes?: number;
  members: Array<{ principal: string; opencloudUserId: string }>;
}

type CompanySession = Awaited<ReturnType<typeof companySpaceSession>>;
type CompanySessionFactory = (
  config: DriveProvisionConfig & CompanySpaceConfig,
  guard: () => Promise<void>,
  request: typeof fetch,
) => Promise<CompanySession>;

function checkedCompanyWork(value: unknown): ClaimedCompanySpaceWork | null {
  if (value === null) return null;
  const work = value as Partial<ClaimedCompanySpaceWork>;
  const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
  if (!work || typeof work !== "object" || work.schemaVersion !== 1
    || typeof work.id !== "string" || !uuid.test(work.id)
    || typeof work.leaseToken !== "string" || !uuid.test(work.leaseToken)
    || !["provision", "reconcile"].includes(String(work.action))
    || typeof work.companyId !== "string" || !uuid.test(work.companyId)
    || !Number.isSafeInteger(work.companyGeneration) || Number(work.companyGeneration) < 1
    || !Number.isSafeInteger(work.spaceGeneration) || Number(work.spaceGeneration) < 1
    || typeof work.displayName !== "string" || work.displayName !== work.displayName.trim()
    || [...work.displayName].length < 1 || [...work.displayName].length > 120
    || work.spaceAlias !== `project/atum-company-${work.companyId}`
    || work.spaceId !== undefined && (typeof work.spaceId !== "string" || !/^[!-~]{1,512}$/u.test(work.spaceId))
    || work.rootResource !== undefined && !validResource(work.rootResource)
    || work.quotaBytes !== undefined && (!Number.isSafeInteger(work.quotaBytes)
      || Number(work.quotaBytes) < 2 ** 20 || Number(work.quotaBytes) > 2 ** 44)
    || [work.spaceId, work.rootResource, work.quotaBytes].filter(value => value !== undefined).length % 3 !== 0
    || !Array.isArray(work.members) || work.members.length > 100
    || work.members.some(member => !member || typeof member !== "object"
      || typeof member.principal !== "string" || !uuid.test(member.principal)
      || typeof member.opencloudUserId !== "string" || !/^[A-Za-z0-9-]{1,255}$/u.test(member.opencloudUserId))
    || new Set(work.members.map(member => member.principal)).size !== work.members.length
    || new Set(work.members.map(member => member.opencloudUserId)).size !== work.members.length) {
    throw new ProvisioningError("company_space_claim_invalid", false);
  }
  return work as ClaimedCompanySpaceWork;
}

/** One company-Space provider effect through the existing Drive provisioner. */
export async function runOneCompanySpaceProvisioning(
  config: DriveProvisionConfig,
  request = fetch,
  sessionFactory: CompanySessionFactory = companySpaceSession,
): Promise<"idle" | "complete" | "retry" | "blocked"> {
  if (config.companySpaceQuotaBytes === undefined) return "idle";
  let work: ClaimedCompanySpaceWork | null;
  try { work = checkedCompanyWork(await rpc(config, "company_drive_space_claim", {}, request)); }
  catch (error) {
    if (error instanceof ProvisioningError && error.retry) return "retry";
    throw error;
  }
  if (!work) return "idle";

  const guard = async () => {
    const facts = await rpc(config, "company_drive_space_guard", {
      p_id: work!.id, p_lease_token: work!.leaseToken,
    }, request);
    if (!facts || facts.companyId !== work!.companyId || Number(facts.spaceGeneration) !== work!.spaceGeneration)
      throw new ProvisioningError("company_space_authority_changed", true);
  };

  try {
    const session = await sessionFactory(config as DriveProvisionConfig & CompanySpaceConfig, guard, request);
    const space = await session.reconcileSpace(work.companyId, work.displayName);
    if (work.spaceId !== undefined && work.spaceId !== space.id
      || work.rootResource !== undefined && !sameResource(work.rootResource, space.rootResource)
      || work.quotaBytes !== undefined && work.quotaBytes !== space.quotaBytes) {
      throw new ProvisioningError("company_space_binding_mismatch", false);
    }

    const desired = new Map(work.members.map(member => [member.opencloudUserId, member.principal]));
    const current = await session.permissions(space.id);
    const managed = new Set(current.flatMap(permission =>
      permission.roles.some(role => role === COMPANY_SPACE_VIEWER_ROLE || role === COMPANY_SPACE_EDITOR_ROLE
        || role === COMPANY_SPACE_MANAGER_ROLE)
        ? permission.userIds.filter(userId => userId !== config.serviceAccountId && userId !== session.custodianId) : []));
    for (const userId of [...managed].filter(userId => !desired.has(userId)).sort())
      await session.reconcileMember(space.id, userId, null);
    for (const userId of [...desired.keys()].sort())
      await session.reconcileMember(space.id, userId, COMPANY_SPACE_VIEWER_ROLE);

    await guard();
    const settled = await rpc(config, "company_drive_space_settle", {
      p_id: work.id, p_lease_token: work.leaseToken, p_result: "complete", p_error_code: null,
      p_space_id: space.id, p_root_resource: space.rootResource, p_quota_bytes: space.quotaBytes,
      p_member_principals: work.members.map(member => member.principal).sort(),
    }, request);
    const outcome = settled === true ? "complete" : "retry";
    logLine(`company_space_provision action=${work.action} result=${outcome}${outcome === "retry" ? " code=settle_unacknowledged" : ""}`);
    return outcome;
  } catch (error) {
    const failure = error instanceof CompanySpaceError
      ? new ProvisioningError(error.code, error.retry)
      : error instanceof ProvisioningError ? error
        : error instanceof OpenCloudPrivateError
          ? new ProvisioningError(error.code, error.code !== "cs3_identity_mismatch")
          : new ProvisioningError("company_space_unexpected", true);
    const result = failure.retry ? "retry" : "blocked";
    logLine(`company_space_provision action=${work.action} result=${result} code=${/^[a-z0-9_]{1,128}$/u.test(failure.code) ? failure.code : "other"}`);
    const settled = await rpc(config, "company_drive_space_settle", {
      p_id: work.id, p_lease_token: work.leaseToken, p_result: result, p_error_code: failure.code,
      p_space_id: null, p_root_resource: null, p_quota_bytes: null, p_member_principals: null,
    }, request);
    return settled === true ? result : "retry";
  }
}

export async function drainCompanySpaceProvisioning(
  config: DriveProvisionConfig,
  request = fetch,
  limit = 25,
): Promise<number> {
  let done = 0;
  while (done < limit) {
    const result = await runOneCompanySpaceProvisioning(config, request);
    if (result === "idle" || result === "retry") break;
    done += 1;
  }
  return done;
}

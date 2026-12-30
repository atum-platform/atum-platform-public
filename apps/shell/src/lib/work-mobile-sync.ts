import { createHash, randomUUID } from "node:crypto";
import { z } from "zod";
import {
  WorkDesktopPeerAssertionMintResponseSchema,
  WorkDesktopPeerEntrySchema,
  WorkDesktopPeerHostSetResponseSchema,
} from "@atum/protocol";
import { workDesktopPeerAssertionSigner } from "./atum-work-desktop-peer-assertion.ts";
import { readBoundedEmpty, readBoundedJson as readBoundedJsonBody } from "./http-body.ts";
import {
  NO_STORE_HEADERS,
  UUID_LOWER_RE,
  asPlainObject as asRecord,
  bearerToken,
  findForbiddenHeader,
  hasJsonContentType,
  noStoreJson,
  validIntrospectedAccessToken,
} from "./http-guards.ts";
import {
  introspectedRequestIdentity,
  MatrixAuthorityError,
  nativeDomainAdmission,
  type MasAuthority,
  type MatrixAuthorityConfig,
  type Rpc,
} from "./matrix-authority.ts";

export type WorkMobileSyncRouteAction = "hosts" | "assertion";

export type WorkMobileSyncErrorCode =
  | "invalid"
  | "unauthenticated"
  | "capability_off"
  | "caller_denied"
  | "company_host_restricted"
  | "target_unknown"
  | "target_offline"
  | "target_unavailable"
  | "rate_limited"
  | "signer_unavailable"
  | "unavailable";

const ERROR_STATUS: Record<WorkMobileSyncErrorCode, number> = {
  invalid: 400,
  unauthenticated: 401,
  capability_off: 403,
  caller_denied: 403,
  company_host_restricted: 403,
  target_unknown: 404,
  target_offline: 409,
  target_unavailable: 409,
  rate_limited: 429,
  signer_unavailable: 503,
  unavailable: 503,
};

const UUID_RE = UUID_LOWER_RE;
const ASSERTION_MAX_BODY_BYTES = 4_096;

const RESPONSE_HEADERS = {
  ...NO_STORE_HEADERS,
  Vary: "Authorization",
} as const;

const RATE_LIMIT_CONFIG = {
  hosts: { count: 60, windowSeconds: 60 },
  mint: { count: 30, windowSeconds: 60 },
} as const;

const hostSchema = WorkDesktopPeerHostSetResponseSchema.omit({ ok: true, deviceServiceId: true });
const entryShape = WorkDesktopPeerEntrySchema.shape;

const snapshotRowSchema = z.strictObject({
  deviceServiceId: entryShape.deviceServiceId,
  displayName: entryShape.displayName,
  enrollmentEpoch: entryShape.enrollmentEpoch,
  livenessState: entryShape.livenessState,
  lastSeenAt: entryShape.lastSeenAt,
  companyRestricted: z.boolean(),
  host: hostSchema.nullable(),
});

const snapshotSchema = z.strictObject({
  ownerPrincipal: entryShape.deviceServiceId,
  hosts: z.array(snapshotRowSchema),
});

const callerDeniedSchema = z.strictObject({
  error: z.literal("caller_denied"),
});

const admittedResponseSchema = z.discriminatedUnion("status", [
  z.strictObject({ status: z.literal("admitted"), ownerPrincipal: entryShape.deviceServiceId }),
  z.strictObject({ status: z.literal("unavailable") }),
  z.strictObject({ status: z.literal("invalid") }),
  z.strictObject({
    status: z.literal("ok"),
    ownerPrincipal: entryShape.deviceServiceId,
    snapshot: snapshotSchema,
  }),
  z.strictObject({ status: z.literal("capability_off") }),
  z.strictObject({ status: z.literal("caller_denied") }),
  z.strictObject({
    status: z.literal("rate_limited"),
    retryAfterSeconds: z.number().int().min(1).max(86_400),
  }),
]);

export const WorkMobileSyncHostsResponseSchema = z.strictObject({
  revision: z.string().min(1),
  hosts: z.array(WorkDesktopPeerEntrySchema),
});

export const WorkMobileSyncAssertionRequestSchema = z.strictObject({
  targetDeviceServiceId: entryShape.deviceServiceId,
});

type SnapshotRow = z.infer<typeof snapshotRowSchema>;
type WorkMobileSyncAdmissionConfig = Pick<
  MatrixAuthorityConfig,
  "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId"
>;

export interface WorkMobileSyncRateLimitResult {
  allowed: boolean;
  retryAfterSeconds?: number;
}

export interface MatrixWorkMobileSyncOptions {
  enabled?: () => boolean;
  targetAudience?: () => "internal" | "public";
  signer?: () => ReturnType<typeof workDesktopPeerAssertionSigner>;
  nowMs?: () => number;
  checkRateLimit?: (
    owner: string,
    kind: "hosts" | "mint",
  ) => Promise<WorkMobileSyncRateLimitResult>;
}

const MAS_ID_RE = /^[0-7][0-9A-HJKMNP-TV-Z]{25}$/u;
const MAS_SESSION_PAGE = 100;
const DEVICE_SCOPES = ["urn:matrix:client:device:", "urn:matrix:org.matrix.msc2967.client:device:"];

/** The server-side reference to the phone session behind a mobile binding. It stays between Shell, SQL and MAS. */
export const WorkMobileSessionReferenceSchema = z.strictObject({
  masUser: z.string().regex(MAS_ID_RE),
  clientId: z.string().regex(MAS_ID_RE),
  sessionIds: z.array(z.string().regex(MAS_ID_RE)).min(1).max(MAS_SESSION_PAGE)
    .refine((ids) => new Set(ids).size === ids.length),
});
export type WorkMobileSessionReference = z.infer<typeof WorkMobileSessionReferenceSchema>;

const masSession = z.object({
  type: z.literal("oauth2-session"),
  id: z.string().regex(MAS_ID_RE),
  attributes: z.object({
    user_id: z.string(), client_id: z.string(), finished_at: z.null(), scope: z.string(),
  }),
});
const masSessionPage = z.object({
  data: z.array(masSession).max(MAS_SESSION_PAGE),
  links: z.object({ next: z.null().optional() }),
});
const masUser = z.object({
  data: z.object({
    type: z.literal("user"), id: z.string(),
    attributes: z.object({ locked_at: z.string().nullable(), deactivated_at: z.string().nullable() }),
  }),
});

/** Every active MAS session of one user on one client. Throws unless the list is complete and exactly theirs. */
async function activeSessions(adminRead: MasAuthority["adminRead"], user: string, clientId: string) {
  if (!adminRead || !MAS_ID_RE.test(user) || !MAS_ID_RE.test(clientId)) throw new Error("mas_unavailable");
  const query = new URLSearchParams({
    "filter[user]": user, "filter[client]": clientId, "filter[status]": "active",
    "page[first]": String(MAS_SESSION_PAGE), count: "false",
  });
  const { data } = masSessionPage.parse(await adminRead(`/api/admin/v1/oauth2-sessions?${query}`));
  if (data.some(({ attributes: a }) => a.user_id !== user || a.client_id !== clientId)) throw new Error("mas_unavailable");
  return data;
}

/**
 * The sessions a phone's bearer can belong to. A combined token names its device, so that is exact. A legacy domain
 * token names none: it is bound to all of that client's sessions, and ending any one of them ends the binding.
 */
async function mobileSessionReference(
  mas: Pick<MasAuthority, "adminRead">, identity: ReturnType<typeof introspectedRequestIdentity>,
): Promise<WorkMobileSessionReference | null> {
  const device = identity.combinedProof?.deviceId;
  const sessions = (await activeSessions(mas.adminRead, identity.subject, identity.clientId)).filter((session) =>
    device === undefined
    || session.attributes.scope.split(" ").some((scope) => DEVICE_SCOPES.some((prefix) => scope === prefix + device)));
  if (sessions.length === 0) return null;
  return WorkMobileSessionReferenceSchema.parse({
    masUser: identity.subject, clientId: identity.clientId, sessionIds: sessions.map((session) => session.id).sort(),
  });
}

/** Both the mobile routes and the online check gate on this, so turning a phone off reaches its open sessions. */
async function mobileEntitled(rpc: Rpc, owner: string, targetAudience: "internal" | "public"): Promise<boolean> {
  const policy = asRecord(await rpc("roster_policy_effective", { p_owner: owner }));
  return policy?.audience === "internal" || (policy?.audience === "public" && targetAudience === "public");
}

const phoneEnabled = () => process.env.ATUM_WORK_PHONE_ENABLED === "true";
const phoneAudience = () => (process.env.ATUM_WORK_PHONE_AUDIENCE === "public" ? "public" : "internal");

/** Reads the phone's current standing for one check. Throws on any outage, so the caller denies without a removal. */
export async function mobilePeerSessionState(
  mas: Pick<MasAuthority, "adminRead">, rpc: Rpc, owner: string, session: unknown,
): Promise<"active" | "revoked" | "capability_off"> {
  const reference = WorkMobileSessionReferenceSchema.parse(session);
  const { adminRead } = mas;
  if (!adminRead) throw new Error("mas_unavailable");
  if (!phoneEnabled() || !(await mobileEntitled(rpc, owner, phoneAudience()))) return "capability_off";
  const [sessions, account] = await Promise.all([
    activeSessions(adminRead, reference.masUser, reference.clientId),
    // Locking a MAS account leaves its sessions listed as active.
    adminRead(`/api/admin/v1/users/${reference.masUser}`).then((raw) => masUser.parse(raw).data),
  ]);
  if (account.id !== reference.masUser) throw new Error("mas_unavailable");
  const active = new Set(sessions.map((entry) => entry.id));
  return account.attributes.locked_at === null && account.attributes.deactivated_at === null
    && reference.sessionIds.every((id) => active.has(id)) ? "active" : "revoked";
}

class InvalidRequestError extends Error {
  constructor() {
    super("invalid");
  }
}

export function workMobileSyncErrorResponse(
  code: WorkMobileSyncErrorCode,
  retryAfterSeconds?: number,
): Response {
  return Response.json(
    { error: code },
    {
      status: ERROR_STATUS[code],
      headers:
        retryAfterSeconds === undefined
          ? RESPONSE_HEADERS
          : { ...RESPONSE_HEADERS, "Retry-After": String(retryAfterSeconds) },
    },
  );
}

const workMobileSyncJson = (body: unknown, status = 200): Response => noStoreJson(body, status, RESPONSE_HEADERS);

function isAdmittedIosClient(config: WorkMobileSyncAdmissionConfig, clientId: string): boolean {
  return (
    (config.iosDomainClientId !== undefined && clientId === config.iosDomainClientId)
    || (config.iosCombinedClientId !== undefined && clientId === config.iosCombinedClientId)
  );
}

function currentHost(row: SnapshotRow, nowMs: number) {
  const h = row.host;
  return !row.companyRestricted && h && h.enrollmentEpoch === row.enrollmentEpoch && h.expiresAtMs > nowMs
    ? h
    : null;
}

async function requireEmptyBody(request: Request): Promise<void> {
  // Next's Node adapter discards GET streams, including chunked bodies.
  if (request.headers.has("transfer-encoding")) throw new InvalidRequestError();
  const declaredLength = request.headers.get("content-length");
  if (declaredLength !== null && declaredLength.trim() !== "0") {
    throw new InvalidRequestError();
  }
  try {
    await readBoundedEmpty(request);
  } catch {
    throw new InvalidRequestError();
  }
}

async function readBoundedJson(request: Request, maxBytes: number): Promise<unknown> {
  if (!hasJsonContentType(request)) {
    throw new InvalidRequestError();
  }
  try {
    return await readBoundedJsonBody(request, maxBytes, {
      checkContentLength: "decimal",
      requireBody: true,
      requireNonEmpty: true,
    });
  } catch {
    throw new InvalidRequestError();
  }
}

function freshCallerId(targetDeviceServiceId: string): string {
  let callerId = randomUUID().toLowerCase();
  while (callerId === targetDeviceServiceId) {
    callerId = randomUUID().toLowerCase();
  }
  return callerId;
}

/**
 * Handler for `/api/matrix/v1/work/mobile-sync/hosts` and `/api/matrix/v1/work/mobile-sync/assertion`.
 * Fail-closed behind `ATUM_WORK_PHONE_ENABLED === "true"`, iOS MAS clients (`ios_domain` / `ios_combined`),
 * and `ATUM_WORK_PHONE_AUDIENCE` (`internal` vs `public`) via `atum.roster_policy_effective`.
 * Reuses `workDesktopPeerAssertionSigner` (`ATUM_WORK_DESKTOP_PEER_ASSERTION_*` + `/api/work/desktop-peer/jwks`)
 * so Atum Mobile connects directly to live Desktop `0.20.88` + Work `0.1.47` T3 Code remote servers.
 */
export function matrixWorkMobileSync(
  config: WorkMobileSyncAdmissionConfig,
  mas: Pick<MasAuthority, "introspect" | "adminRead">,
  rpc: Rpc,
  options: MatrixWorkMobileSyncOptions = {},
) {
  const native = nativeDomainAdmission(config);
  const isEnabled = options.enabled ?? phoneEnabled;
  const getTargetAudience = options.targetAudience ?? phoneAudience;
  const getSigner = options.signer ?? (() => workDesktopPeerAssertionSigner(process.env));
  const getNowMs = options.nowMs ?? (() => Date.now());
  const customRateLimit = options.checkRateLimit;

  return async (request: Request, action: WorkMobileSyncRouteAction): Promise<Response> => {
    try {
      if (findForbiddenHeader(request.headers)) {
        return workMobileSyncErrorResponse("capability_off");
      }

      const expectedMethod = action === "hosts" ? "GET" : "POST";
      if (request.method !== expectedMethod) {
        return new Response(null, {
          status: 405,
          headers: { ...RESPONSE_HEADERS, Allow: expectedMethod },
        });
      }

      if (new URL(request.url).search) {
        return workMobileSyncErrorResponse("invalid");
      }

      if (!isEnabled()) {
        return workMobileSyncErrorResponse("capability_off");
      }

      const token = bearerToken(request);
      if (!token) {
        return workMobileSyncErrorResponse("unauthenticated");
      }

      const introspected = validIntrospectedAccessToken(await mas.introspect(token), native.issuer, Date.now() / 1000);
      if (!introspected) {
        return workMobileSyncErrorResponse("unauthenticated");
      }

      if (!isAdmittedIosClient(config, introspected.client_id)) {
        return workMobileSyncErrorResponse("capability_off");
      }

      const identity = introspectedRequestIdentity(
        introspected,
        native,
        token,
        request.headers.get("x-atum-matrix-authorization"),
      );

      const kind = action === "hosts" ? "hosts" : "mint";
      let ownerPrincipal: string;
      let raw: unknown;
      if (customRateLimit === undefined) {
        const invalidHostsBody = action === "hosts" && await requireEmptyBody(request).then(() => false, () => true);
        const cfg = RATE_LIMIT_CONFIG[kind];
        // The database admission transaction must finish before reading sessions from MAS.
        // This charges every assertion attempt, including malformed bodies and failed mints.
        const admitted = admittedResponseSchema.safeParse(
          await rpc(`work_mobile_sync_${kind}_admitted`, {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
            p_target_audience: getTargetAudience(),
            p_limit: cfg.count,
            p_window_seconds: cfg.windowSeconds,
            ...(invalidHostsBody ? { p_read_hosts: false } : {}),
          }).catch(() => null),
        );
        if (!admitted.success) return workMobileSyncErrorResponse("unavailable");
        const result = admitted.data;
        if (result.status === "rate_limited") return workMobileSyncErrorResponse("rate_limited", result.retryAfterSeconds);
        if (result.status !== "ok" && result.status !== "admitted") return workMobileSyncErrorResponse(result.status);
        if (invalidHostsBody) return workMobileSyncErrorResponse("invalid");
        if ((result.status === "ok") !== (action === "hosts")) return workMobileSyncErrorResponse("unavailable");
        ownerPrincipal = result.ownerPrincipal;
        if (result.status === "ok") raw = result.snapshot;
      } else {
        const owner = asRecord(await rpc("matrix_resolve_principal", {
          p_issuer: identity.issuer, p_subject: identity.subject,
        }));
        if (typeof owner?.principal !== "string" || !UUID_RE.test(owner.principal)) {
          return workMobileSyncErrorResponse("unavailable");
        }
        ownerPrincipal = owner.principal;
        if (!(await mobileEntitled(rpc, ownerPrincipal, getTargetAudience()))) {
          return workMobileSyncErrorResponse("capability_off");
        }
        const rate = await customRateLimit(ownerPrincipal, kind);
        if (!rate.allowed) return workMobileSyncErrorResponse("rate_limited", rate.retryAfterSeconds);
        if (action === "hosts") await requireEmptyBody(request);
      }

      let targetDeviceServiceId: string | null = null;
      if (action === "assertion") {
        const body = WorkMobileSyncAssertionRequestSchema.safeParse(
          await readBoundedJson(request, ASSERTION_MAX_BODY_BYTES),
        );
        if (!body.success) return workMobileSyncErrorResponse("invalid");
        targetDeviceServiceId = body.data.targetDeviceServiceId;
      }

      // The caller id and session reference are recorded with the assertion id before it is signed, so the target can
      // later ask the platform whether this phone still stands. Neither is ever returned to the phone.
      const assertionId = randomUUID();
      const callerId = targetDeviceServiceId === null ? null : freshCallerId(targetDeviceServiceId);
      try {
        if (targetDeviceServiceId === null) {
          if (customRateLimit) raw = await rpc("work_mobile_sync_hosts", { p_owner: ownerPrincipal, p_target: null });
        } else {
          const session = await mobileSessionReference(mas, identity);
          if (!session) return workMobileSyncErrorResponse("unauthenticated");
          raw = await rpc("work_mobile_sync_mint", {
            p_owner: ownerPrincipal,
            p_target: targetDeviceServiceId,
            p_caller: callerId,
            p_assertion_id: assertionId,
            p_session: session,
          });
        }
      } catch {
        // Only a returned caller_denied is a policy decision. SQL failures are outages.
        return workMobileSyncErrorResponse("unavailable");
      }
      if (callerDeniedSchema.safeParse(raw).success) {
        return workMobileSyncErrorResponse("caller_denied");
      }
      const parsed = snapshotSchema.safeParse(raw);
      if (!parsed.success || parsed.data.ownerPrincipal !== ownerPrincipal) {
        return workMobileSyncErrorResponse("unavailable");
      }
      // Body streaming and the policy lookup can outlast a token or host advertisement.
      if (introspected.exp <= Date.now() / 1000) return workMobileSyncErrorResponse("unauthenticated");
      const nowMs = getNowMs();
      if (action === "hosts") {
        const ids = new Set(parsed.data.hosts.map((row) => row.deviceServiceId));
        if (ids.size !== parsed.data.hosts.length) {
          return workMobileSyncErrorResponse("unavailable");
        }
        const rows = [...parsed.data.hosts]
          .sort((a, b) => (a.deviceServiceId < b.deviceServiceId ? -1 : a.deviceServiceId > b.deviceServiceId ? 1 : 0))
          .map((row) => {
            const h = currentHost(row, nowMs);
            return WorkDesktopPeerEntrySchema.parse({
              deviceServiceId: row.deviceServiceId,
              displayName: row.displayName,
              enrollmentEpoch: row.enrollmentEpoch,
              livenessState: row.livenessState,
              lastSeenAt: row.lastSeenAt,
              reachable: h !== null && row.livenessState === "online",
              endpoint: h?.endpoint ?? null,
              environmentId: h?.environmentId ?? null,
              routeEpoch: h?.routeEpoch ?? null,
              expiresAtMs: h?.expiresAtMs ?? null,
            });
          });
        const revision = createHash("sha256").update(JSON.stringify(rows)).digest("hex");
        const wire = WorkMobileSyncHostsResponseSchema.parse({ revision, hosts: rows });
        return workMobileSyncJson(wire, 200);
      }

      if (parsed.data.hosts.length === 0) {
        return workMobileSyncErrorResponse("target_unknown");
      }
      if (parsed.data.hosts.length !== 1) {
        return workMobileSyncErrorResponse("unavailable");
      }
      const target = parsed.data.hosts[0]!;
      if (target.deviceServiceId !== targetDeviceServiceId) {
        return workMobileSyncErrorResponse("unavailable");
      }
      if (target.companyRestricted) {
        return workMobileSyncErrorResponse("company_host_restricted");
      }
      if (target.livenessState !== "online") {
        return workMobileSyncErrorResponse("target_offline");
      }
      const h = currentHost(target, nowMs);
      if (!h) {
        return workMobileSyncErrorResponse("target_unavailable");
      }

      let signer: ReturnType<typeof workDesktopPeerAssertionSigner>;
      try {
        signer = getSigner();
      } catch {
        return workMobileSyncErrorResponse("signer_unavailable");
      }

      let minted: { assertion: string; expiresAt: number };
      try {
        minted = signer.mint(
          {
            sub: ownerPrincipal,
            caller: { id: callerId!, epoch: 0, kind: "mobile" },
            target: {
              id: target.deviceServiceId,
              epoch: target.enrollmentEpoch,
              route: h.routeEpoch,
            },
            env: h.environmentId,
          },
          Math.floor(nowMs / 1000),
          assertionId,
        );
      } catch {
        return workMobileSyncErrorResponse("signer_unavailable");
      }

      const wire = WorkDesktopPeerAssertionMintResponseSchema.safeParse({
        assertion: minted.assertion,
        expiresAt: minted.expiresAt,
        endpoint: h.endpoint,
        environmentId: h.environmentId,
        targetDeviceServiceId: target.deviceServiceId,
        targetEnrollmentEpoch: target.enrollmentEpoch,
        targetRouteEpoch: h.routeEpoch,
      });
      if (!wire.success) {
        return workMobileSyncErrorResponse("unavailable");
      }
      return workMobileSyncJson(wire.data, 200);
    } catch (error) {
      if (error instanceof InvalidRequestError) {
        return workMobileSyncErrorResponse("invalid");
      }
      if (error instanceof MatrixAuthorityError) {
        if (error.status === 401) return workMobileSyncErrorResponse("unauthenticated");
        if (error.status === 403) return workMobileSyncErrorResponse("capability_off");
        if (error.status === 400) return workMobileSyncErrorResponse("invalid");
        if (error.status === 429) {
          return workMobileSyncErrorResponse("rate_limited", error.retryAfterSeconds);
        }
        return workMobileSyncErrorResponse("unavailable");
      }
      return workMobileSyncErrorResponse("unavailable");
    }
  };
}

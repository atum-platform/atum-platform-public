// @vitest-environment node
import { NextRequest } from "next/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

/**
 * Matrix authority routes authenticate their own bearer; the two public Look
 * Pack reads authenticate content by digest/schema instead. The browser-session
 * middleware must let each one through. Route unit tests call handlers directly and never
 * cross the middleware. That gap has needed four separate fixes, the latest for
 * the Store's pets, company wallet and cloud files (ST2). This walks the real
 * route table and every member of each vocabulary a route resolves itself, so
 * neither a new route file nor a new member can skip the check.
 */

const state = vi.hoisted(() => ({ browserSession: vi.fn(), service: vi.fn(), mas: vi.fn(), rpc: vi.fn() }));
vi.mock("server-only", () => ({}));
vi.mock("@supabase/ssr", () => ({ createServerClient: state.browserSession }));
vi.mock("@/lib/supabase/config", () => ({
  getSupabaseConfig: () => ({ url: "https://supabase.example", anonKey: "test-only" }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: state.service }));
vi.mock("@/lib/matrix-authority", async (original) => ({
  ...(await original<typeof import("@/lib/matrix-authority")>()),
  masAuthority: () => ({
    introspect: (...args: unknown[]) => state.mas("introspect", ...args),
    session: (...args: unknown[]) => state.mas("session", ...args),
    userStatus: (...args: unknown[]) => state.mas("userStatus", ...args),
    userMatrixId: (...args: unknown[]) => state.mas("userMatrixId", ...args),
    agentUser: (...args: unknown[]) => state.mas("agentUser", ...args),
  }),
}));

import { CLOUD_CONTROLLER_OPERATIONS } from "@/lib/matrix-cloud-controller";
import { CLOUD_AGENT_HOME_ROUTES } from "@/lib/cloud-controller-agent-home";
import { MATRIX_CLOUD_ENROLLMENT_ACTIONS, MATRIX_CLOUD_RESOURCES, matrixCloudResource } from "@/lib/matrix-cloud-routes";
import { MATRIX_COMPANY_ROUTE_ACTIONS } from "@/lib/matrix-company-routes";
import { MATRIX_V1_ROUTES, type MatrixV1HttpMethod } from "@/lib/matrix-v1-router";
import { bypassesBrowserSession, middleware } from "./middleware";

const METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"] as const;
type Params = Record<string, string | string[]>;
type Handler = (request: Request, context: { params: Promise<Params> }) => Response | Promise<Response>;
type RouteModule = Partial<Record<(typeof METHODS)[number], Handler>>;

// The route table as Next serves it: one module per route.ts, imported for real.
const routeModules = import.meta.glob("./app/api/matrix/**/route.ts") as Record<string, () => Promise<RouteModule>>;

const UUID = "7c9e6679-7425-40de-944b-e07fc1f90ae7";
const BOT_API_HOST_PATHS = [
  ["ingress", "photo-upload"],
  ["ingress", "admit"],
  ["webhook", "claim"],
  ["webhook", "complete"],
  ["outbound", "claim"],
  ["outbound", "complete"],
] as const;
// One value each route serves per format-shaped dynamic segment. A new segment
// name fails until it has a value here, so its route is checked like the rest.
const SEGMENT_SAMPLES: Record<string, string> = {
  assistantId: UUID, botId: UUID, routineId: UUID, deviceServiceId: UUID, companyId: UUID, projectId: UUID, channelId: UUID, fileId: UUID, postId: UUID,
  cardId: UUID, proposalId: UUID, invitationId: UUID, linkId: UUID, orderId: UUID, taskId: UUID, runId: UUID,
  conversationId: UUID, entitlementId: UUID, purchaseId: UUID, grantId: UUID, captureId: UUID,
  requestId: UUID, moveId: UUID, contactId: UUID, memberRef: "A".repeat(43), id: UUID, sha256: "ab".repeat(32), slug: "moon",
  generation: "2", roomId: "!peer:atumplatform.com", sessionId: UUID, phoneId: UUID,
};
// Where the controller contract addresses each executor operation
// (spec/cloud-execution/v1 §4.2, spec/cloud-task-files/v1). The operations are
// the controller's own list: a new one fails until it has a path here.
const CONTROLLER_OPERATION_PATHS: Record<string, string[]> = {
  agent: ["agent"], devices: ["devices"], occurrences: ["occurrences"], cursors: ["cursors"], access: ["access"],
  "model-fallback": ["model-fallback"], "google-token": ["google-token"], "daily-cap-notice": ["daily-cap-notice"],
  sweeps: ["executors", UUID, "sweeps"],
  lease: ["lease"], invocations: ["invocations"], session: ["executors", UUID, "session"],
  identity: ["executors", UUID, "identity"], trust: ["executors", UUID, "trust"], files: ["executors", UUID, "files"],
};
const cloudPaths = () => [
  ...Object.keys(MATRIX_CLOUD_RESOURCES).map((name) => [name]),
  ["enrollments", UUID], ...MATRIX_CLOUD_ENROLLMENT_ACTIONS.map((action) => ["enrollments", UUID, action]),
];
// Segments a route resolves itself. Every member is checked, read from the code
// that serves it. A new catch-all fails until it has an entry here.
const VOCABULARIES: Record<string, () => Params[]> = {
  "/api/matrix/v1/app-bots/host/[...path]": () => [["bots"], ...["moon", "andy", "skinexa"].flatMap(slug => [
    ...["lease", "session", "device", "turns", "maintenance"].map(operation => ["bots", slug, operation]),
    ["bots", slug, "turns", "unpublished"], ["bots", slug, "turns", UUID, "published"],
    ...BOT_API_HOST_PATHS.map(([resource, operation]) => ["bots", slug, "bot-api", resource, operation]),
  ])].map(path => ({ path })),
  "/api/matrix/v1/companies/[companyId]/[action]": () => [...MATRIX_COMPANY_ROUTE_ACTIONS].map((action) => ({ action })),
  "/api/matrix/v1/invite-links/[action]": () => ["preview", "redeem"].map((action) => ({ action })),
  "/api/matrix/v1/companies/[companyId]/invitations/[invitationId]/[action]": () =>
    ["accept", "decline", "cancel", "resend"].map((action) => ({ action })),
  "/api/matrix/v1/companies/[companyId]/channels/[channelId]/[action]": () =>
    ["join", "leave", "invite", "accept", "decline", "cancel", "remove", "update-metadata", "set-visibility", "archive", "restore"]
      .map((action) => ({ action })),
  "/api/matrix/v1/cloud/[...path]": () => cloudPaths().map((path) => ({ path })),
  "/api/matrix/web/v1/cloud/[...path]": () => cloudPaths().map((path) => ({ path })),
  // The controller dispatches in code across three handlers. Only its executor
  // operations are a list, so its fixed branches are named here.
  "/api/matrix/v1/cloud/controller/[...path]": () => [
    ["assignments"], ["executors", UUID, "reader"], ["executors", UUID, "reader-verification"], ["executors", UUID, "pet"],
    ["executors", UUID, "profiles"], ["executors", UUID, "sources"],
    ["executors", UUID, "source-authority"], ["executors", UUID, "device-fleet"], ["executors", UUID, "chats"], ["executors", UUID, "recall"],
    ["executors", UUID, "group", "claim"], ["executors", UUID, "group", "fence"], ["executors", UUID, "group", "publish"],
    ["executors", UUID, "conversation"],
    ["executors", UUID, "jobs"],
    ...["resolve", "reconcile", "fire"].map(operation => ["executors", UUID, "jobs", operation]),
    ["executors", UUID, "routines"], ["executors", UUID, "routines", "inventory"], ["executors", UUID, "routines", "commands"],
    ["executors", UUID, "browser-import", "recipient-key"], ["executors", UUID, "browser-import", "commands"],
    ["executors", UUID, "definition"], ["executors", UUID, "definition", "instructions"],
    ...CLOUD_AGENT_HOME_ROUTES.map(([, template]) => template
      .replace(":executor", UUID).replace(":moveId", UUID).split("/")),
    ...CLOUD_CONTROLLER_OPERATIONS.map((operation) => {
      const path = CONTROLLER_OPERATION_PATHS[operation];
      if (!path) throw new Error(`No contract path for controller operation ${operation}; add one above.`);
      return path;
    }),
    ["company-channel-rooms"], ["company-channel-rooms", "assignment"], ["company-channel-rooms", "work"],
    ["company-channel-rooms", "conversation-work"], ["company-channel-rooms", "conversation"],
    ["company-channel-rooms", "plan"], ["company-channel-rooms", "reconciled"],
    ...["lease", "session", "custody"].map((operation) => ["company-channel-rooms", UUID, operation]),
    ["company-project-readers", "work"], ["company-project-readers", "membership-work"],
    ["company-project-readers", "channel-members"], ["company-project-readers", "membership"],
    ...["lease", "session", "custody", "receipt", "file-grant", "brief", "project-snapshot", "source-checkpoint"].map((operation) => ["company-project-readers", UUID, operation]),
    ["company-ai", "executors", UUID, "channel-roster"],
    ["company-ai", "executors", UUID, "channel-roster-v2"],
    ["company-ai", "work"], ["company-ai", "membership-work"], ["company-ai", "membership-plan"],
    ["company-ai", "channel-members"],
    ["company-ai", "membership"], ["company-ai", "intake"], ["company-ai", "publish-check"],
    ["company-ai", "onboarding-welcome"],
    ...["claim", "reconcile", "mark-publishing", "complete", "release"]
      .map((operation) => ["company-ai", "onboarding-owner-dm", operation]),
    ["company-ai", "bot-profile-reconcile"],
    ["company-ai", "bot-profile-reconcile-work"],
    ...["reserve", "check", "settle"].map((operation) => ["company-ai", "funding", operation]),
    ...["lease", "session", "custody", "agent", "invocations", "context", "proactive", "bot-definition"].map((operation) => ["company-ai", "executors", UUID, operation]),
    ["company-private-cos"], ["company-private-cos", "work"],
    ...["identity", "room-plan", "room", "lease", "session", "custody", "ready", "intake", "authority", "dispatched",
      "commit", "outbox", "greeting", "published", "receipt", "stop", "recover", "teardown", "erase", "purge", "bot-definition"]
      .map((operation) => ["company-private-cos", "executors", UUID, operation]),
    ["company-board", "work"], ["company-board", "evidence"], ["company-board", "reminders"],
  ].map((path) => ({ path })),
  "/api/matrix/v1/cloud/host/chat-memory/[...action]": () => [
    ["check"],
    ["list"],
    ["effect", "open"],
    ["effect", "close"],
    ["capability", "observe"],
  ].map((action) => ({ action })),
};
// Native-only cloud task-file paths remain refused inside handleMatrixBrowserDomain
// (matrixBrowserResourceAllowed -> 404 / 503), while /api/matrix/** bypasses GoTrue cookies.
// Routes that refuse a cookie before checking for a bearer. COOKIE_REFUSALS
// also records routes that reject cookies only after checking for a bearer.
const COOKIE_FIRST = ["aliases/check", "aliases/claim", "aliases/current", "aliases/lookup", "aliases/search", "aliases/contacts", "aliases/rename", "aliases/invite", "aliases/accept", "companies",
  "companies/[companyId]", "companies/[companyId]/[action]", "companies/[companyId]/wallet",
  "companies/[companyId]/board", "companies/[companyId]/board/revision",
  "companies/[companyId]/board/execution-capability",
  "companies/[companyId]/board/cards/[cardId]/executions",
  "companies/[companyId]/board/search", "companies/[companyId]/board/commands",
  "companies/[companyId]/board/cards/[cardId]", "companies/[companyId]/board/cards/[cardId]/activity",
  "companies/[companyId]/ai", "companies/[companyId]/ai/profile", "companies/[companyId]/ai/tasks/[taskId]/stop",
  "companies/[companyId]/bot-profile", "companies/[companyId]/bot-profile/handle", "companies/[companyId]/bot-profile/handle/check",
  "companies/[companyId]/theme",
  "companies/[companyId]/private-cos", "companies/[companyId]/private-cos/profile", "companies/[companyId]/private-cos/budget",
  "companies/[companyId]/onboarding",
  "companies/[companyId]/private-cos/spend",
  "companies/[companyId]/private-cos/runs/[runId]/receipt",
  "companies/[companyId]/private-cos/runs/[runId]/stop",
  "companies/[companyId]/agents", "companies/[companyId]/store/catalog",
  "companies/[companyId]/store/receipts", "companies/[companyId]/store/purchases",
  "companies/[companyId]/store/purchases/[purchaseId]", "companies/[companyId]/store/entitlements",
  "companies/[companyId]/store/entitlements/[entitlementId]/cancel",
  "companies/[companyId]/wallet/packs", "companies/[companyId]/wallet/orders",
  "companies/[companyId]/wallet/orders/[orderId]", "companies/[companyId]/wallet/fund",
  "company-capabilities", "company-invitations", "email-invitations/claim", "invite-links/[action]", "companies/[companyId]/administration",
  "companies/[companyId]/ownership/transfer", "companies/[companyId]/invite-links",
  "companies/[companyId]/invite-links/[linkId]/revoke",
  "companies/[companyId]/email-invitations", "companies/[companyId]/email-invitations/[invitationId]",
  "companies/[companyId]/member-add",
  "companies/[companyId]/invitations/[invitationId]/[action]",
  "companies/[companyId]/conversations", "companies/[companyId]/conversations/[conversationId]",
  "companies/[companyId]/conversations/[conversationId]/expand",
  "companies/[companyId]/conversations/[conversationId]/convert",
  "companies/[companyId]/conversations/[conversationId]/hidden",
  "team-space/capabilities", "companies/[companyId]/search", "companies/[companyId]/files/search",
  "companies/[companyId]/channels/[channelId]/moderation", "companies/[companyId]/scheduled-posts",
  "companies/[companyId]/scheduled-posts/[postId]", "companies/[companyId]/scheduled-posts/[postId]/cancel",
  "companies/[companyId]/channels", "companies/[companyId]/channels/[channelId]",
  "companies/[companyId]/channels/browse", "companies/[companyId]/channels/[channelId]/members",
  "companies/[companyId]/channels/[channelId]/[action]", "official-accounts",
  "companies/[companyId]/channels/[channelId]/files",
  "companies/[companyId]/channels/[channelId]/files/by-request/[requestId]",
  "companies/[companyId]/channels/[channelId]/files/[fileId]/publish",
  "companies/[companyId]/channels/[channelId]/files/[fileId]/download",
  "companies/[companyId]/files/reserve",
  "companies/[companyId]/files/[fileId]/publish",
  "companies/[companyId]/files/[fileId]/status",
  "companies/[companyId]/files/[fileId]/download-grant",
  "companies/[companyId]/files/[fileId]/preview",
  "companies/[companyId]/projects/[projectId]/sources",
  "companies/[companyId]/projects/[projectId]/reader",
  "companies/[companyId]/projects/[projectId]/brief",
  "companies/[companyId]/projects/[projectId]/brief/corrections",
  "companies/[companyId]/projects/[projectId]/brain/tasks/[cardId]",
  "local-hermes/group-notice", "chats", "recall", "agents/attribution", "public-agents/start", "agents/model-bootstrap",
  // 0588 identity-forward personal-file shares: a cookie is refused before the bearer check.
  "drive-shares", "drive-shares/prepare", "drive-shares/[grantId]", "drive-shares/[grantId]/confirm",
  "drive-shares/[grantId]/open", "drive-shares/[grantId]/revoke"];
const COOKIE_AFTER_BEARER = ["local-hermes/capabilities", "pets", "pets/personal", "pets/content/[sha256]",
  "agents/[assistantId]/pet", "agents/[assistantId]/pets", "agents/[assistantId]/pets/visit",
  "work/pet", "work/pets", "work/pets/visit", "preferences/pet-roaming"];
const CONTROLLER = "/api/matrix/v1/cloud/controller/[...path]";
// Release B's two namespaces answer their own `{schemaVersion,error:{code}}`
// envelope and refuse a cookie as `denied` (not the personal controller's 401).
const RELEASE_B = (pathname: string) =>
  /^\/api\/matrix\/v1\/cloud\/controller\/company-(?:ai|board|private-cos)\//u.test(pathname);
// Mac scheduled jobs (spec/mac-jobs/v1) answer every refusal in their closed
// `{profile:'atum.mac-job-fire/1',code}` envelope, the protocol 0.7.72 response union.
const MAC_JOBS = (pathname: string) =>
  /^\/api\/matrix\/v1\/agents\/[^/]+\/jobs\/(?:fire|occurrence|grant|snapshot)$/u.test(pathname);
const BOT_HOST = "/api/matrix/v1/app-bots/host/[...path]";
const GROUP_DM_CONVERSION = "/api/matrix/v1/companies/[companyId]/conversations/[conversationId]/convert";
const COOKIE_REFUSALS: Record<string, string> = {
  "/api/matrix/v1/auth/matrix-binding": "matrix_403",
  [BOT_HOST]: "unauthenticated",
  [GROUP_DM_CONVERSION]: "matrix_403",
  ...Object.fromEntries(COOKIE_FIRST.map((path) => [`/api/matrix/v1/${path}`, "matrix_403"])),
  ...Object.fromEntries(COOKIE_AFTER_BEARER.map((path) => [`/api/matrix/v1/${path}`, "matrix_400"])),
  // Part of the controller credential check, so the same answer as a bad credential.
  [CONTROLLER]: "matrix_401",
};
const refusesCookieFirst = (template: string) => template !== GROUP_DM_CONVERSION && COOKIE_REFUSALS[template] === "matrix_403";

function expandTemplateSegments(template: string, values: Params = {}) {
  const params: Params = {};
  const segments = template.split("/").flatMap((segment) => {
    const dynamic = /^\[(?:\.\.\.)?(\w+)\]$/.exec(segment);
    if (!dynamic) return [segment];
    const name = dynamic[1]!;
    const value = values[name] ?? SEGMENT_SAMPLES[name];
    if (value === undefined) throw new Error(`No served value for ${segment} in ${template}; add one above.`);
    params[name] = value;
    return Array.isArray(value) ? value : [value];
  });
  return { segments, params };
}

function servedRoute(file: string, values: Params = {}, methods?: readonly MatrixV1HttpMethod[]) {
  const template = file.slice("./app".length, -"/route.ts".length);
  const { segments, params } = expandTemplateSegments(template, values);
  return { file, template, pathname: segments.join("/"), params, native: template.startsWith("/api/matrix/v1/"), methods };
}

// Every route served here: one per route file, one per member of a vocabulary, plus every
// collapsed route in MATRIX_V1_ROUTES served via the real catch-all route modules.
const served = Object.keys(routeModules).sort().flatMap((file) => {
  const template = file.slice("./app".length, -"/route.ts".length);
  if (template === "/api/matrix/v1/[...path]" || template === "/api/matrix/v1/cloud/host/[...path]") {
    const wantCloudHost = template === "/api/matrix/v1/cloud/host/[...path]";
    return MATRIX_V1_ROUTES
      .filter((spec) => spec.template.startsWith("cloud/host/") === wantCloudHost)
      .flatMap((spec) => {
        const logicalTemplate = `/api/matrix/v1/${spec.template}`;
        const vocab = VOCABULARIES[logicalTemplate];
        const valueList = vocab ? vocab() : [{}];
        return valueList.map((values) => {
          const { segments } = expandTemplateSegments(spec.template, values);
          return {
            file,
            template: logicalTemplate,
            pathname: `/api/matrix/v1/${segments.join("/")}`,
            params: { path: wantCloudHost ? segments.slice(2) : segments } as Params,
            native: true,
            methods: spec.methods,
          };
        });
      });
  }
  const vocabulary = VOCABULARIES[template];
  return vocabulary ? vocabulary().map((values) => servedRoute(file, values)) : [servedRoute(file)];
});
const admitted = served;
// What the app reads and writes after a Store purchase (ST2).
const STORE_PATHS = ["pets", "pets/personal", `pets/content/${"ab".repeat(32)}`, `agents/${UUID}/pets`,
  `agents/${UUID}/pets/visit`, `companies/${UUID}/wallet`, `companies/${UUID}/funding`, "cloud/file-status",
  "cloud/file-grants"].map((path) => `/api/matrix/v1/${path}`);
const AGENT_HOME_25_PATHS = [
  `agents/${UUID}/home/owner`,
  `agents/${UUID}/home/owner/preflight`,
  `agents/${UUID}/home/owner/moves`,
  `agents/${UUID}/home/owner/moves/${UUID}`,
  `agents/${UUID}/home/catalogs`,
  `agents/${UUID}/home/catalogs/${UUID}`,
  `agents/${UUID}/home/owner/model-choice`,
  `agents/${UUID}/home/owner/model-choice/application`,
  `agents/${UUID}/home/model-choice/application`,
].map((path) => `/api/matrix/v1/${path}`);

const FLAGS = ["ATUM_MATRIX_APP_WORKSPACE_ENABLED", "ATUM_MATRIX_APP_LINKS_ENABLED", "ATUM_MATRIX_APP_PROXIES_ENABLED",
  "ATUM_APP_LAUNCH_ENABLED", "ATUM_MATRIX_CLOUD_ENABLED", "ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED",
  "ATUM_MATRIX_COMPANY_FUNDING_ENABLED", "ATUM_MATRIX_COMPANY_ROOMS_ENABLED", "ATUM_MATRIX_COMPANY_SERVICES_ENABLED",
  "ATUM_MATRIX_COMPANY_TEAM_ADMIN_ENABLED",
  "ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED",
  "ATUM_MATRIX_COMPANY_CHANNEL_ADMISSION_ENABLED", "ATUM_MATRIX_COMPANY_PRIVATE_CHANNELS_READY",
  "ATUM_MATRIX_COMPANY_CONVERSATIONS_ENABLED", "ATUM_MATRIX_COMPANY_CONVERSATION_CLASSIFIER_READY",
  "ATUM_TEAM_SPACE_GROUP_DM_CONVERSION",
  "ATUM_MATRIX_COMPANY_DRIVE_FILES_ENABLED",
  "ATUM_MATRIX_COMPANY_PROJECT_SOURCES_ENABLED",
  "ATUM_MATRIX_COMPANY_PROJECT_READER_ENABLED",
  "ATUM_MATRIX_COMPANY_PROJECT_BRIEF_ENABLED",
  "ATUM_MATRIX_COMPANY_AI_ENABLED", "ATUM_MATRIX_COMPANY_PRIVATE_COS_ENABLED", "ATUM_MATRIX_COMPANY_BOARD_ENABLED",
  "ATUM_MATRIX_COMPANY_BOARD_EXECUTION_ENABLED",
  "ATUM_ACCOUNT_MEMBERSHIP_ENABLED", "ATUM_CLOSED_BETA_ENABLED", "ATUM_APP_BOTS_ENABLED",
  "ATUM_MATRIX_OFFICIAL_ACCOUNTS_ENABLED", "ATUM_MATRIX_MODEL_CHOICE_SYNC_ENABLED",
  "ATUM_MATRIX_GOOGLE_ENABLED", "ATUM_COMPANY_STORE_ENABLED", "ATUM_MATRIX_IOS_BINDING_ENABLED", "ATUM_MATRIX_GUEST_INTRO_ENABLED", "ATUM_MATRIX_PEER_BOT_ENABLED", "ATUM_MATRIX_STRANGER_BOT_ENABLED", "ATUM_MATRIX_STRANGER_PROMOTION_ENABLED", "ATUM_MATRIX_CONTACT_REACH_ENABLED", "ATUM_AUDIENCE_SCOPES_ENABLED", "ATUM_MATRIX_CONTACTS_ENABLED", "ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED", "ATUM_WORK_PHONE_ENABLED", "ATUM_COMPANY_WORK_ENABLED", "ATUM_CHAT_MEMORY_ENABLED"];
const stubFlags = (value: "true" | "false") => FLAGS.forEach((name) => vi.stubEnv(name, value));

beforeEach(() => {
  for (const [name, value] of Object.entries({
    // A configured Matrix domain: any refusal must come from the bearer check.
    ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_ISSUER: "https://mas.example/", ATUM_MATRIX_NATIVE_CLIENT_ID: "native",
    ATUM_MATRIX_INTROSPECTION_CLIENT_ID: "reader", ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET: "test-reader",
    ATUM_MATRIX_OPERATOR_CLIENT_ID: "operator", ATUM_MATRIX_OPERATOR_CLIENT_SECRET: "test-operator",
    ATUM_MATRIX_ADMIN_BASE_URL: "https://admin.example/", ATUM_DRIVE_SERVER_URL: "https://drive.example/",
  })) vi.stubEnv(name, value);
  // Everything on, as at launch: no feature flag may stand in for authentication.
  stubFlags("true");
});

afterEach(() => {
  try {
    // No route reads a browser session, whatever it is sent.
    expect(state.browserSession).not.toHaveBeenCalled();
  } finally {
    vi.unstubAllEnvs();
    vi.resetAllMocks();
  }
});

async function refusal(response: Response, botHost = false) {
  expect(response.status).toBeGreaterThanOrEqual(400);
  expect(response.headers.get("location")).toBeNull();
  expect(response.headers.get("set-cookie")).toBeNull();
  expect(response.headers.get("cache-control")).toBe("no-store");
  const { error, details, schemaVersion, ...rest } = await response.json() as Record<string, unknown>;
  // The identity-forward wire (spec/identity-forward/v1) tags its errors with the constant schemaVersion 1.
  if (schemaVersion !== undefined) expect(schemaVersion).toBe(1);
  // An error name, at most with a reason: no account, balance, pet or file data.
  expect(rest).toEqual({});
  if (details !== undefined) expect(Object.keys(details as object)).toEqual(["reason"]);
  expect(error).toBe(botHost ? ({401: "unauthenticated", 503: "unavailable"} as Record<number, string>)[response.status] : `matrix_${response.status}`);
  return error;
}

function request(pathname: string, method: string, headers: Record<string, string> = {}) {
  // `leave` requires a negotiated wire and refuses a v1 caller before authentication. The generic
  // admission checks below exercise its admitted (1.1) form.
  const wire = pathname === "/api/matrix/v1/company-invitations"
    ? { "Atum-Company-Wire": "1.6" }
    : /\/email-invitations\/[0-9a-f-]{36}$/u.test(pathname)
    ? { "Atum-Company-Wire": "1.9", "Atum-Company-Invites": "2" }
    : pathname === "/api/matrix/v1/email-invitations/claim" || pathname.endsWith("/email-invitations")
    ? { "Atum-Company-Wire": "1.9" }
    : /\/companies\/[0-9a-f-]{36}\/board(?:\/|$)/u.test(pathname)
    ? { "X-Atum-Company-Board": "1.1" }
    : pathname.includes("/conversations")
    ? { "Atum-Company-Wire": "1.5" }
    : pathname.startsWith("/api/matrix/v1/invite-links/") || pathname.includes("/invite-links")
    ? { "Atum-Company-Wire": "1.2" }
    : /\/companies\/[0-9a-f-]{36}\/wallet\/(?:packs|fund|orders(?:\/|$))/u.test(pathname)
      ? { "X-Atum-Company-Funding": "2" }
    : /\/companies\/[0-9a-f-]{36}\/set-avatar$/u.test(pathname)
      ? { "Atum-Company-Wire": "1.7" }
    : /\/companies\/[0-9a-f-]{36}\/member-add$/u.test(pathname)
      ? { "Atum-Company-Wire": "1.12" }
    : /\/companies\/[0-9a-f-]{36}\/(?:administration|role-change|policy|invitations)(?:\/|$)|\/ownership\/transfer$|\/invitations\/[0-9a-f-]{36}\//u.test(pathname)
      ? { "Atum-Company-Wire": "1.3" }
      : /\/companies\/[0-9a-f-]{36}\/leave$/u.test(pathname) ? { "Atum-Company-Wire": "1.1" } : {};
  const merged = { ...wire, ...headers };
  const body = ["GET", "HEAD"].includes(method) ? {} : { body: "{}", headers: { "content-type": "application/json", ...merged } };
  return new Request(`https://api.atum.test${pathname}`, { method, headers: merged, ...body });
}

async function handlers(file: string, allowedMethods?: readonly MatrixV1HttpMethod[]) {
  const route = await routeModules[file]!();
  const candidates = allowedMethods ?? METHODS;
  const methods = candidates.filter((method) => typeof route[method] === "function");
  expect(methods.length).toBeGreaterThan(0);
  return methods.map((method) => [method, route[method]!] as const);
}

it("checks every route the app calls after a purchase", () => {
  expect(admitted.map((route) => route.pathname)).toEqual(expect.arrayContaining(STORE_PATHS));
});

it("admits every agent-home 2.5 owner, catalog and application route", () => {
  expect(admitted.map((route) => route.pathname)).toEqual(expect.arrayContaining(AGENT_HOME_25_PATHS));
  expect(AGENT_HOME_25_PATHS.every(pathname => bypassesBrowserSession(pathname))).toBe(true);
});

it("admits every served /api/matrix/** route and vocabulary member without broadening past the prefix", () => {
  expect({
    unresolved: cloudPaths().filter((path) => matrixCloudResource(path) === null),
    unlisted: admitted.filter((route) => !bypassesBrowserSession(route.pathname)).map((route) => route.pathname),
    cookieRefusalsNotServed: Object.keys(COOKIE_REFUSALS).filter((template) => !served.some((route) => route.template === template)),
  }).toEqual({ unresolved: [], unlisted: [], cookieRefusalsNotServed: [] });
  for (const blocked of ["/api/matrix", "/api/matrixfoo", "/api/matrix/../dashboard", "/api/conversations", "/dashboard"]) {
    expect(bypassesBrowserSession(blocked), blocked).toBe(false);
  }
});

it("passes every Bot API host bridge route through middleware with only the host bearer", async () => {
  const headers = { authorization: `Bearer ${"t".repeat(43)}`, "x-atum-bot-host": UUID };
  for (const [resource, operation] of BOT_API_HOST_PATHS) {
    const pathname = `/api/matrix/v1/app-bots/host/bots/moon/bot-api/${resource}/${operation}`;
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`, {
      method: "POST",
      headers,
    }));
    expect(response.headers.get("x-middleware-next"), pathname).toBe("1");
    expect(response.headers.get("location"), pathname).toBeNull();
  }
});

const GOOGLE_CALLBACK = "/api/matrix/v1/google/callback";
const HOST_CHATS = "/api/matrix/v1/cloud/host/chats";
// G14's other host backends (0473) share chats' W3 boundary.
const HOST_BACKENDS = [
  "matrix-token", "google-token", "google-drive-index/token", "google-drive-index/check", "files", "profiles", "contacts",
  "discovery/apps", "discovery/store", "work-enrollments", "work-settlements", "work-subscriptions", "work-selection",
  "t3-mcp-servers", "work-bundle",
  "chat-memory/check", "chat-memory/list", "chat-memory/effect/open",
  "chat-memory/effect/close", "chat-memory/capability/observe",
].map(name => `/api/matrix/v1/cloud/host/${name}`);
const HOST_ENVELOPES = [HOST_CHATS, ...HOST_BACKENDS];
const COMPANY_HOST_ROUTES = new Set([
  "/api/matrix/v1/cloud/host/company",
  "/api/matrix/v1/cloud/host/company/binding",
  "/api/matrix/v1/cloud/host/company/source",
  "/api/matrix/v1/cloud/host/company/turn",
  "/api/matrix/v1/cloud/host/company/relay",
  "/api/matrix/v1/cloud/host/company/health",
  "/api/matrix/v1/cloud/host/company/rooms",
  "/api/matrix/v1/cloud/host/company/board-execution",
  "/api/matrix/v1/cloud/host/company/people",
]);
const PRIVATE_COS_CAPABILITY = "/api/matrix/v1/cloud/controller/company-private-cos";
const PUBLIC_LOOK_ROUTES = new Set([
  `/api/matrix/v1/look-assets/${"ab".repeat(32)}`,
  "/api/matrix/v1/looks/gallery",
]);
const isFleet = (pathname: string) => /\/companies\/[^/]+\/(?:bots(?:\/|$)|channels\/[^/]+\/leads$|board\/wave-a$)/u.test(pathname);
const isContacts = (pathname: string) => /^\/api\/matrix\/v1\/contacts(?:\/|$)/u.test(pathname);
const isCompanyPeopleRoles = (pathname: string) =>
  /^\/api\/matrix\/v1\/companies\/[^/]+\/(?:people-roles$|people\/[^/]+\/description$)/u.test(pathname);
const isWorkPhone = (pathname: string) =>
  /^\/api\/matrix\/v1\/work\/phone(?:\/|$)/u.test(pathname);
const isWorkMobileSync = (pathname: string) =>
  /^\/api\/matrix\/v1\/work\/mobile-sync(?:\/|$)/u.test(pathname);
const isBaseMac = (pathname: string) => /^\/api\/matrix\/v1\/companies\/[^/]+\/base-mac$/u.test(pathname);
const isCompanyWork = (pathname: string) =>
  /^\/api\/matrix\/v1\/companies\/[^/]+\/work(?:\/|$)/u.test(pathname);
const isChatMemory = (pathname: string) =>
  pathname === "/api/matrix/v1/chat-memory";

describe.each(admitted.filter(route => isContacts(route.pathname)))("$pathname contacts admission", ({ file, pathname, params, methods }) => {
  it("bypasses browser sessions for the native path", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("defaults off and checks cookie refusal and native bearer boundary in atum.contacts/1 envelope", async () => {
    for (const [method, handle] of await handlers(file, methods)) {
      for (const [flag, extra, status, error] of [
        ["false", {}, 404, "not_found"],
        ["true", {}, 401, "unauthenticated"],
        ["true", { cookie: "sb-access-token=forged" }, 403, "denied"],
        ["true", { authorization: "Bearer test-only-access-token", cookie: "sb-access-token=forged" }, 403, "denied"],
      ] as const) {
        vi.stubEnv("ATUM_MATRIX_CONTACTS_ENABLED", flag);
        const response = await handle(request(pathname, method, extra), { params: Promise.resolve(params) });
        expect(response.status, `${method} ${pathname} flag=${flag}`).toBe(status);
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(await response.json()).toEqual({ schemaVersion: 1, error });
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter(route => isFleet(route.pathname)))("$pathname fleet admission", ({ file, pathname, params, methods }) => {
  it("bypasses browser sessions for the native path", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("defaults off and checks the native bearer boundary when enabled", async () => {
    vi.stubEnv("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "true");
    vi.stubEnv("ATUM_MATRIX_COMPANY_BOARD_ENABLED", "true");
    for (const [method, handle] of await handlers(file, methods)) {
      for (const [flag, extra, status] of [
        ["false", {}, 404],
        ["true", {}, 401],
        ["true", { cookie: "sb-access-token=forged" }, 403],
      ] as const) {
        vi.stubEnv("ATUM_TEAM_SPACE_BOT_FLEET_ENABLED", flag);
        const response = await handle(request(pathname, method, extra), { params: Promise.resolve(params) });
        expect(response.status).toBe(status);
        expect(response.headers.get("cache-control")).toBe("no-store");
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter(route => isCompanyPeopleRoles(route.pathname)))("$pathname company people-roles admission", ({ file, pathname, params, methods }) => {
  it("bypasses browser sessions for the native path", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("defaults off and checks cookie refusal and native bearer boundary in company-people-roles envelope", async () => {
    for (const [method, handle] of await handlers(file, methods)) {
      for (const [flag, extra, status, error] of [
        ["false", {}, 404, "not_found"],
        ["true", {}, 401, "unauthenticated"],
        ["true", { cookie: "sb-access-token=forged" }, 403, "denied"],
        ["true", { authorization: "Bearer test-only-access-token", cookie: "sb-access-token=forged" }, 403, "denied"],
      ] as const) {
        vi.stubEnv("ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED", flag);
        const response = await handle(request(pathname, method, extra), { params: Promise.resolve(params) });
        expect(response.status, `${method} ${pathname} flag=${flag}`).toBe(status);
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(await response.json()).toEqual({ schemaVersion: 1, error });
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter(route => isWorkPhone(route.pathname)))("$pathname work-phone admission", ({ file, pathname, params, methods }) => {
  it("bypasses browser sessions for the native path", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("enforces cookie, origin, contract header, default-off flag, and native bearer boundaries in atum.work-phone/1 envelope", async () => {
    for (const [method, handle] of await handlers(file, methods)) {
      for (const [flag, extra, status, error] of [
        ["true", { cookie: "sb-access-token=forged" }, 403, "capability_off"],
        ["true", { authorization: "Bearer test-only-access-token", cookie: "sb-access-token=forged" }, 403, "capability_off"],
        ["true", { origin: "https://evil.example" }, 403, "capability_off"],
        ["true", {}, 426, "contract_unsupported"],
        ["false", { "x-atum-work-phone-contract": "1" }, 403, "capability_off"],
        ["true", { "x-atum-work-phone-contract": "1" }, 401, "unauthenticated"],
      ] as const) {
        vi.stubEnv("ATUM_WORK_PHONE_ENABLED", flag);
        const response = await handle(request(pathname, method, extra), { params: Promise.resolve(params) });
        expect(response.status, `${method} ${pathname} flag=${flag}`).toBe(status);
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(await response.json()).toEqual({ error });
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter(route => isWorkMobileSync(route.pathname)))("$pathname work-mobile-sync admission", ({ file, pathname, params, methods }) => {
  it("keeps the disabled response independent of Matrix configuration", async () => {
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "false");
    vi.stubEnv("ATUM_WORK_PHONE_ENABLED", undefined);
    for (const [method, handle] of await handlers(file, methods)) {
      const response = await handle(request(pathname, method, {}), { params: Promise.resolve(params) });
      expect(response.status).toBe(403);
      expect(await response.json()).toEqual({ error: "capability_off" });
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });

  it("bypasses browser sessions for the native path", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("enforces cookie, origin, default-off flag, and native bearer boundaries before MAS or database calls", async () => {
    for (const [method, handle] of await handlers(file, methods)) {
      for (const [flag, extra, status, error] of [
        ["true", { cookie: "sb-access-token=forged" }, 403, "capability_off"],
        ["true", { authorization: "Bearer test-only-access-token", cookie: "sb-access-token=forged" }, 403, "capability_off"],
        ["true", { origin: "https://evil.example" }, 403, "capability_off"],
        ["false", {}, 403, "capability_off"],
        ["true", {}, 401, "unauthenticated"],
      ] as const) {
        vi.stubEnv("ATUM_WORK_PHONE_ENABLED", flag);
        const response = await handle(request(pathname, method, extra), { params: Promise.resolve(params) });
        expect(response.status, `${method} ${pathname} flag=${flag}`).toBe(status);
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(response.headers.get("vary")).toBe("Authorization");
        expect(response.headers.get("x-content-type-options")).toBe("nosniff");
        expect(await response.json()).toEqual({ error });
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter(route => isCompanyWork(route.pathname) || isBaseMac(route.pathname)))("$pathname native admission", ({ file, pathname, params, methods }) => {
  const contract = isBaseMac(pathname) ? "x-atum-company-base-mac-contract" : "x-atum-company-work-contract";
  const feature = isBaseMac(pathname) ? "ATUM_COMPANY_BASE_MAC_ENABLED" : "ATUM_COMPANY_WORK_ENABLED";
  it("bypasses browser sessions for the native path", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("enforces cookie, origin, contract header, default-off flag, and native bearer boundaries", async () => {
    for (const [method, handle] of await handlers(file, methods)) {
      for (const [flag, extra, status, error] of [
        ["true", { cookie: "sb-access-token=forged" }, 403, "capability_off"],
        ["true", { authorization: "Bearer test-only-access-token", cookie: "sb-access-token=forged" }, 403, "capability_off"],
        ["true", { origin: "https://evil.example" }, 403, "capability_off"],
        ["true", {}, 426, "contract_unsupported"],
        ["false", { [contract]: "1" }, 403, "capability_off"],
        ["true", { [contract]: "1" }, 401, "unauthenticated"],
      ] as const) {
        vi.stubEnv(feature, flag);
        const response = await handle(request(pathname, method, extra), { params: Promise.resolve(params) });
        expect(response.status, `${method} ${pathname} flag=${flag}`).toBe(status);
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(await response.json()).toEqual({ error });
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter(route => isChatMemory(route.pathname)))("$pathname chat-memory admission", ({ file, pathname, params, methods }) => {
  it("bypasses browser sessions for the native path", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("defaults off and checks cookie refusal and native bearer boundary in atum.chat-memory/1 envelope", async () => {
    vi.stubEnv("ATUM_MATRIX_HOMESERVER_URL", "https://chat.example");
    for (const [method, handle] of await handlers(file, methods)) {
      for (const [flag, extra, status, error] of [
        ["false", {}, 503, "unavailable"],
        ["true", {}, 401, "unauthorized"],
        ["true", { cookie: "sb-access-token=forged" }, 403, "not_owner_room"],
        ["true", { authorization: "Bearer test-only-access-token", cookie: "sb-access-token=forged" }, 403, "not_owner_room"],
      ] as const) {
        vi.stubEnv("ATUM_CHAT_MEMORY_ENABLED", flag);
        const response = await handle(request(pathname, method, extra), { params: Promise.resolve(params) });
        expect(response.status, `${method} ${pathname} flag=${flag}`).toBe(status);
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(await response.json()).toEqual({ error });
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter(route => !isFleet(route.pathname) && !isContacts(route.pathname) && !isCompanyPeopleRoles(route.pathname) && !isWorkPhone(route.pathname) && !isWorkMobileSync(route.pathname) && !isCompanyWork(route.pathname) && !isBaseMac(route.pathname) && !isChatMemory(route.pathname) && route.pathname !== "/api/matrix/v1/cloud/controller-keys"
   && route.pathname !== GOOGLE_CALLBACK && route.pathname !== PRIVATE_COS_CAPABILITY
   && !HOST_ENVELOPES.includes(route.pathname) && !COMPANY_HOST_ROUTES.has(route.pathname)
  && !PUBLIC_LOOK_ROUTES.has(route.pathname)
  && !RELEASE_B(route.pathname) && !MAC_JOBS(route.pathname)))("$pathname", ({ file, template, pathname, params, native, methods }) => {
  const context = () => ({ params: Promise.resolve(params) });

  it("reaches its own authentication past the browser-session middleware", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("refuses every method without a bearer, before any MAS or database call", async () => {
    for (const [method, handle] of await handlers(file, methods)) {
      // The browser surface is unconfigured here, so it serves nothing at all.
      const expected = template === BOT_HOST ? "unauthenticated" : native ? "matrix_401" : "matrix_503";
      expect(await refusal(await handle(request(pathname, method), context()), template === BOT_HOST)).toBe(expected);
      // A cookie alone grants no access. Cookie-first routes refuse it outright.
      const cookie = await handle(request(pathname, method, { cookie: "sb-access-token=forged" }), context());
      expect(await refusal(cookie, template === BOT_HOST), `${method} ${pathname}`).toBe(native && refusesCookieFirst(template) ? "matrix_403" : expected);
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });

  it("refuses without a bearer while every feature flag is off, too", async () => {
    stubFlags("false");
    for (const [method, handle] of await handlers(file, methods)) {
      // Authentication comes before any flag, so a probe learns nothing about them.
      // The controller namespace answers 503 while cloud is off, before its credential.
      expect(await refusal(await handle(request(pathname, method), context()), template === BOT_HOST))
        .toBe(template === BOT_HOST ? "unavailable" : native && template !== CONTROLLER ? "matrix_401" : "matrix_503");
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter(route => COMPANY_HOST_ROUTES.has(route.pathname)))("$pathname host admission", ({file, pathname, params, methods}) => {
  it("passes the route to host authentication without browser redirects", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it.each(["true", "false"] as const)("refuses unauthenticated host requests with flags %s", async flags => {
    stubFlags(flags);
    const bridge = {"x-atum-host-bridge-contract": "atum.s2.host-bridge/1.0.0", "x-atum-company-host": "1"};
    for (const [method, handle] of await handlers(file, methods)) {
      for (const [headers, status] of [
        [{}, 409],
        [bridge, 401],
        [{...bridge, cookie: "sb-access-token=forged"}, 403],
      ] as const) {
        const response = await handle(request(pathname, method, headers), {params: Promise.resolve(params)});
        expect(response.status).toBe(status);
        expect(response.headers.get("location")).toBeNull();
        expect(response.headers.get("set-cookie")).toBeNull();
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(await response.json()).toEqual({state: "refused"});
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(HOST_ENVELOPES)("host route %s uses the W3 boundary rather than the Matrix client envelope", (HOST_CHATS) => {
  it("reaches host authentication without browser cookies", async () => {
    expect(bypassesBrowserSession(HOST_CHATS)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${HOST_CHATS}`, {
      method: "POST", headers: { authorization: "Bearer synthetic-host" },
    }));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("fails closed in the host envelope when trusted host services are not configured", async () => {
    const route = admitted.find(route => route.pathname === HOST_CHATS)!;
    for (const flags of ["true", "false"] as const) {
      stubFlags(flags);
      for (const [method, handle] of await handlers(route.file, route.methods)) {
        const response = await handle(request(HOST_CHATS, method), { params: Promise.resolve(route.params) });
        expect(response.status).toBe(503);
        expect(response.headers.get("location")).toBeNull();
        expect(response.headers.get("cache-control")).toBe("no-store");
        expect(await response.json()).toEqual({ state: "unavailable" });
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter((route) => MAC_JOBS(route.pathname)))("$pathname", ({ file, pathname, params, methods }) => {
  const context = () => ({ params: Promise.resolve(params) });

  it("reaches its own authentication past the browser-session middleware", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("refuses without a bearer, or with a cookie, in its closed envelope before any MAS or database call", async () => {
    for (const flags of ["true", "false"] as const) {
      stubFlags(flags);
      for (const [method, handle] of await handlers(file, methods)) {
        for (const headers of [{}, { cookie: "sb-access-token=forged" }]) {
          const response = await handle(request(pathname, method, headers), context());
          expect(response.status, `${method} ${pathname}`).toBeGreaterThanOrEqual(400);
          expect(response.headers.get("location")).toBeNull();
          expect(response.headers.get("set-cookie")).toBeNull();
          expect(response.headers.get("cache-control")).toBe("no-store");
          expect(await response.json()).toEqual({ profile: "atum.mac-job-fire/1",
            code: response.status === 503 ? "unavailable" : "denied" });
        }
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

describe.each(admitted.filter((route) => RELEASE_B(route.pathname)))("$pathname", ({ file, pathname, params }) => {
  const context = () => ({ params: Promise.resolve(params) });

  it("reaches its own authentication past the browser-session middleware", async () => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
  });

  it("refuses every method without a bearer in its own closed envelope", async () => {
    for (const [method, handle] of await handlers(file)) {
      const response = await handle(request(pathname, method), context());
      expect(response.status, `${method} ${pathname}`).toBe(403);
      const body = await response.json() as { schemaVersion?: unknown; error?: unknown };
      expect([1, 2]).toContain(body.schemaVersion);
      expect(body.error).toEqual({ code: "denied" });
      const cookie = await handle(request(pathname, method, { cookie: "sb-access-token=forged" }), context());
      expect(cookie.status, `${method} ${pathname} cookie`).toBe(403);
      expect((await cookie.json() as { error?: unknown }).error).toEqual({ code: "denied" });
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });

  it("answers 503 before its credential while every feature flag is off", async () => {
    stubFlags("false");
    for (const [method, handle] of await handlers(file)) {
      expect(await refusal(await handle(request(pathname, method), context())), `${method} ${pathname}`)
        .toBe("matrix_503");
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

it("admits the public immutable Look Pack asset and gallery reads without a browser session", async () => {
  for (const pathname of PUBLIC_LOOK_ROUTES) {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
  }
});

it("admits the public Google callback but gives cookies and incomplete provider configuration no authority", async () => {
  const route = admitted.find(candidate => candidate.pathname === GOOGLE_CALLBACK)!;
  expect(bypassesBrowserSession(route.pathname)).toBe(true);
  const handlersForRoute = await handlers(route.file);
  const [, handle] = handlersForRoute.find(([method]) => method === "GET")!;
  const context = { params: Promise.resolve(route.params) };
  expect((await handle(request(route.pathname, "GET"), context)).status).toBe(400);
  expect((await handle(request(route.pathname, "GET", { cookie: "forged=1" }), context)).status).toBe(400);
  expect(state.mas).not.toHaveBeenCalled();
  expect(state.service).not.toHaveBeenCalled();
});

const companyStoreRoutes = admitted.filter(({ template }) =>
  /^\/api\/matrix\/v1\/companies\/\[companyId\]\/(?:agents$|store\/)/.test(template));

describe("beside a valid credential", () => {
  const OWNER = { issuer: "https://mas.example/", subject: "mas-user", principal: "15100000-0000-4000-8000-000000000001" };
  const BEARER = { authorization: "Bearer test-only-access-token" };
  const CONTROLLER_CREDENTIAL = { authorization: `Bearer ${"t".repeat(43)}`, "x-atum-controller": UUID };
  // MAS accepts the bearer and SQL resolves its principal. Every other RPC fails.
  function signIn(clientId = "native") {
    const now = Math.floor(Date.now() / 1000);
    state.mas.mockImplementation(async (kind: string) => {
      if (kind !== "introspect") throw new Error(`unexpected MAS ${kind}`);
      return { active: true, client_id: clientId, token_type: "access_token", sub: OWNER.subject, scope: "openid",
        exp: now + 600, nbf: now - 1, iss: OWNER.issuer };
    });
    state.service.mockReturnValue({ schema: () => ({ rpc: async (name: string, args: Record<string, unknown>) => {
      state.rpc(name, args);
      if (name === "roster_policy_effective") return { data: { audience: "public", entries: [] }, error: null };
      return name === "matrix_resolve_principal" ? { data: OWNER, error: null } : { data: null, error: { code: "P0001", message: "test-only" } };
    } }) });
  }
  const resourceCalls = () => state.rpc.mock.calls.map(([name]) => name).filter((name) => name !== "matrix_resolve_principal");
  const route = (pathname: string) => admitted.find((candidate) => candidate.pathname === pathname)!;

  it("the stubbed bearer and controller credential authenticate", async () => {
    signIn();
    const me = route("/api/matrix/v1/me");
    const answer = await (await handlers(me.file))[0]![1](request(me.pathname, "GET", BEARER), { params: Promise.resolve({}) });
    expect(answer.status).toBe(200);
    expect(await answer.json()).toEqual({ ...OWNER, betaFeatures: false });
    state.rpc.mockClear();
    const assignments = route("/api/matrix/v1/cloud/controller/assignments");
    const [, controller] = (await handlers(assignments.file)).find(([method]) => method === "GET")!;
    await controller(request(assignments.pathname, "GET", CONTROLLER_CREDENTIAL), { params: Promise.resolve(assignments.params) });
    // Past the credential check: the authority was asked about this controller.
    expect(resourceCalls()).not.toEqual([]);
  });

  it("passes a configured iOS domain bearer to Team Space membership, invitation and channel authority", async () => {
    vi.stubEnv("ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", "ios-domain");
    vi.stubEnv("ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", "ios-matrix");
    vi.stubEnv("ATUM_MATRIX_COMPANY_INVITE_LINK_PEPPER", "test-only-invite-pepper-at-least-32-bytes");
    signIn("ios-domain");
    const companies = "/api/matrix/v1/companies";
    const company = `${companies}/${UUID}`;
    const channels = `${company}/channels`;
    const inviteLinks = "/api/matrix/v1/invite-links";
    const memberRef = "A".repeat(43);
    const expectedChannelGeneration = 1;
    const create = { operation: "create", displayName: "Phone test", visibility: "private" };
    const command = (operation: string, fields: Record<string, unknown> = {}) =>
      ({ operation, expectedChannelGeneration, ...fields });
    const cases: Array<readonly [string, string, string, Record<string, unknown> | null, string?]> = [
      [companies, "GET", "company_workspace_command", null],
      [company, "GET", "company_workspace_command_v11", null, "1.1"],
      [`${company}/remove-member`, "POST", "company_workspace_command_v11", { memberRef }, "1.1"],
      [`${company}/leave`, "POST", "company_workspace_command_v11", {}, "1.11"],
      [`${company}/administration`, "GET", "company_admin_command_wire", null, "1.10"],
      [`${company}/invitations`, "POST", "company_admin_command_wire",
        { memberMatrixUser: "@user-0123456789abcdef0123456789abcdef:atumplatform.com", role: "member" }, "1.10"],
      [`${company}/invitations/${UUID}/accept`, "POST", "company_admin_command_wire", { action: "accept" }, "1.10"],
      [`${company}/invite-links`, "POST", "company_invite_link_command", { role: "member" }, "1.2"],
      [`${company}/invite-links/${UUID}/revoke`, "POST", "company_invite_link_command", {}, "1.2"],
      [`${inviteLinks}/redeem`, "POST", "company_invite_link_command", { token: "A".repeat(43) }, "1.2"],
      [`${channels}/browse`, "GET", "company_channel_read_v14", null],
      [channels, "GET", "company_channel_read_v14", null],
      [channels, "POST", "company_channel_command_v14", create],
      [`${channels}/${UUID}`, "GET", "company_channel_read_v14", null],
      [`${channels}/${UUID}/members`, "GET", "company_channel_read_v14", null],
      [`${channels}/${UUID}/join`, "POST", "company_channel_command_v14", command("join")],
      [`${channels}/${UUID}/leave`, "POST", "company_channel_command_v14", command("leave", { expectedAdmissionGeneration: 1 })],
      [`${channels}/${UUID}/invite`, "POST", "company_channel_command_v14", command("invite", { memberRef })],
      [`${channels}/${UUID}/accept`, "POST", "company_channel_command_v14", command("accept", { expectedAdmissionGeneration: 1 })],
      [`${channels}/${UUID}/remove`, "POST", "company_channel_command_v14", command("remove", { memberRef, expectedAdmissionGeneration: 1 })],
      [`${channels}/${UUID}/update-metadata`, "POST", "company_channel_command_v14", command("update_metadata", { topic: "Phone header" })],
      [`${channels}/${UUID}/archive`, "POST", "company_channel_command_v14", command("archive")],
      [`${channels}/${UUID}/restore`, "POST", "company_channel_command_v14", command("restore")],
      [`${channels}/${UUID}/set-visibility`, "POST", "company_channel_set_visibility", { expectedChannelGeneration, visibility: "private" }],
    ];
    for (const [path, verb, rpc, input, wire] of cases) {
      state.rpc.mockClear();
      const candidate = route(path);
      expect(candidate, path).toBeDefined();
      const [, handle] = (await handlers(candidate.file)).find(([method]) => method === verb)!;
      const headers = { ...BEARER, "content-type": "application/json",
        ...(path === companies ? {} : { "Atum-Company-Wire": wire ?? "1.4" }) };
      await handle(new Request(`https://api.atum.test${path}`, {
        method: verb, headers, ...(input === null ? {} : { body: JSON.stringify({ requestId: UUID, ...input }) }),
      }), { params: Promise.resolve(candidate.params) });
      expect(resourceCalls().at(-1), `${verb} ${path}`).toBe(rpc);
      const args = state.rpc.mock.calls.at(-1)?.[1];
      expect(args?.p_actor, `${verb} ${path}`).toBe(OWNER.principal);
    }
  });

  it.each(admitted.filter((candidate) => candidate.template in COOKIE_REFUSALS
    && candidate.pathname !== PRIVATE_COS_CAPABILITY && !RELEASE_B(candidate.pathname)))
  ("$pathname refuses a cookie",
    async ({ file, template, pathname, params, methods }) => {
      signIn();
      for (const [method, handle] of await handlers(file, methods)) {
        const headers = { ...(template === CONTROLLER ? CONTROLLER_CREDENTIAL : template === BOT_HOST ? {authorization: `Bearer ${"t".repeat(43)}`, "x-atum-bot-host": UUID} : BEARER), cookie: "sb-access-token=forged" };
        expect(await refusal(await handle(request(pathname, method, headers), { params: Promise.resolve(params) }), template === BOT_HOST))
          .toBe(COOKIE_REFUSALS[template]);
      }
      // No resource was read: at most the bearer's own principal lookup.
      expect(resourceCalls()).toEqual([]);
    });

  it.each(companyStoreRoutes)("refuses an authenticated caller without Store negotiation before reading resources", async ({ file, pathname, params, methods }) => {
    signIn();
    for (const [method, handle] of await handlers(file, methods)) {
      expect(await refusal(await handle(request(pathname, method, BEARER), { params: Promise.resolve(params) })))
        .toBe("matrix_404");
    }
    expect(resourceCalls()).toEqual([]);
  });

  // Session log decision 2: a signed-in app sees "unavailable" until these flags are on.
  it.each([[`companies/${UUID}/wallet`, "GET"], [`companies/${UUID}/funding`, "POST"],
    [`companies/${UUID}/channels/${UUID}/files`, "POST"], [`companies/${UUID}/projects/${UUID}/sources`, "GET"],
    [`companies/${UUID}/projects/${UUID}/sources`, "POST"], [`companies/${UUID}/projects/${UUID}/reader`, "GET"],
    [`companies/${UUID}/projects/${UUID}/brief`, "GET"],
    [`companies/${UUID}/projects/${UUID}/brief/corrections`, "POST"],
    [`companies/${UUID}/projects/${UUID}/brain/tasks/${UUID}`, "GET"],
    ["cloud/file-status", "GET"],
    ["cloud/file-grants", "POST"], ["official-accounts", "GET"]] as const)("a signed-in %s %s answers 503 while its flags are off", async (path, method) => {
    signIn();
    stubFlags("false");
    const { file, pathname, params } = route(`/api/matrix/v1/${path}`);
    const [, handle] = (await handlers(file)).find(([candidate]) => candidate === method)!;
    expect(await refusal(await handle(request(pathname, method, BEARER), { params: Promise.resolve(params) }))).toBe("matrix_503");
    expect(resourceCalls()).toEqual([]);
  });
});

// Controller signing keys are intentionally public. Middleware still admits the route and
// unavailable key custody fails closed without asking for a browser or MAS session.
it("admits the public controller key endpoint without browser authentication", async () => {
  const pathname = "/api/matrix/v1/cloud/controller-keys";
  expect(bypassesBrowserSession(pathname)).toBe(true);
  const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`));
  expect(response.headers.get("x-middleware-next")).toBe("1");
  const route = await routeModules["./app/api/matrix/v1/cloud/controller-keys/route.ts"]!();
  expect((await route.GET!(request(pathname, "GET"), { params: Promise.resolve({}) })).status).toBe(503);
  expect(state.mas).not.toHaveBeenCalled();
});

it("admits public GET /api/work/company/jwks through middleware without browser authentication", async () => {
  const pathname = "/api/work/company/jwks";
  const getRes = await middleware(new NextRequest(`https://api.atum.test${pathname}`, { method: "GET" }));
  expect(getRes.headers.get("x-middleware-next")).toBe("1");
  expect(getRes.headers.get("location")).toBeNull();
  const { GET } = await import("./app/api/work/company/jwks/route");
  const jwksRes = await GET();
  expect(jwksRes.status).toBe(503);
  expect(jwksRes.headers.get("cache-control")).toBe("no-store");
  expect(await jwksRes.json()).toEqual({ error: "unavailable" });
  expect(state.mas).not.toHaveBeenCalled();
});

// Probe every request method against the actual Store handler, including methods
// its domain rejects: missing credentials must win over method and wire checks.
describe.each(companyStoreRoutes)("$pathname Store authentication ordering", ({ file, pathname, params, methods }) => {
  it("refuses all method and negotiation probes before MAS or database access", async () => {
    for (const flags of ["true", "false"] as const) {
      stubFlags(flags);
      for (const [, handle] of await handlers(file, methods)) {
        for (const method of METHODS) {
          for (const wire of [undefined, "1", "2"]) {
            const headers = wire === undefined ? {} : { "X-Atum-Company-Store": wire };
            const response = await handle(request(pathname, method, headers), { params: Promise.resolve(params) });
            expect(await refusal(response)).toBe("matrix_401");
          }
        }
      }
    }
    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});

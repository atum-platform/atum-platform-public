// Declarative route table and segment-trie dispatcher for collapsed /api/matrix/v1/* routes (W6).
// Preserved static/fenced/maxDuration routes remain explicit Next.js route files and take precedence.
import {
  handleAccountDeletion,
  handleCompanyBoardWaveA,
  handleCompanyBotFleet,
  handleCompanyPeopleRoles,
  handleDriveShares,
  handleGoogleConnectionCallback,
  handleHostChatMemory,
  handleHostChats,
  handleHostContacts,
  handleHostDiscovery,
  handleHostFiles,
  handleHostGoogle,
  handleHostGoogleDriveIndexCheck,
  handleHostGoogleDriveIndexToken,
  handleHostMatrixToken,
  handleHostProfiles,
  handleHostT3McpServers,
  handleHostWorkBundle,
  handleHostWorkEnrollments,
  handleHostWorkSelection,
  handleHostWorkSettlements,
  handleHostWorkSubscriptions,
  handleMatrixChatMemory,
  handleMatrixCompanyBoardExecutionHost,
  handleMatrixCompanyHost,
  handleMatrixCompanyHostBinding,
  handleMatrixCompanyHostHealth,
  handleMatrixCompanyHostPeople,
  handleMatrixCompanyHostRooms,
  handleMatrixCompanyHostSource,
  handleMatrixCompanyHostTurn,
  handleMatrixCompanyHostRelay,
  handleMatrixCompanyWork,
  handleMatrixContacts,
  handleMatrixDomain,
  handleMatrixWorkMobileSync,
  handleMatrixWorkPhone,
} from "@/lib/matrix-domain-server";
import { macJobFailure } from "@/lib/mac-jobs";
import {
  MATRIX_COMPANY_ROUTE_ACTIONS,
  companyFundingNotFound,
  hasCompanyFundingV2,
} from "@/lib/matrix-company-routes";
import type {
  MatrixCompanyAction,
  MatrixCompanyAdministrationAction,
  MatrixCompanyChannelAction,
  MatrixCompanyFundingAction,
} from "@/lib/matrix-company-workspace";

export type MatrixV1HttpMethod = "GET" | "POST" | "PUT" | "PATCH" | "DELETE" | "HEAD" | "OPTIONS";
export type MatrixV1Params = Record<string, string | string[]>;
export type MatrixV1VerbHandler = (request: Request, params: MatrixV1Params) => Response | Promise<Response>;
export type MatrixV1HandlerMap = Partial<Record<MatrixV1HttpMethod, MatrixV1VerbHandler>>;

export interface MatrixV1RouteSpec {
  readonly template: string;
  readonly methods: readonly MatrixV1HttpMethod[];
  readonly handlers: MatrixV1HandlerMap;
}

const s = (params: MatrixV1Params, key: string): string => String(params[key] ?? "");
const a = (params: MatrixV1Params, key: string): string[] => {
  const value = params[key];
  return Array.isArray(value) ? value : value ? [value] : [];
};

const same = (
  template: string,
  methods: readonly MatrixV1HttpMethod[],
  handler: MatrixV1VerbHandler,
): MatrixV1RouteSpec => {
  const handlers: MatrixV1HandlerMap = {};
  for (const method of methods) handlers[method] = handler;
  return { template, methods, handlers };
};

const spec = (template: string, handlers: MatrixV1HandlerMap): MatrixV1RouteSpec => ({
  template,
  methods: Object.keys(handlers) as MatrixV1HttpMethod[],
  handlers,
});

// Shared helpers for the 23 routes with wire-version or envelope guards
const companyWireNotFound = (vary = "Atum-Company-Wire", hardening = false) =>
  new Response('{"error":"matrix_404"}', {
    status: 404,
    headers: hardening
      ? { "Cache-Control": "no-store", "Content-Type": "application/json", Vary: vary, "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff" }
      : { "Cache-Control": "no-store", "Content-Type": "application/json", Vary: vary },
  });

async function handleMacJob(request: Request, id: string, action: "job-fire" | "job-grant" | "job-occurrence" | "job-snapshot"): Promise<Response> {
  const response = await handleMatrixDomain(request, { kind: "agent", id, action });
  if (response.status >= 400) {
    const body = await response.clone().json().catch(() => null);
    if (body?.profile !== "atum.mac-job-fire/1") return macJobFailure(response.status);
  }
  return response;
}

type CompanyDynamicAction = MatrixCompanyAction | MatrixCompanyFundingAction | MatrixCompanyAdministrationAction;
const COMPANY_ADMIN_ACTIONS = {
  "role-change": "role-change",
  policy: "policy-update",
  invitations: "invitation-create",
  "set-avatar": "set-avatar",
} as const;
const COMPANY_INVITATION_ACTIONS = new Set(["accept", "decline", "cancel", "resend"]);
const COMPANY_CHANNEL_ACTIONS: ReadonlyMap<string, MatrixCompanyChannelAction> = new Map([
  ["join", "join-channel"], ["leave", "leave-channel"], ["invite", "invite-channel"],
  ["accept", "accept-channel"], ["decline", "decline-channel"], ["cancel", "cancel-channel"],
  ["remove", "remove-channel-member"], ["update-metadata", "update-channel-metadata"],
  ["set-visibility", "set-channel-visibility"],
  ["archive", "archive-channel"], ["restore", "restore-channel"],
] as const);

export const MATRIX_V1_ROUTES: readonly MatrixV1RouteSpec[] = [
  same("account/deletion", ["GET","POST"], (req) => handleAccountDeletion(req)),
  same("agent-profiles", ["POST"], (req) => handleMatrixDomain(req, 'agent-profiles')),
  same("agents", ["GET","POST"], (req) => handleMatrixDomain(req,'agents')),
  spec("agents/[assistantId]", { POST: (req, p) => handleMatrixDomain(req,{ kind: 'agent', id: s(p, "assistantId"), action: 'renew' }), DELETE: (req, p) => handleMatrixDomain(req,{ kind: 'agent', id: s(p, "assistantId"), action: 'retire' }) }),
  same("agents/[assistantId]/access-policy", ["GET","PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "access-policy" })),
  same("agents/[assistantId]/answering", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "answering" })),
  same("agents/[assistantId]/audience", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "audience", id: s(p, "assistantId"), action: "settings" })),
  same("agents/[assistantId]/audience/preview", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "audience", id: s(p, "assistantId"), action: "preview" })),
  same("agents/[assistantId]/audience/proposals", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "audience", id: s(p, "assistantId"), action: "proposals" })),
  same("agents/[assistantId]/audience/proposals/[proposalId]/approve", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "audience", id: s(p, "assistantId"), action: "approve", cardId: s(p, "proposalId") })),
  same("agents/[assistantId]/audience/proposals/[proposalId]/decline", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "audience", id: s(p, "assistantId"), action: "decline", cardId: s(p, "proposalId") })),
  same("agents/[assistantId]/audience/requests", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "audience", id: s(p, "assistantId"), action: "requests" })),
  same("agents/[assistantId]/audience/requests/[requestId]/reply", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "audience", id: s(p, "assistantId"), action: "reply", cardId: s(p, "requestId") })),
  same("agents/[assistantId]/avatar", ["PUT"], (req, p) => handleMatrixDomain(req,{ kind: 'agent', id: s(p, "assistantId"), action: 'avatar' })),
  same("agents/[assistantId]/background-sweep", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "background-sweep" })),
  same("agents/[assistantId]/background-sweep/executor", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "background-sweep-executor" })),
  same("agents/[assistantId]/browser-import/erase-acknowledgements", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "browser-import-erase-acknowledgements" })),
  same("agents/[assistantId]/browser-import/erases", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "browser-import-erases" })),
  same("agents/[assistantId]/browser-import/recipient-key", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "browser-import-recipient-key" })),
  same("agents/[assistantId]/browser-import/removal-acknowledgements", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "browser-import-removal-acknowledgements" })),
  same("agents/[assistantId]/browser-import/removals", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "browser-import-removals" })),
  same("agents/[assistantId]/browser-import/transfers", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "browser-import-transfers" })),
  same("agents/[assistantId]/computer", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "computer" })),
  same("agents/[assistantId]/contacts/block", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "contacts-block" })),
  same("agents/[assistantId]/contacts/blocks", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "contacts-blocks" })),
  same("agents/[assistantId]/contacts/unblock", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "contacts-unblock" })),
  same("agents/[assistantId]/daily-cap-notice", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "daily-cap-notice" })),
  same("agents/[assistantId]/definition", ["GET","PUT"], (req, p) => handleMatrixDomain(req,{ kind: 'agent', id: s(p, "assistantId"), action: 'definition' })),
  same("agents/[assistantId]/execution-policy", ["GET","PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "execution-policy", })),
  same("agents/[assistantId]/execution-status", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "execution-status", })),
  same("agents/[assistantId]/google-latch", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "google-latch" })),
  same("agents/[assistantId]/google-token", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "google-token" })),
  same("agents/[assistantId]/guests", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "guests" })),
  same("agents/[assistantId]/guests/intro", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "guests-intro" })),
  same("agents/[assistantId]/home", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home" })),
  same("agents/[assistantId]/home/catalogs", ["PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-catalogs" })),
  same("agents/[assistantId]/home/catalogs/[deviceServiceId]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-catalog", deviceServiceId: s(p, "deviceServiceId") })),
  same("agents/[assistantId]/home/checkpoints", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-checkpoints" })),
  same("agents/[assistantId]/home/drain", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-drain" })),
  same("agents/[assistantId]/home/imports", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-imports" })),
  same("agents/[assistantId]/home/imports/[moveId]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-import", moveId: s(p, "moveId") })),
  same("agents/[assistantId]/home/key", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-key" })),
  same("agents/[assistantId]/home/model-choice/application", ["PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-model-application" })),
  same("agents/[assistantId]/home/moves", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-moves" })),
  same("agents/[assistantId]/home/owner", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-owner" })),
  same("agents/[assistantId]/home/owner/model-choice", ["PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-owner-model-choice" })),
  same("agents/[assistantId]/home/owner/model-choice/application", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-owner-model-application" })),
  same("agents/[assistantId]/home/owner/moves", ["POST","DELETE"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-owner-moves" })),
  same("agents/[assistantId]/home/owner/moves/[moveId]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-owner-progress", moveId: s(p, "moveId") })),
  same("agents/[assistantId]/home/owner/preflight", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-owner-preflight" })),
  same("agents/[assistantId]/home/readiness", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "home-readiness" })),
  same("agents/[assistantId]/memory", ["GET","PUT"], (req, p) => handleMatrixDomain(req,{ kind: 'agent', id: s(p, "assistantId"), action: 'memory' })),
  same("agents/[assistantId]/model-choice", ["PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "model-choice" })),
  same("agents/[assistantId]/model-daily-cap", ["PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "model-daily-cap" })),
  same("agents/[assistantId]/model-destinations", ["GET","PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "model-destinations" })),
  same("agents/[assistantId]/models", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "models" })),
  same("agents/[assistantId]/peer-bots", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "peer-bots" })),
  same("agents/[assistantId]/peer-bots/[roomId]", ["PATCH"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "peer-bots-room", roomId: s(p, "roomId") })),
  same("agents/[assistantId]/peer-bots/[roomId]/accept", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "peer-bots-accept", roomId: s(p, "roomId") })),
  same("agents/[assistantId]/peer-bots/[roomId]/revoke", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "peer-bots-revoke", roomId: s(p, "roomId") })),
  same("agents/[assistantId]/pet", ["GET","PUT"], (req, p) => handleMatrixDomain(req,{ kind: 'agent', id: s(p, "assistantId"), action: 'pet' })),
  same("agents/[assistantId]/pets", ["GET"], (req, p) => handleMatrixDomain(req, { kind: 'pets', action: 'catalog', assistantId: s(p, "assistantId") })),
  same("agents/[assistantId]/pets/visit", ["POST"], (req, p) => handleMatrixDomain(req, { kind: 'pets', action: 'visit', assistantId: s(p, "assistantId") })),
  same("agents/[assistantId]/presentation", ["GET","PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "presentation" })),
  same("agents/[assistantId]/routines", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "routines" })),
  same("agents/[assistantId]/routines/[routineId]/runs", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "routine-runs", routineId: s(p, "routineId") })),
  same("agents/[assistantId]/service-status", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "service-status", })),
  same("agents/[assistantId]/skills/[sha256]", ["GET","PUT"], (req, p) => handleMatrixDomain(req,{ kind: 'agent', id: s(p, "assistantId"), action: 'skill', sha256: s(p, "sha256") })),
  same("agents/[assistantId]/source-authority", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "source-authority" })),
  same("agents/[assistantId]/source-gates", ["GET","PUT"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "source-gates" })),
  same("agents/[assistantId]/strangers", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "strangers" })),
  same("agents/[assistantId]/strangers/[sessionId]/approve", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "strangers-approve", sessionId: s(p, "sessionId") })),
  same("agents/[assistantId]/strangers/[sessionId]/block", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "strangers-block", sessionId: s(p, "sessionId") })),
  same("agents/[assistantId]/strangers/[sessionId]/unblock", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "agent", id: s(p, "assistantId"), action: "strangers-unblock", sessionId: s(p, "sessionId") })),
  same("agents/attribution", ["POST"], (req) => handleMatrixDomain(req, "agent-attribution")),
  same("agents/lifecycle", ["GET","POST"], (req) => handleMatrixDomain(req, "agent-lifecycle")),
  same("agents/model-bootstrap", ["GET"], (req) => handleMatrixDomain(req, "agent-model-bootstrap")),
  same("aliases/accept", ["POST"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'accept' })),
  same("aliases/check", ["GET"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'check' })),
  same("aliases/claim", ["POST"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'claim' })),
  same("aliases/contacts", ["POST"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'contacts' })),
  same("aliases/current", ["GET"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'current' })),
  same("aliases/invite", ["POST"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'invite' })),
  same("aliases/lookup", ["GET"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'lookup' })),
  same("aliases/rename", ["POST"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'rename' })),
  same("aliases/search", ["POST"], (req) => handleMatrixDomain(req, { kind: 'alias', action: 'search' })),
  same("apps", ["GET"], (req) => handleMatrixDomain(req, "apps")),
  same("apps/[slug]/bot", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "status" })),
  same("apps/[slug]/bot/chips", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "chips" })),
  same("apps/[slug]/bot/chips/dismiss", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "chips-dismiss" })),
  same("apps/[slug]/bot/consent", ["POST","DELETE"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "consent" })),
  same("apps/[slug]/bot/intake", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "intake", })),
  same("apps/[slug]/bot/intake/authority", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "intake-authority", })),
  same("apps/[slug]/bot/intake/complete", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "intake-complete", })),
  same("apps/[slug]/bot/intake/setup", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "intake-setup", })),
  same("apps/[slug]/bot/outcome", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "outcome" })),
  same("apps/[slug]/connect", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "app", slug: s(p, "slug"), action: "connect" })),
  same("apps/[slug]/connection", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "app", slug: s(p, "slug"), action: "connection" })),
  same("apps/[slug]/launch", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "app", slug: s(p, "slug"), action: "launch" })),
  same("apps/[slug]/manifest", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "app", slug: s(p, "slug"), action: "manifest" })),
  same("apps/[slug]/panel-link", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "app", slug: s(p, "slug"), action: "panel-link" })),
  same("apps/[slug]/proxy", ["POST","DELETE"], (req, p) => handleMatrixDomain(req, { kind: "app-proxy", slug: s(p, "slug"), action: "executor" })),
  same("apps/[slug]/proxy/invocations", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "app-proxy", slug: s(p, "slug"), action: "invocation" })),
  same("apps/[slug]/proxy/turns", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "app-proxy", slug: s(p, "slug"), action: "turn" })),
  same("assistant", ["POST"], (req) => handleMatrixDomain(req, "assistant")),
  same("auth/matrix-binding", ["POST"], (req) => handleMatrixDomain(req, "matrix-binding")),
  same("chat-memory", ["GET","PUT"], (req) => handleMatrixChatMemory(req)),
  same("chatgpt-relay", ["GET"], (req) => handleMatrixDomain(req, "chatgpt-relay")),
  same("chatgpt-relay/disable", ["POST"], (req) => handleMatrixDomain(req, { kind: "chatgpt-relay", action: "disable" })),
  same("chatgpt-relay/enable", ["POST"], (req) => handleMatrixDomain(req, { kind: "chatgpt-relay", action: "enable" })),
  same("chats", ["POST"], (req) => handleMatrixDomain(req, "chats")),
  same("cloud/host/chat-memory/[...action]", ["POST"], (req, p) => handleHostChatMemory(req, a(p, "action"))),
  same("cloud/host/chats", ["POST"], (req) => handleHostChats(req)),
  same("cloud/host/company", ["POST"], (req) => handleMatrixCompanyHost(req)),
  same("cloud/host/company/binding", ["POST"], (req) => handleMatrixCompanyHostBinding(req)),
  same("cloud/host/company/board-execution", ["POST"], (req) => handleMatrixCompanyBoardExecutionHost(req)),
  same("cloud/host/company/health", ["POST"], (req) => handleMatrixCompanyHostHealth(req)),
  same("cloud/host/company/people", ["POST"], (req) => handleMatrixCompanyHostPeople(req)),
  same("cloud/host/company/rooms", ["POST"], (req) => handleMatrixCompanyHostRooms(req)),
  same("cloud/host/company/source", ["POST"], (req) => handleMatrixCompanyHostSource(req)),
  same("cloud/host/company/turn", ["POST"], (req) => handleMatrixCompanyHostTurn(req)),
  same("cloud/host/company/relay", ["POST"], (req) => handleMatrixCompanyHostRelay(req)),
  same("cloud/host/contacts", ["POST"], (req) => handleHostContacts(req)),
  same("cloud/host/discovery/apps", ["POST"], (req) => handleHostDiscovery(req, "apps")),
  same("cloud/host/discovery/store", ["POST"], (req) => handleHostDiscovery(req, "store")),
  same("cloud/host/files", ["POST"], (req) => handleHostFiles(req)),
  same("cloud/host/google-drive-index/check", ["POST"], (req) => handleHostGoogleDriveIndexCheck(req)),
  same("cloud/host/google-drive-index/token", ["POST"], (req) => handleHostGoogleDriveIndexToken(req)),
  same("cloud/host/google-token", ["POST"], (req) => handleHostGoogle(req)),
  same("cloud/host/matrix-token", ["POST"], (req) => handleHostMatrixToken(req)),
  same("cloud/host/profiles", ["POST"], (req) => handleHostProfiles(req)),
  same("cloud/host/t3-mcp-servers", ["POST"], (req) => handleHostT3McpServers(req)),
  same("cloud/host/work-bundle", ["POST"], (req) => handleHostWorkBundle(req)),
  same("cloud/host/work-enrollments", ["POST"], (req) => handleHostWorkEnrollments(req)),
  same("cloud/host/work-selection", ["POST"], (req) => handleHostWorkSelection(req)),
  same("cloud/host/work-settlements", ["POST"], (req) => handleHostWorkSettlements(req)),
  same("cloud/host/work-subscriptions", ["POST"], (req) => handleHostWorkSubscriptions(req)),
  spec("companies", { GET: (req) => handleMatrixDomain(req, { kind: "company", action: "list" }), POST: (req) => handleMatrixDomain(req, { kind: "company", action: "create" }) }),
  same("companies/[companyId]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "read", id: s(p, "companyId") })),
  same("companies/[companyId]/agents", ["GET"], (req, p) => handleMatrixDomain(req, {kind:'company',action:'store-agents',id:s(p, "companyId")})),
  spec("companies/[companyId]/ai", { GET: (req, p) => handleMatrixDomain(req, { kind: "company", action: "company-ai-view", id: s(p, "companyId"), }), POST: (req, p) => handleMatrixDomain(req, { kind: "company", action: "company-ai-configure", id: s(p, "companyId"), }) }),
  same("companies/[companyId]/ai/profile", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "company-ai-profile", id: s(p, "companyId") })),
  same("companies/[companyId]/ai/tasks/[taskId]/stop", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "company-ai-stop", id: s(p, "companyId"), taskId: s(p, "taskId"), })),
  same("companies/[companyId]/board", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "board-list", id: s(p, "companyId"), })),
  same("companies/[companyId]/board/cards/[cardId]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "board-card", id: s(p, "companyId"), cardId: s(p, "cardId") })),
  same("companies/[companyId]/board/cards/[cardId]/activity", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "board-activity", id: s(p, "companyId"), cardId: s(p, "cardId") })),
  same("companies/[companyId]/board/cards/[cardId]/executions", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "board-executions", id: s(p, "companyId"), cardId: s(p, "cardId") })),
  same("companies/[companyId]/board/commands", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "board-command", id: s(p, "companyId"), })),
  same("companies/[companyId]/board/execution-capability", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "board-execution-capability", id: s(p, "companyId") })),
  same("companies/[companyId]/board/revision", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "board-revision", id: s(p, "companyId"), })),
  same("companies/[companyId]/board/search", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "board-search", id: s(p, "companyId"), })),
  same("companies/[companyId]/board/wave-a", ["POST"], (req, p) => handleCompanyBoardWaveA(req, s(p, "companyId"))),
  same("companies/[companyId]/bot-profile", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "company-bot-profile", id: s(p, "companyId"), })),
  same("companies/[companyId]/bot-profile/handle", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "company-bot-handle", id: s(p, "companyId"), })),
  same("companies/[companyId]/bot-profile/handle/check", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "company-bot-handle-check", id: s(p, "companyId"), })),
  same("companies/[companyId]/bots", ["GET","POST"], (req, p) => handleCompanyBotFleet(req, "fleet", { companyId: s(p, "companyId") })),
  same("companies/[companyId]/bots/[botId]", ["PATCH","DELETE"], (req, p) => handleCompanyBotFleet(req, "bot", { companyId: s(p, "companyId"), botId: s(p, "botId") })),
  same("companies/[companyId]/bots/[botId]/channels", ["POST","DELETE"], (req, p) => handleCompanyBotFleet(req, "channels", { companyId: s(p, "companyId"), botId: s(p, "botId") })),
  same("companies/[companyId]/bots/default-cos", ["POST"], (req, p) => handleCompanyBotFleet(req, "default", { companyId: s(p, "companyId") })),
  spec("companies/[companyId]/channels", { GET: (req, p) => handleMatrixDomain(req, { kind: "company", action: "list-channels", id: s(p, "companyId") }), POST: (req, p) => handleMatrixDomain(req, { kind: "company", action: "create-channel", id: s(p, "companyId") }) }),
  same("companies/[companyId]/channels/[channelId]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "read-channel", id: s(p, "companyId"), channelId: s(p, "channelId") })),
  same("companies/[companyId]/channels/[channelId]/files", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "reserve-file", id: s(p, "companyId"), channelId: s(p, "channelId") })),
  same("companies/[companyId]/channels/[channelId]/files/[fileId]/download", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "download-file", id: s(p, "companyId"), channelId: s(p, "channelId"), fileId: s(p, "fileId"), })),
  same("companies/[companyId]/channels/[channelId]/files/[fileId]/publish", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "publish-file", id: s(p, "companyId"), channelId: s(p, "channelId"), fileId: s(p, "fileId"), })),
  same("companies/[companyId]/channels/[channelId]/files/by-request/[requestId]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "status-file", id: s(p, "companyId"), channelId: s(p, "channelId"), requestId: s(p, "requestId"), })),
  same("companies/[companyId]/channels/[channelId]/leads", ["POST","DELETE"], (req, p) => handleCompanyBotFleet(req, "leads", { companyId: s(p, "companyId"), channelId: s(p, "channelId") })),
  same("companies/[companyId]/channels/[channelId]/members", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "channel-members", id: s(p, "companyId"), channelId: s(p, "channelId") })),
  same("companies/[companyId]/channels/[channelId]/moderation", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "team-space-moderation", id: s(p, "companyId"), channelId: s(p, "channelId") })),
  same("companies/[companyId]/channels/browse", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "browse-channels", id: s(p, "companyId") })),
  spec("companies/[companyId]/conversations", { GET: (req, p) => handleMatrixDomain(req,{kind:"company",action:"conversation-directory",id:s(p, "companyId")}), POST: (req, p) => handleMatrixDomain(req,{kind:"company",action:"conversation-open",id:s(p, "companyId")}) }),
  same("companies/[companyId]/conversations/[conversationId]", ["GET"], (req, p) => handleMatrixDomain(req,{kind:"company",action:"conversation-read",id:s(p, "companyId"),conversationId: s(p, "conversationId")})),
  same("companies/[companyId]/conversations/[conversationId]/convert", ["POST"], (req, p) => handleMatrixDomain(req,{kind:"company",action:"conversation-convert",id:s(p, "companyId"),conversationId: s(p, "conversationId")})),
  same("companies/[companyId]/conversations/[conversationId]/expand", ["POST"], (req, p) => handleMatrixDomain(req,{kind:"company",action:"conversation-expand",id:s(p, "companyId"),conversationId: s(p, "conversationId")})),
  same("companies/[companyId]/conversations/[conversationId]/hidden", ["POST"], (req, p) => handleMatrixDomain(req,{kind:"company",action:"conversation-hidden",id:s(p, "companyId"),conversationId: s(p, "conversationId")})),
  same("companies/[companyId]/files/[fileId]/download-grant", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "download-grant-file-v12", id: s(p, "companyId"), fileId: s(p, "fileId") })),
  same("companies/[companyId]/files/[fileId]/preview", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "preview-file-v12", id: s(p, "companyId"), fileId: s(p, "fileId") })),
  same("companies/[companyId]/files/[fileId]/publish", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "publish-file-v12", id: s(p, "companyId"), fileId: s(p, "fileId") })),
  same("companies/[companyId]/files/[fileId]/status", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "status-file-v12", id: s(p, "companyId"), fileId: s(p, "fileId") })),
  same("companies/[companyId]/files/reserve", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "reserve-file-v12", id: s(p, "companyId") })),
  spec("companies/[companyId]/onboarding", { GET: (req, p) => handleMatrixDomain(req, { kind: "company", action: "onboarding-status", id: s(p, "companyId"), }), POST: (req, p) => handleMatrixDomain(req, { kind: "company", action: "onboarding-retry", id: s(p, "companyId"), }) }),
  same("companies/[companyId]/people-roles", ["GET"], (req, p) => handleCompanyPeopleRoles(req, "people-roles", { companyId: s(p, "companyId") })),
  same("companies/[companyId]/people/[memberRef]/description", ["PATCH"], (req, p) => handleCompanyPeopleRoles(req, "description", { companyId: s(p, "companyId"), memberRef: s(p, "memberRef") })),
  spec("companies/[companyId]/private-cos", { GET: (req, p) => handleMatrixDomain(req, { kind: "company", action: "private-cos-view", id: s(p, "companyId"), }), POST: (req, p) => handleMatrixDomain(req, { kind: "company", action: "private-cos-ensure", id: s(p, "companyId"), }) }),
  same("companies/[companyId]/private-cos/budget", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "private-cos-budget", id: s(p, "companyId"), })),
  same("companies/[companyId]/private-cos/profile", ["GET","POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "private-cos-profile", id: s(p, "companyId") })),
  same("companies/[companyId]/private-cos/runs/[runId]/receipt", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "private-cos-receipt", id: s(p, "companyId"), taskId: s(p, "runId") })),
  same("companies/[companyId]/private-cos/runs/[runId]/stop", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "private-cos-stop", id: s(p, "companyId"), taskId: s(p, "runId") })),
  same("companies/[companyId]/private-cos/spend", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "private-cos-spend", id: s(p, "companyId"), })),
  same("companies/[companyId]/projects/[projectId]/brain/tasks/[cardId]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "project-brain-task", id: s(p, "companyId"), projectId: s(p, "projectId"), cardId: s(p, "cardId"), })),
  same("companies/[companyId]/projects/[projectId]/brief", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "project-brief", id: s(p, "companyId"), projectId: s(p, "projectId"), })),
  same("companies/[companyId]/projects/[projectId]/brief/corrections", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "project-brief-correction", id: s(p, "companyId"), projectId: s(p, "projectId"), })),
  same("companies/[companyId]/projects/[projectId]/reader", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "project-reader", id: s(p, "companyId"), projectId: s(p, "projectId"), })),
  same("companies/[companyId]/search", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "team-space-search", id: s(p, "companyId") })),
  same("companies/[companyId]/store/catalog", ["GET"], (req, p) => handleMatrixDomain(req, {kind:'company',action:'store-catalog',id:s(p, "companyId")})),
  same("companies/[companyId]/store/entitlements", ["GET"], (req, p) => handleMatrixDomain(req, {kind:'company',action:'store-entitlements',id:s(p, "companyId")})),
  same("companies/[companyId]/store/entitlements/[entitlementId]/cancel", ["POST"], (req, p) => handleMatrixDomain(req, {kind:'company',action:'store-cancel',id:s(p, "companyId"),storeId:s(p, "entitlementId")})),
  same("companies/[companyId]/store/purchases", ["POST"], (req, p) => handleMatrixDomain(req, {kind:'company',action:'store-purchases',id:s(p, "companyId")})),
  same("companies/[companyId]/store/purchases/[purchaseId]", ["GET"], (req, p) => handleMatrixDomain(req, {kind:'company',action:'store-purchase',id:s(p, "companyId"),storeId:s(p, "purchaseId")})),
  same("companies/[companyId]/store/receipts", ["GET"], (req, p) => handleMatrixDomain(req, {kind:'company',action:'store-receipts',id:s(p, "companyId")})),
  same("companies/[companyId]/theme", ["GET","PUT"], (req, p) => handleMatrixDomain(req, { kind: "company", action: "workspace-theme", id: s(p, "companyId") })),
  same("companies/[companyId]/work", ["GET"], (req, p) => handleMatrixCompanyWork(req, { kind: "summary", companyId: s(p, "companyId") })),
  same("companies/[companyId]/work/actions", ["GET"], (req, p) => handleMatrixCompanyWork(req, { kind: "actions", companyId: s(p, "companyId") })),
  same("companies/[companyId]/work/assertion", ["POST"], (req, p) => handleMatrixCompanyWork(req, { kind: "assertion", companyId: s(p, "companyId") })),
  spec("companies/[companyId]/work/host", { PATCH: (req, p) => handleMatrixCompanyWork(req, { kind: "host-authority", companyId: s(p, "companyId") }), DELETE: (req, p) => handleMatrixCompanyWork(req, { kind: "host-release", companyId: s(p, "companyId") }) }),
  same("companies/[companyId]/work/host/abandon", ["POST"], (req, p) => handleMatrixCompanyWork(req, { kind: "host-abandon", companyId: s(p, "companyId") })),
  same("companies/[companyId]/work/host/erase", ["POST"], (req, p) => handleMatrixCompanyWork(req, { kind: "host-erase", companyId: s(p, "companyId") })),
  same("companies/[companyId]/work/settings", ["PUT"], (req, p) => handleMatrixCompanyWork(req, { kind: "settings", companyId: s(p, "companyId") })),
  same("companies/[companyId]/work/tickets", ["POST"], (req, p) => handleMatrixCompanyWork(req, { kind: "tickets", companyId: s(p, "companyId") })),
  same("company-capabilities", ["GET"], (req) => handleMatrixDomain(req, { kind: "company", action: "company-capabilities" })),
  same("contacts", ["GET","POST"], (req) => handleMatrixContacts(req, "collection")),
  same("contacts/[contactId]", ["GET","PATCH","DELETE"], (req, p) => handleMatrixContacts(req, "item", { contactId: s(p, "contactId") })),
  same("device-services", ["GET","POST"], (req) => handleMatrixDomain(req, "device-services")),
  same("device-services/[deviceServiceId]", ["DELETE"], (req, p) => handleMatrixDomain(req, { kind: "device-service", id: s(p, "deviceServiceId") })),
  same("device-sessions/end", ["POST"], (req) => handleMatrixDomain(req, "end-device-session")),
  same("drive-shares", ["GET"], (req) => handleDriveShares(req, "list")),
  same("drive-shares/[grantId]", ["GET"], (req, p) => handleDriveShares(req, "read", s(p, "grantId"))),
  same("drive-shares/[grantId]/confirm", ["POST"], (req, p) => handleDriveShares(req, "confirm", s(p, "grantId"))),
  same("drive-shares/[grantId]/open", ["POST"], (req, p) => handleDriveShares(req, "open", s(p, "grantId"))),
  same("drive-shares/[grantId]/revoke", ["POST"], (req, p) => handleDriveShares(req, "revoke", s(p, "grantId"))),
  same("drive-shares/prepare", ["POST"], (req) => handleDriveShares(req, "prepare")),
  same("drive/account", ["GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS"], (req) => handleMatrixDomain(req,"drive-account")),
  same("google/callback", ["GET"], (req) => handleGoogleConnectionCallback(req)),
  same("google/connect", ["POST"], (req) => handleMatrixDomain(req, "google-connect")),
  same("google/disconnect", ["POST"], (req) => handleMatrixDomain(req, "google-disconnect")),
  same("google/status", ["GET"], (req) => handleMatrixDomain(req, "google-status")),
  same("local-hermes", ["POST","DELETE"], (req) => handleMatrixDomain(req, "executor")),
  same("local-hermes/capabilities", ["GET"], (req) => handleMatrixDomain(req, "local-executor-capabilities")),
  same("local-hermes/group-notice", ["POST"], (req) => handleMatrixDomain(req, "group-notice")),
  same("local-hermes/identity", ["POST"], (req) => handleMatrixDomain(req, "agent-identity")),
  same("local-hermes/invocations", ["POST"], (req) => handleMatrixDomain(req, "invocation")),
  same("local-hermes/lease", ["POST"], (req) => handleMatrixDomain(req, "lease")),
  same("official-accounts", ["GET"], (req) => handleMatrixDomain(req, "official-accounts")),
  same("owner-location", ["GET","PUT"], (req) => handleMatrixDomain(req, "owner-location")),
  same("pets", ["GET"], (req) => handleMatrixDomain(req, { kind: 'pets', action: 'library' })),
  same("pets/chat", ["POST"], (req) => handleMatrixDomain(req, { kind: 'pets', action: 'chat' })),
  same("pets/chat/history", ["POST"], (req) => handleMatrixDomain(req, { kind: 'pets', action: 'chat_history' })),
  same("pets/content/[sha256]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: 'pets', action: 'content', sha256: s(p, "sha256") })),
  same("pets/personal", ["POST"], (req) => handleMatrixDomain(req, { kind: 'pets', action: 'personal' })),
  same("preferences/pet-roaming", ["GET"], (req) => handleMatrixDomain(req, "pet-roaming")),
  same("provider-connections", ["GET"], (req) => handleMatrixDomain(req, "provider-connections")),
  same("provider-connections/connect", ["POST"], (req) => handleMatrixDomain(req, { kind: "provider-connections", action: "connect" })),
  same("provider-connections/disconnect", ["POST"], (req) => handleMatrixDomain(req, { kind: "provider-connections", action: "disconnect" })),
  same("public-agents/start", ["POST"], (req) => handleMatrixDomain(req, "public-agent-start")),
  same("recall", ["POST"], (req) => handleMatrixDomain(req, "recall")),
  same("store/catalog", ["GET"], (req) => handleMatrixDomain(req, { kind: "store", action: "catalog" })),
  same("store/entitlements", ["GET"], (req) => handleMatrixDomain(req, { kind: "store", action: "entitlements" })),
  same("store/entitlements/[id]/cancel", ["POST"], (req, p) => handleMatrixDomain(req, { kind: "store", action: "cancel", id: s(p, "id") })),
  same("store/purchases", ["GET","POST"], (req) => handleMatrixDomain(req, { kind: "store", action: "purchases" })),
  same("store/purchases/[id]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "store", action: "purchase", id: s(p, "id") })),
  same("store/tasks", ["POST"], (req) => handleMatrixDomain(req, { kind: "store", action: "tasks" })),
  spec("store/topups", { GET: (req) => handleMatrixDomain(req, { kind: "proton-checkout", action: "catalog", }), POST: (req) => handleMatrixDomain(req, { kind: "proton-checkout", action: "create", }) }),
  same("store/topups/[id]", ["GET"], (req, p) => handleMatrixDomain(req, { kind: "proton-checkout", action: "order", id: s(p, "id"), })),
  same("wallet", ["GET"], (req) => handleMatrixDomain(req, "wallet")),
  same("wallet/history", ["GET"], (req) => handleMatrixDomain(req, "wallet-history")),
  same("work/mobile-sync/assertion", ["POST"], (req) => handleMatrixWorkMobileSync(req, "assertion")),
  same("work/mobile-sync/hosts", ["GET"], (req) => handleMatrixWorkMobileSync(req, "hosts")),
  same("work/pet", ["GET","PUT"], (req) => handleMatrixDomain(req, { kind: "work", action: "pet" })),
  same("work/pets", ["GET"], (req) => handleMatrixDomain(req, { kind: "work", action: "pets" })),
  same("work/pets/visit", ["POST"], (req) => handleMatrixDomain(req, { kind: "work", action: "pets-visit" })),
  same("work/phone/[phoneId]/assertion", ["POST"], (req, p) => handleMatrixWorkPhone(req, { kind: "assertion", phoneId: s(p, "phoneId") })),
  same("work/phone/[phoneId]/hosts", ["GET"], (req, p) => handleMatrixWorkPhone(req, { kind: "hosts", phoneId: s(p, "phoneId") })),
  same("work/phone/registration", ["POST"], (req) => handleMatrixWorkPhone(req, { kind: "registration" })),
  same("work/phone/registration/[phoneId]", ["DELETE"], (req, p) => handleMatrixWorkPhone(req, { kind: "registration-item", phoneId: s(p, "phoneId") })),
  // 4 Mac scheduled job routes (macJobFailure envelope guard)
  spec("agents/[assistantId]/jobs/fire", { POST: (req, p) => handleMacJob(req, s(p, "assistantId"), "job-fire") }),
  spec("agents/[assistantId]/jobs/grant", { POST: (req, p) => handleMacJob(req, s(p, "assistantId"), "job-grant") }),
  spec("agents/[assistantId]/jobs/occurrence", { POST: (req, p) => handleMacJob(req, s(p, "assistantId"), "job-occurrence") }),
  spec("agents/[assistantId]/jobs/snapshot", { POST: (req, p) => handleMacJob(req, s(p, "assistantId"), "job-snapshot") }),
  // App bot start (room verifier gate before domain dispatch)
  spec("apps/[slug]/bot/start", { POST: (req, p) => {
    if (!process.env.ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN && req.headers.has("authorization")) {
      return new Response(JSON.stringify({ error: "matrix_404", details: { reason: "not_found" } }), {
        status: 404, headers: { "Cache-Control": "no-store", "Content-Type": "application/json" } });
    }
    return handleMatrixDomain(req, { kind: "app-bot", slug: s(p, "slug"), action: "start" });
  } }),
  // Company dynamic action + wire-gated routes
  spec("companies/[companyId]/[action]", { POST: (req, p) => {
    const companyId = s(p, "companyId"), action = s(p, "action");
    const wire = req.headers.get("Atum-Company-Wire") ?? "";
    if (action === "leave" && !["1.1", "1.11"].includes(wire)) return companyWireNotFound("Atum-Company-Wire", true);
    if (!MATRIX_COMPANY_ROUTE_ACTIONS.has(action)) return companyWireNotFound("Atum-Company-Wire", true);
    const adminAction = COMPANY_ADMIN_ACTIONS[action as keyof typeof COMPANY_ADMIN_ACTIONS];
    if (adminAction === "set-avatar" && !["1.7", "1.8"].includes(wire)) return companyWireNotFound("Atum-Company-Wire", true);
    if (adminAction !== undefined && adminAction !== "set-avatar" && !["1.3", "1.4", "1.5", "1.6", "1.7", "1.8"].includes(wire) && !(action === "invitations" && wire === "1.10")) return companyWireNotFound("Atum-Company-Wire", true);
    return handleMatrixDomain(req, { kind: "company", action: adminAction ?? action as CompanyDynamicAction, id: companyId });
  } }),
  spec("companies/[companyId]/administration", { GET: (req, p) => {
    if (!["1.3", "1.4", "1.5", "1.6", "1.8", "1.10"].includes(String(req.headers.get("Atum-Company-Wire")))) return companyWireNotFound();
    return handleMatrixDomain(req, { kind: "company", action: "admin-read", id: s(p, "companyId") });
  } }),
  spec("companies/[companyId]/channels/[channelId]/[action]", { POST: (req, p) => {
    const resourceAction = COMPANY_CHANNEL_ACTIONS.get(s(p, "action"));
    if (resourceAction === undefined) return new Response('{"error":"matrix_404"}', { status: 404, headers: { "Cache-Control": "no-store", "Content-Type": "application/json", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer" } });
    return handleMatrixDomain(req, { kind: "company", action: resourceAction, id: s(p, "companyId"), channelId: s(p, "channelId") });
  } }),
  spec("companies/[companyId]/email-invitations", { POST: (req, p) => {
    if (req.headers.get("Atum-Company-Wire") !== "1.9") return companyWireNotFound("Atum-Company-Wire", true);
    return handleMatrixDomain(req, { kind: "company", action: "email-invitation-create", id: s(p, "companyId") });
  } }),
  spec("companies/[companyId]/email-invitations/[invitationId]", { GET: (req, p) => {
    if (req.headers.get("Atum-Company-Wire") !== "1.9" || req.headers.get("Atum-Company-Invites") !== "2") return companyWireNotFound("Atum-Company-Wire, Atum-Company-Invites", true);
    return handleMatrixDomain(req, { kind: "company", action: "email-invitation-status", id: s(p, "companyId"), invitationId: s(p, "invitationId") });
  } }),
  spec("companies/[companyId]/invitations/[invitationId]/[action]", { POST: (req, p) => {
    const action = s(p, "action");
    if (!["1.3", "1.4", "1.5", "1.6", "1.8", "1.10"].includes(String(req.headers.get("Atum-Company-Wire"))) || !COMPANY_INVITATION_ACTIONS.has(action)) return companyWireNotFound();
    return handleMatrixDomain(req, { kind: "company", action: `invitation-${action}` as "invitation-accept" | "invitation-decline" | "invitation-cancel" | "invitation-resend", id: s(p, "companyId"), invitationId: s(p, "invitationId") });
  } }),
  spec("companies/[companyId]/invite-links", {
    GET: (req, p) => { if (!["1.2", "1.3", "1.4", "1.5", "1.6", "1.8"].includes(String(req.headers.get("Atum-Company-Wire")))) return companyWireNotFound(); return handleMatrixDomain(req, { kind: "company", action: "invite-link-list", id: s(p, "companyId") }); },
    POST: (req, p) => { if (!["1.2", "1.3", "1.4", "1.5", "1.6", "1.8"].includes(String(req.headers.get("Atum-Company-Wire")))) return companyWireNotFound(); return handleMatrixDomain(req, { kind: "company", action: "invite-link-create", id: s(p, "companyId") }); },
  }),
  spec("companies/[companyId]/invite-links/[linkId]/revoke", { POST: (req, p) => {
    if (!["1.2", "1.3", "1.4", "1.5", "1.6", "1.8"].includes(String(req.headers.get("Atum-Company-Wire")))) return companyWireNotFound();
    return handleMatrixDomain(req, { kind: "company", action: "invite-link-revoke", id: s(p, "companyId"), linkId: s(p, "linkId") });
  } }),
  spec("companies/[companyId]/member-add", {
    GET: (req, p) => { if (req.headers.get("Atum-Company-Wire") !== "1.12") return companyWireNotFound("Atum-Company-Wire", true); return handleMatrixDomain(req, { kind: "company", action: "member-add-readiness", id: s(p, "companyId") }); },
    POST: (req, p) => { if (req.headers.get("Atum-Company-Wire") !== "1.12") return companyWireNotFound("Atum-Company-Wire", true); return handleMatrixDomain(req, { kind: "company", action: "member-add", id: s(p, "companyId") }); },
  }),
  spec("companies/[companyId]/ownership/transfer", { POST: (req, p) => {
    if (!["1.3", "1.4", "1.5", "1.6", "1.8"].includes(String(req.headers.get("Atum-Company-Wire")))) return companyWireNotFound();
    return handleMatrixDomain(req, { kind: "company", action: "ownership-transfer", id: s(p, "companyId") });
  } }),
  // Company wallet routes (X-Atum-Company-Funding v2 gate)
  spec("companies/[companyId]/wallet", { GET: (req, p) => {
    const wire = req.headers.get("X-Atum-Company-Funding");
    if (wire !== null && !hasCompanyFundingV2(req)) return companyFundingNotFound();
    return handleMatrixDomain(req, { kind: "company", action: hasCompanyFundingV2(req) ? "wallet-v2" : "wallet", id: s(p, "companyId") });
  } }),
  spec("companies/[companyId]/wallet/fund", { POST: (req, p) => hasCompanyFundingV2(req) ? handleMatrixDomain(req, { kind: "company", action: "wallet-fund-v2", id: s(p, "companyId") }) : companyFundingNotFound() }),
  spec("companies/[companyId]/wallet/orders", { POST: (req, p) => hasCompanyFundingV2(req) ? handleMatrixDomain(req, { kind: "company", action: "wallet-order-create-v2", id: s(p, "companyId") }) : companyFundingNotFound() }),
  spec("companies/[companyId]/wallet/orders/[orderId]", { GET: (req, p) => hasCompanyFundingV2(req) ? handleMatrixDomain(req, { kind: "company", action: "wallet-order-v2", id: s(p, "companyId"), orderId: s(p, "orderId") }) : companyFundingNotFound() }),
  spec("companies/[companyId]/wallet/packs", { GET: (req, p) => hasCompanyFundingV2(req) ? handleMatrixDomain(req, { kind: "company", action: "wallet-packs-v2", id: s(p, "companyId") }) : companyFundingNotFound() }),
  // Top-level wire-gated invitation routes
  spec("company-invitations", { GET: (req) => {
    if (!["1.6", "1.8"].includes(String(req.headers.get("Atum-Company-Wire")))) return companyWireNotFound();
    return handleMatrixDomain(req, { kind: "company", action: "invitation-self-directory" });
  } }),
  spec("email-invitations/claim", { POST: (req) => {
    if (req.headers.get("Atum-Company-Wire") !== "1.9") return companyWireNotFound("Atum-Company-Wire", true);
    return handleMatrixDomain(req, { kind: "company", action: "email-invitation-claim" });
  } }),
  spec("invite-links/[action]", { POST: (req, p) => {
    const action = s(p, "action");
    if (!["1.2", "1.3", "1.4", "1.5", "1.6"].includes(String(req.headers.get("Atum-Company-Wire"))) || !["preview", "redeem"].includes(action)) return companyWireNotFound();
    return handleMatrixDomain(req, { kind: "company", action: action === "preview" ? "invite-link-preview" : "invite-link-redeem" });
  } }),
];

interface TrieNode {
  readonly literal: Map<string, TrieNode>;
  param?: { readonly name: string; readonly node: TrieNode };
  catchAll?: { readonly name: string; readonly route: MatrixV1RouteSpec };
  route?: MatrixV1RouteSpec;
}

const makeNode = (): TrieNode => ({ literal: new Map() });

function buildTrie(routes: readonly MatrixV1RouteSpec[]): TrieNode {
  const root = makeNode();
  for (const entry of routes) {
    const segments = entry.template.split("/");
    let node = root;
    let finished = false;
    for (let i = 0; i < segments.length; i++) {
      const seg = segments[i]!;
      const catchAll = /^\[\.\.\.(\w+)\]$/.exec(seg);
      if (catchAll) {
        if (i !== segments.length - 1) throw new Error(`Catch-all must be terminal: ${entry.template}`);
        if (node.catchAll) throw new Error(`Duplicate catch-all at ${entry.template}`);
        node.catchAll = { name: catchAll[1]!, route: entry };
        finished = true;
        break;
      }
      const dyn = /^\[(\w+)\]$/.exec(seg);
      if (dyn) {
        if (!node.param) {
          node.param = { name: dyn[1]!, node: makeNode() };
        } else if (node.param.name !== dyn[1]!) {
          throw new Error(`Conflicting dynamic segment name ${dyn[1]!} vs ${node.param.name} at ${entry.template}`);
        }
        node = node.param.node;
      } else {
        let child = node.literal.get(seg);
        if (!child) {
          child = makeNode();
          node.literal.set(seg, child);
        }
        node = child;
      }
    }
    if (!finished) {
      if (node.route) throw new Error(`Duplicate route template: ${entry.template}`);
      node.route = entry;
    }
  }
  return root;
}

const ROUTE_TRIE = buildTrie(MATRIX_V1_ROUTES);

export interface MatchedMatrixV1Route {
  readonly spec: MatrixV1RouteSpec;
  readonly params: MatrixV1Params;
}

function matchNode(
  node: TrieNode,
  segments: readonly string[],
  index: number,
  params: MatrixV1Params,
): MatchedMatrixV1Route | null {
  if (index === segments.length) {
    return node.route ? { spec: node.route, params: { ...params } } : null;
  }
  const seg = segments[index]!;
  const lit = node.literal.get(seg);
  if (lit) {
    const matched = matchNode(lit, segments, index + 1, params);
    if (matched) return matched;
  }
  if (node.param) {
    params[node.param.name] = seg;
    const matched = matchNode(node.param.node, segments, index + 1, params);
    if (matched) return matched;
    delete params[node.param.name];
  }
  if (node.catchAll) {
    return {
      spec: node.catchAll.route,
      params: { ...params, [node.catchAll.name]: segments.slice(index) },
    };
  }
  return null;
}

export function matchMatrixV1Route(segments: readonly string[]): MatchedMatrixV1Route | null {
  if (segments.length === 0) return null;
  return matchNode(ROUTE_TRIE, segments, 0, {});
}

function allowHeaderFor(specEntry: MatrixV1RouteSpec): string {
  const allowed: MatrixV1HttpMethod[] = [...specEntry.methods];
  if (specEntry.handlers.GET && !allowed.includes("HEAD")) allowed.push("HEAD");
  if (!allowed.includes("OPTIONS")) allowed.push("OPTIONS");
  return allowed.join(", ");
}

export async function dispatchMatrixV1(
  request: Request,
  segments: readonly string[],
  methodOverride?: MatrixV1HttpMethod,
): Promise<Response> {
  const matched = matchMatrixV1Route(segments);
  if (!matched) {
    return new Response('{"error":"matrix_404"}', {
      status: 404,
      headers: { "Cache-Control": "no-store", "Content-Type": "application/json" },
    });
  }
  const method = (methodOverride ?? request.method.toUpperCase()) as MatrixV1HttpMethod;
  const direct = matched.spec.handlers[method];
  if (direct) return direct(request, matched.params);
  if (method === "HEAD" && matched.spec.handlers.GET) {
    const res = await matched.spec.handlers.GET(request, matched.params);
    await res.body?.cancel().catch(() => undefined);
    return new Response(null, { status: res.status, statusText: res.statusText, headers: res.headers });
  }
  const allow = allowHeaderFor(matched.spec);
  if (method === "OPTIONS") {
    return new Response(null, { status: 204, headers: { Allow: allow } });
  }
  return new Response(null, { status: 405, headers: { Allow: allow } });
}

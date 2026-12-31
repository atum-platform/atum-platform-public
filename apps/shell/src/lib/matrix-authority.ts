import type { MatrixAudienceResource } from "./matrix-audience";
import { createHash, createHmac, randomBytes } from "node:crypto";
import { readBoundedEmpty, readBoundedJson } from "./http-body.ts";
import { isPlainObject, isUuid } from "./http-guards.ts";
import type { AppleDomain, AppleResource } from "./apple-purchases.ts";
import { currentMatrixDevice, finishMasSessions, finishOwnDeviceSessions, matrixBindingProof } from "./matrix-device-session.ts";
import { EndOwnDeviceSessionRequestSchema, EndOwnDeviceSessionResponseSchema,
  PANEL_CONTEXT_NEGOTIATION_HEADER, WORK_PHONE_CAPABILITIES_HEADER, WORK_PHONE_CAPABILITIES_HEADER_VALUE, evaluateMobileMeResponse } from "@atum/protocol";
import type { MatrixMacJobResource } from "./mac-jobs.ts";
import * as oidc from "openid-client";
import { matrixGroupBudgetInput } from "./matrix-group-budget.ts";
import { matrixGroupNoticeInput } from "./matrix-group-notice.ts";
import { AgentHireRefusalSchema, ManagedRecallRequestSchema, isAssistantNameErrorCode,
  type AssistantNameErrorCode } from "@atum/protocol";
import type { MatrixCompanyResource, MatrixCompanyWorkspace } from "./matrix-company-workspace.ts";
import type { AppLaunchIssueError } from "./app-launch";
import { MAX_SKILL_BUNDLE_REQUEST_BYTES } from "./assistant-content.ts";
import type { MatrixWallet, MatrixWalletResource } from "./matrix-wallet.ts";
import type { MatrixStoreDomain, MatrixStoreResource } from "./matrix-store.ts";
import type { MatrixPetsDomain, MatrixPetsResource } from "./matrix-pets.ts";
import type { MatrixAliasDirectory, MatrixAliasResource } from "./matrix-alias-directory.ts";
import type { MatrixOfficialAccounts, MatrixOfficialAccountsResource } from "./matrix-official-accounts.ts";
import type { MatrixChatsDomain } from "./matrix-chats.ts";
import type { MatrixRecallDomain } from "./managed-recall.ts";
import { matrixHumanUserRecorder } from "./matrix-human-user.ts";
import { elapsedMs, failureFields, formatMasRetry, formatMatrix503, isUnavailableReason, publishesUnavailableReason, resourceRoute,
  unavailableReasonOf, type UnavailableReason } from "./matrix-503-log.ts";
import { DEFAULT_MAS_TIMINGS, MAS_WRITE_TIMEOUT_MS, adoptMasFailure, failureKindOf, masBeginRepeat, masCanRepeat, masFailureOf, masFreshOperation, masHasFailure,
  masOperation, masRemainingMs, masRepeated, masTransport, masTransportRetried, recordMasFailure, tagMasFailure, type MasFailure, type MasFetch } from "./mas-transport.ts";
import type { AppBotUserResource, AppBotsUserDomain } from "./app-bots/user";
import type {
  MatrixProtonCheckoutDomain,
  MatrixProtonCheckoutResource,
} from "./matrix-proton-checkout.ts";
import { matrixBrowserConfig, matrixBrowserHeaders, matrixBrowserResourceAllowed, type MatrixBrowserConfig } from "./matrix-browser-policy.ts";
import { isFirstPartyClientRoleMatch, type FirstPartyClientKind } from "./first-party-clients.ts";
import type { MatrixDeviceServicesResource } from "./device-services.ts";
import type { MatrixAnsweringResource } from "./cloud-answering.ts";
import type { MatrixAgentServiceStatusResource } from "./agent-service-status.ts";
import type { MatrixExecutionPolicyResource } from "./execution-policy.ts";
import type { MatrixManagedModelResource } from "./managed-model-authority.ts";
import type { MatrixAgentModelBootstrapResource } from "./agent-model-bootstrap.ts";
import type { MatrixDailyCapNoticeResource } from "./daily-cap-notice.ts";
import type { MatrixGoogleResource } from "./google-connection-authority.ts";
import type { MatrixAgentHomeResource } from "./matrix-agent-home.ts";
import type { MatrixBrowserImportResource } from "./browser-import-authority.ts";
import type { MatrixProviderConnectionsResource } from "./provider-connections.ts";
import type { MatrixChatGptRelayResource } from "./chatgpt-relay.ts";
import type { MatrixAgentSweepResource } from "./agent-sweep.ts";
import type { MatrixAgentSourcesResource } from "./agent-sources.ts";
import type { CloudSignup, CloudSignupOutcome, SignupOutcome } from "./cloud-signup.ts";
import type { CloudAgentCreate } from "./cloud-agent-create.ts";
import { allowanceIdentityFromMas, type AllowanceIdentity } from "./matrix-allowance-identity.ts";
import { settleAppIdLookup, type AppIdLookup } from "./app-identity-lookup.ts";

/** A frozen refusal reason, carried in details.reason: S1's, and the alias directory's
 * closed policy and rename wait (spec/public-handles/v1). A 503 may also carry one of the
 * closed unavailable reasons (matrix-503-log.ts); only the Mac-facing executor routes publish it. */
export type MatrixRefusalReason = "cloud_answering" | "room_cap" | "group_budget_unavailable"
  | "alias_claims_closed" | "alias_rename_too_soon" | "capacity_unavailable"
  | "entitlement_required" | "consent_required" | "unavailable" | "limit"
  | "invite_target_unavailable" | "invite_lookup_limited" | "company_creation_closed" | "last_admin"
  | "company_wallet_not_empty"
  | "invite_link_unavailable" | "invite_link_limit_reached" | "invite_link_rate_limited"
  | "owner_transfer_required" | "owner_generation_conflict" | "role_change_forbidden"
  | "owner_target_unavailable" | "invitation_unavailable" | "invitation_terminal"
  | "invitation_expired" | "invitation_changed_input"
  | "email_invite_denied" | "email_invite_claim_required" | "email_invite_capacity"
  | "email_invite_limited" | "member_add_limited" | "email_invite_identity_unavailable" | "email_invite_verification_unavailable"
  | "channel_unavailable" | "channel_invitation_unavailable" | "channel_not_admitted"
  | "channel_creation_restricted" | "channel_visibility_immutable" | "default_channel_protected"
  | "channel_archived" | "channel_name_conflict" | "admission_generation_conflict" | "channel_limit_reached"
  | "conversation_unavailable" | "participant_unavailable" | "participant_limit"
  | "participant_set_conflict" | "admission_epoch_conflict" | "conversation_read_only" | "conversation_limit_reached"
  | "audience_revoked" | "target_mismatch" | "admission_epoch_stale"
  | "audience_generation_stale" | "preview_scope_mismatch" | "preview_unavailable"
  | "provider_unavailable" | "stale_plan" | "plan_too_large"
  | "mapping_unresolved" | "witness_incomplete" | "unsupported_target_kind"
  | "participant_digest_mismatch"
  | "agent_home_publication_in_flight"
  | "agent_home_publication_changed_replay"
  | "agent_home_publication_queue_full"
  | "agent_home_archive_upload_busy"
  | "agent_home_archive_conflict"
  | "agent_home_archive_changed_replay"
  | "agent_home_archive_upload_incomplete"
  | "agent_home_archive_size_mismatch"
  | "agent_home_archive_replayed"
  | "sandbox_cap_exceeded" | "invalid" | "checkout_closed" | "environment_mismatch" | "invalid_signature" | "wrong_bundle"
  | "hire_required"
  | "hire_renewal_required"
  | "hire_insufficient_protons"
  /** company-funding/2.1: the member's own wallet cannot cover a transfer to the company. */
  | "insufficient_protons"
  /** MSG-SLICE-4: Synapse AtumInviteGuard refused outbound bot invite, room audience mismatch, or rate limit hit. */
  | "invite_denied"
  | "room_audience_invalid"
  | "rate_limited"
  /** REQ-MSG-BOT-INFRA-01: Strangers-to-Bot v1 closed refusal reasons. */
  | "public_agent_unavailable"
  | "friends_only"
  | "public_agent_visitor_cap"
  | "stranger_funding_required"
  /** REQ-AGENT-DEFAULT-REACHABILITY-01: Contact reach closed refusal reasons. */
  | "contacts_budget_exhausted"
  | "funding_required"
  | "assistant_not_ready"
  | "budget_below_allocated"
  | UnavailableReason;

// Server composition only. No cookie session, JWT minting or legacy-auth fallback.
export class MatrixAuthorityError extends Error {
  readonly status: 400 | 401 | 403 | 404 | 409 | 413 | 422 | 428 | 429 | 503;
  readonly launchError: AppLaunchIssueError | undefined;
  readonly retryAfterSeconds: number | undefined;
  /** A refused assistant name (0192): answered as 422 with this code. */
  readonly nameError: AssistantNameErrorCode | undefined;
  /** A frozen refusal reason, carried in details.reason. */
  readonly reason: MatrixRefusalReason | undefined;
  /** Extra detail fields carried beside `details.reason` (the hire price, say). */
  readonly refusalDetails: Readonly<Record<string, unknown>> | undefined;
  /** Which MAS call failed and how, set on a 503 mas_unavailable that MAS's transport caused (mas-transport.ts). */
  masFailure?: MasFailure;
  constructor(status: 400 | 401 | 403 | 404 | 409 | 413 | 422 | 428 | 429 | 503, launchError?: AppLaunchIssueError, retryAfterSeconds?: number,
    nameError?: AssistantNameErrorCode, reason?: MatrixRefusalReason, refusalDetails?: Readonly<Record<string, unknown>>) {
    super(`matrix_${status}`); this.status = status; this.launchError = launchError;
    this.retryAfterSeconds = retryAfterSeconds; this.nameError = nameError; this.reason = reason;
    this.refusalDetails = refusalDetails;
  }
}
/** A 503 with its closed reason (matrix-503-log.ts). */
export const unavailable = (reason: UnavailableReason) => new MatrixAuthorityError(503, undefined, undefined, undefined, reason);
/** The same error kept when it already names a closed reason; otherwise `fallback`. A catch block that
 * used to turn anything into a bare 503 uses this, so the reason from underneath survives. */
export const asUnavailable = (error: unknown, fallback: UnavailableReason = "mas_unavailable"): MatrixAuthorityError =>
  error instanceof MatrixAuthorityError && error.status === 503 && isUnavailableReason(error.reason) ? error : unavailable(fallback);

/** Preserve only the fixed public hire quote from a SQL exception detail. */
export function hireRefusalDetails(details: string | null | undefined): Readonly<Record<string, unknown>> | undefined {
  try {
    const parsed = AgentHireRefusalSchema.safeParse(details ? JSON.parse(details) : undefined);
    return parsed.success ? { hire: parsed.data } : undefined;
  } catch {
    return undefined;
  }
}
/** A MAS read that failed in transport (no answer, a timeout, a 5xx, a credential MAS no longer
 * accepts). An idempotent read may be repeated once after this and only after this. */
class MasTransientError extends MatrixAuthorityError {
  constructor() { super(503, undefined, undefined, undefined, "mas_unavailable"); }
}
/** The name rules (0192) refuse with their own codes; a name that reaches either name
 * constraint some other way is still a refused name, never a server error. */
function assistantNameRefusal(error: { code?: string | null; message?: string | null }): AssistantNameErrorCode | null {
  if (isAssistantNameErrorCode(error.message)) return error.message;
  if (error.code === "23514" && /\b(assistants_display_name_valid|handles_assistant_name_valid)\b/.test(error.message ?? ""))
    return "assistant_name_invalid";
  return null;
}
/** A SQL or PostgREST error as the redacted status the domain answers with. The SQL text
 * never reaches a client. A per-owner bound (0150) is SQLSTATE PT429 with the seconds to
 * wait in its detail. */
const PT429_RETRY_DEFAULTS: Partial<Record<string, { reason: MatrixRefusalReason; fallback: number }>> = {
  invite_lookup_limited: { reason: "invite_lookup_limited", fallback: 600 },
  invite_link_rate_limited: { reason: "invite_link_rate_limited", fallback: 3600 },
  member_add_limited: { reason: "member_add_limited", fallback: 3600 },
  email_invite_limited: { reason: "email_invite_limited", fallback: 3600 },
  public_agent_visitor_cap: { reason: "public_agent_visitor_cap", fallback: 3600 },
  contacts_budget_exhausted: { reason: "contacts_budget_exhausted", fallback: 3600 },
};
const CODED_RPC_REASONS: Readonly<Record<string, { status: 403 | 404 | 409; reason: MatrixRefusalReason }>> = {
  "42501:public_agent_unavailable": { status: 403, reason: "public_agent_unavailable" },
  "42501:friends_only": { status: 403, reason: "friends_only" },
  "42501:company_creation_closed": { status: 403, reason: "company_creation_closed" },
  "PT404:invite_target_unavailable": { status: 404, reason: "invite_target_unavailable" },
  "PT409:stranger_funding_required": { status: 409, reason: "stranger_funding_required" },
  "PT409:funding_required": { status: 409, reason: "funding_required" },
  "PT409:assistant_not_ready": { status: 409, reason: "assistant_not_ready" },
  "PT409:last_admin": { status: 409, reason: "last_admin" },
  "PT409:company_wallet_not_empty": { status: 409, reason: "company_wallet_not_empty" },
};
const MESSAGE_RPC_STATUS: Partial<Record<string, 403 | 404 | 409 | 503>> = {
  invite_link_unavailable: 404, owner_target_unavailable: 404, invitation_unavailable: 404,
  channel_unavailable: 404, channel_invitation_unavailable: 404, conversation_unavailable: 404, participant_unavailable: 404,
  audience_revoked: 403, channel_not_admitted: 403, channel_creation_restricted: 403,
  invite_link_limit_reached: 409, owner_transfer_required: 409, owner_generation_conflict: 409,
  role_change_forbidden: 409, invitation_terminal: 409, invitation_expired: 409, invitation_changed_input: 409,
  email_invite_claim_required: 409, email_invite_capacity: 409, channel_visibility_immutable: 409,
  default_channel_protected: 409, channel_archived: 409, channel_name_conflict: 409, admission_generation_conflict: 409,
  participant_limit: 409, participant_set_conflict: 409, admission_epoch_conflict: 409, conversation_read_only: 409,
  target_mismatch: 409, admission_epoch_stale: 409, audience_generation_stale: 409, preview_scope_mismatch: 409,
  stale_plan: 409, plan_too_large: 409, mapping_unresolved: 409, witness_incomplete: 409,
  unsupported_target_kind: 409, participant_digest_mismatch: 409,
  email_invite_identity_unavailable: 503, email_invite_verification_unavailable: 503,
  preview_unavailable: 503, provider_unavailable: 503,
};
export function matrixRpcError(error: { code?: string | null; message?: string | null; details?: string | null;
}): MatrixAuthorityError {
  const nameError = assistantNameRefusal(error);
  if (nameError) return new MatrixAuthorityError(422, undefined, undefined, nameError);
  const msg = error.message ?? "";
  if (error.code === "PT429") {
    if (msg === "room_cap" && error.details === "room_cap")
      return new MatrixAuthorityError(429, undefined, undefined, undefined, "room_cap");
    const retry = Number(error.details);
    const entry = PT429_RETRY_DEFAULTS[msg];
    const bounded = Number.isSafeInteger(retry) && retry >= 1 && retry <= 86400 ? retry : (entry?.fallback ?? 3600);
    return new MatrixAuthorityError(429, undefined, bounded, undefined, entry?.reason);
  }
  if (error.code === "PT409" && msg === "budget_below_allocated") {
    const allocated = Number(error.details);
    return new MatrixAuthorityError(
      409, undefined, undefined, undefined, "budget_below_allocated",
      Number.isSafeInteger(allocated) && allocated >= 0 ? { allocatedMicroUsd: allocated } : undefined,
    );
  }
  if (error.code === "PT409" && msg === "hire_required")
    return new MatrixAuthorityError(409, undefined, undefined, undefined, "hire_required", hireRefusalDetails(error.details));
  if (error.code === "PT503" && msg === "contacts_reach_paused") return unavailable("store_unavailable");
  const coded = error.code ? CODED_RPC_REASONS[`${error.code}:${msg}`] : undefined;
  if (coded) return new MatrixAuthorityError(coded.status, undefined, undefined, undefined, coded.reason);
  const companyStatus = MESSAGE_RPC_STATUS[msg];
  if (companyStatus !== undefined)
    return new MatrixAuthorityError(companyStatus, undefined, undefined, undefined, msg as MatrixRefusalReason);
  // spec/cloud-answering/v1 local_fence.denied: a Mac's claim or enrollment for an agent that
  // answers in the cloud (0179) says so, so the desktop can show it instead of a bare 403.
  if (msg === "matrix_denied" && error.details === "cloud_answering")
    return new MatrixAuthorityError(403, undefined, undefined, undefined, "cloud_answering");
  const status = error.code === "PT409" || msg === "matrix_order_pending"
      || (error.code === "23505" && msg === "matrix_conflict")
      ? 409 :
    msg === "matrix_not_found" || msg === "pet_not_found" ? 404 :
    error.code === "42501" || msg === "matrix_denied" || msg === "matrix_conflict" ? 403 :
    msg === "matrix_invalid" || msg === "matrix_payment_mismatch" ||
              (error.code === "54000" && msg === "payload_too_large") ||
              error.code === "23514" ? 400 : 503;
  // Any SQL error we do not map (a timeout, an outage, an internal error) is the store failing.
  return status === 503 ? unavailable("store_unavailable") : new MatrixAuthorityError(status);
}
/** Redacted operational reason codes for provider operations left pending and for failed
 * compensation, on the existing console diagnostics. Fields are fixed codes, booleans and
 * the executor UUID an operator reconciles by (runbook "Recovery and activation gates");
 * never a token, secret, request body or provider response. */
export type MatrixDiagnosticEvent =
  | "atum_matrix_executor_pending" | "atum_matrix_executor_compensation"
  | "atum_matrix_executor_revoke_unconfirmed" | "atum_matrix_provision_pending" | "atum_matrix_cleanup_unconfirmed"
  | "atum_matrix_human_user_unrecorded"
  | "atum_matrix_handle_profile_unavailable"
  | "atum_matrix_beta_audience_unavailable"
  /** The company starter grant's identity read or bind failed; the company call went ahead. Closed reason only. */
  | "atum_matrix_allowance_identity_deferred"
  /** Cloud at sign-up (cloud-signup.ts): one closed outcome code, never an ID, token or content. */
  | "atum_cloud_signup"
  /** Cloud placement of an agent created later (cloud-agent-create.ts): one closed event and reason, never an ID. */
  | "atum_cloud_agent_create"
  /** A MAS call failed once and its repeat on a fresh connection worked: no 503 (mas-transport.ts). */
  | "atum_mas_retry"
  /** One per 503: route label, closed reason, milliseconds (matrix-503-log.ts). */
  | "atum_matrix_503"
  /** Which participant status read failed on a cloud controller route; role and closed reason only. */
  | "atum_cloud_participant_status"
  /** A38 owner time zone report before native provisioning or on roster read: one closed outcome, never the value. */
  | "atum_owner_time_zone"
  /** 0333 coarse owner location report on a native read: one closed outcome and source, never the place. */
  | "atum_owner_location"
  /** 0441 owner language report on a native read: one closed outcome, never the language. */
  | "atum_owner_language"
  /** Agent chat awareness (chat-view.ts, chat-view-session.ts): operation, counts, bytes and a closed reason; never content, an ID or a token. */
  | "atum_chat_view" | "atum_chat_view_session"
  /** Pet provider hold release: one closed phase and, only for HTTP refusal, its numeric status. */
  | "atum_pet_provider_failure"
  /** Cloud controller sweep/source 503 phase diagnostic: closed operation, phase, status, and reason only. */
  | "atum_cloud_sweep_failure" | "atum_cloud_sources_failure"
  /** Company private CoS controller/event 503 phase diagnostic: closed operation, phase, status, and reason only. */
  | "atum_private_cos_controller_failure" | "atum_private_cos_event_failure";
export type MatrixDiagnostics = (event: MatrixDiagnosticEvent, fields: Readonly<Record<string, string | boolean | number>>) => void;
export const consoleDiagnostics: MatrixDiagnostics = (event, fields) => {
  if (event === "atum_matrix_503") console.warn(formatMatrix503(fields));
  else if (event === "atum_mas_retry") console.warn(formatMasRetry(fields));
  else console.warn(event, fields);
};
export type DomainIdentity = { issuer: string; subject: string; principal: string;
};
/** The native caller class is derived from the admitted MAS client id. It is
 * never read from a request body, header, cookie, or query parameter. */
export type MatrixNativeTransport = "desktop" | "ios";
/** `signal` lets a best-effort caller cancel its request (postgrest-js abortSignal); most callers omit it. */
export type Rpc = (name: string, args: Record<string, unknown>, options?: { signal?: AbortSignal }) => Promise<any>;
export type MatrixAppResource = { kind: "app"; slug: string; action: "connection" | "connect" | "confirm" | "disconnect";
};
export type MatrixAppWorkspaceResource =
  | "apps" | { kind: "app"; slug: string; action: "manifest" | "launch" | "history" | "panel-link" };
export type MatrixAppProxyResource = { kind: "app-proxy"; slug: string; action: "executor" | "invocation" | "turn";
};
export type MatrixAgentResource =
  | 'agents' | 'agent-profiles' | { kind: 'agent'; id: string; action: 'definition' }
  | { kind: 'agent'; id: string; action: 'avatar' }
  | { kind: 'agent'; id: string; action: 'presentation' }
  | { kind: 'agent'; id: string; action: 'routines' }
  | { kind: 'agent'; id: string; action: 'routine-runs'; routineId: string }
  | { kind: 'agent'; id: string; action: 'memory' }
  | { kind: 'agent'; id: string; action: 'pet' }
  | { kind: 'agent'; id: string; action: 'skill'; sha256: string };
/** Retiring an agent (0146) needs MAS, so the domain handler owns it, not agent definitions. */
export type MatrixAgentRetireResource = { kind: 'agent'; id: string; action: 'retire' | 'renew';
};
export type MatrixAgentDefinitions = (owner: DomainIdentity, resource: MatrixAgentResource, input: unknown) => Promise<unknown>;
export type MatrixAgentLifecycleResource = "agent-lifecycle";
export interface MatrixAgentLifecycleDomain {
  capability(owner: DomainIdentity): Promise<unknown>;
  operation(owner: DomainIdentity, input: unknown): Promise<unknown>;
}
export type MatrixCloudResource =
  | "cloud-status" | "cloud-file-status" | "cloud-disclosure" | "cloud-trial" | "cloud-funding" | "cloud-enrollments" | "cloud-stop" | "cloud-file-grants" | "drive-account"
  | "cloud-workspaces"
  | { kind: "cloud-enrollment"; id: string; action: "revoke" | "handoff" | "verification" };
/** S1 owner routes (device-services.ts, cloud-answering.ts). `revokeExecutor` is the retirement path's MAS revocation. */
export interface MatrixS1Domain {
  audience?(owner: DomainIdentity, request: Request, resource: MatrixAudienceResource): Promise<Response>;
  guests?(owner: DomainIdentity, request: Request, agentPrincipal: string, action?: "guests" | "guests-intro"): Promise<Response>;
  peerBots?(owner: DomainIdentity, request: Request, agentPrincipal: string,
    action?: "peer-bots" | "peer-bots-accept" | "peer-bots-revoke" | "peer-bots-room", roomId?: string): Promise<Response>;
  strangers?(owner: DomainIdentity, request: Request, agentPrincipal: string,
    action: "access-policy" | "strangers" | "strangers-approve" | "strangers-block" | "strangers-unblock" | "contacts-block" | "contacts-unblock" | "contacts-blocks",
    sessionId?: string): Promise<Response>;
  deviceServices(owner: DomainIdentity, request: Request, resource: MatrixDeviceServicesResource): Promise<Response>;
  answering(owner: DomainIdentity, request: Request, agentPrincipal: string, revokeExecutor: (executorId: string) => Promise<unknown>): Promise<Response>;
  serviceStatus(owner: DomainIdentity, request: Request, agentPrincipal: string): Promise<Response>;
  executionPolicy(owner: DomainIdentity, request: Request, agentPrincipal: string,
    action: MatrixExecutionPolicyResource["action"]): Promise<Response>;
  modelChoice(owner: DomainIdentity, request: Request, agentPrincipal: string,
    action: MatrixManagedModelResource["action"]): Promise<Response>;
  agentModelBootstrap?(owner: DomainIdentity, request: Request): Promise<Response>;
  dailyCapNotice(owner: DomainIdentity, request: Request, agentPrincipal: string): Promise<Response>;
  macJobs?(owner: DomainIdentity, request: Request, resource: MatrixMacJobResource): Promise<Response>;
  sweep(owner: DomainIdentity, request: Request, resource: MatrixAgentSweepResource): Promise<Response>;
  sources?(owner: DomainIdentity, request: Request, resource: MatrixAgentSourcesResource, deviceId?: string): Promise<Response>;
  home?(owner: DomainIdentity, request: Request, resource: MatrixAgentHomeResource,
    transport: MatrixNativeTransport): Promise<Response>;
  browserImport?(owner: DomainIdentity, request: Request, resource: MatrixBrowserImportResource): Promise<Response>;
  google?(owner: DomainIdentity, request: Request, resource: MatrixGoogleResource): Promise<Response>;
  providerConnections?(owner: DomainIdentity, request: Request,
    resource: MatrixProviderConnectionsResource): Promise<Response>;
  chatGptRelay?(owner: DomainIdentity, request: Request,
    resource: MatrixChatGptRelayResource): Promise<Response>;
}
export type MatrixCloudDomain = (owner: DomainIdentity, request: Request, resource: MatrixCloudResource) => Promise<Response>;
export type MatrixWorkPetResource = { kind: "work"; action: "pet" | "pets" | "pets-visit" };
export type MatrixResource =
  | "matrix-binding" | "end-device-session" | "group-notice" | "pet-roaming" | "local-executor-capabilities" | "owner-location" | "me" | "assistant" | "executor" | "invocation" | "lease" | "agent-identity" | MatrixAppResource | MatrixAppWorkspaceResource | MatrixAppProxyResource | MatrixAgentResource | MatrixAgentLifecycleResource | MatrixAgentRetireResource | MatrixWalletResource | MatrixCloudResource
  | MatrixStoreResource
  | AppleResource | MatrixProtonCheckoutResource | MatrixCompanyResource | MatrixAliasResource | MatrixPetsResource | MatrixWorkPetResource | AppBotUserResource
  | { kind: "agent"; id: string; action: "guests" | "guests-intro" }
  | { kind: "agent"; id: string; action: "peer-bots" }
  | { kind: "agent"; id: string; action: "peer-bots-accept" | "peer-bots-revoke" | "peer-bots-room"; roomId: string }
  | { kind: "agent"; id: string; action: "access-policy" | "strangers" | "contacts-block" | "contacts-unblock" | "contacts-blocks" }
  | { kind: "agent"; id: string; action: "strangers-approve" | "strangers-block" | "strangers-unblock"; sessionId: string }
  | "public-agent-start"
  | MatrixAudienceResource | "agent-attribution" | MatrixDeviceServicesResource | MatrixAnsweringResource | MatrixAgentServiceStatusResource
  | MatrixExecutionPolicyResource | MatrixManagedModelResource | MatrixAgentModelBootstrapResource | MatrixDailyCapNoticeResource | MatrixOfficialAccountsResource
  | MatrixMacJobResource | MatrixGoogleResource | MatrixAgentHomeResource | MatrixBrowserImportResource | MatrixAgentSweepResource | MatrixAgentSourcesResource
  | MatrixProviderConnectionsResource | MatrixChatGptRelayResource | "chats" | "recall";
/** An app proxy's app id by identity: `missing` is 403 as before, a failed lookup is 503. */
async function requireProxyAppId(appProxies: MatrixAppProxies, slug: string): Promise<string> {
  const lookup = await settleAppIdLookup(appProxies.knownAppId, slug);
  if (lookup.status === "unavailable") throw new MatrixAuthorityError(503);
  if (lookup.status === "missing") throw new MatrixAuthorityError(403);
  return lookup.appId;
}
export interface MatrixAppProxies {
  enabled(): boolean;
  /** Typed identity lookup (plan 2.6): `missing` is 403, `unavailable` is 503. Never capability. */
  knownAppId: AppIdLookup;
  /** The registry's approved version; `displayName` names a proxy provisioned for it (0150). */
  resolveVersion(slug: string): Promise<{ appId: string; appVersionId: string; displayName?: string;
  } | null>;
  turn?(owner: DomainIdentity, slug: string, approved: { appId: string; appVersionId: string },
    input: MatrixAppTurnInput, signal: AbortSignal): Promise<{ text: string }>;
}
export interface MatrixAppTurnInput { invocationId: string; text: string; mentionedUserIds: string[];
}
export type MatrixAppLinks = (owner: DomainIdentity, resource: MatrixAppResource, input: unknown,
  transport: MatrixNativeTransport) => Promise<unknown>;
export type MatrixAppWorkspace = (owner: DomainIdentity, resource: MatrixAppWorkspaceResource, input: unknown,
  request?: Request, transport?: MatrixNativeTransport) => Promise<unknown>;
export interface NamedIdentityCacheOptions {
  /** Positive TTL in milliseconds; 0 disables cross-request caching (in-flight singleflight still runs). Defaults to 15_000. */
  ttlMs?: number;
  /** Maximum cached `(issuer, subject)` entries (LRU eviction). Defaults to 1024. */
  maxEntries?: number;
  /** Monotonic clock in milliseconds (injectable for deterministic tests). Defaults to `performance.now`. */
  now?: () => number;
}
export const DEFAULT_NAMED_IDENTITY_CACHE_TTL_MS = 15_000;
export const DEFAULT_NAMED_IDENTITY_CACHE_MAX_ENTRIES = 1024;
type NamedIdentityCacheController = {
  invalidateNamedIdentity(issuer: string, subject: string): void;
  clearNamedIdentityCache(): void;
};
const domainHandlerIdentityCaches = new WeakMap<object, NamedIdentityCacheController>();
/** Immediately evict one `(issuer, subject)` entry from a `matrixDomainHandler` instance's named-identity LRU cache. */
export function invalidateMatrixDomainNamedIdentity(handler: unknown, issuer: string, subject: string): void {
  if (typeof handler === "function") domainHandlerIdentityCaches.get(handler)?.invalidateNamedIdentity(issuer, subject);
}
/** Immediately clear all cached named identities on a `matrixDomainHandler` instance. */
export function clearMatrixDomainNamedIdentityCache(handler: unknown): void {
  if (typeof handler === "function") domainHandlerIdentityCaches.get(handler)?.clearNamedIdentityCache();
}
export interface MatrixAuthorityConfig {
  issuer: string;
  nativeClientId: string;
  introspectionClientId: string;
  introspectionClientSecret: string;
  operatorClientId: string;
  operatorClientSecret: string;
  adminBaseUrl: string;
  /** Trusted HTTPS Matrix client origin for native profile reads. */
  profileBaseUrl?: string;
  adminAccess?: { clientId: string; clientSecret: string };
  /** Dedicated pre-provisioned Synapse administrator bearer. It is used only
   * for the GET-only app-bot room-state verifier and never leaves the Shell. */
  roomVerifierAccessToken?: string;
  accountDeletionSynapseAdminToken?: string;
  browser?: MatrixBrowserConfig;
  /** The iPhone's domain client (atum.mobile-native-api/1 §6). Absent, every phone token is refused. */
  iosDomainClientId?: string;
  iosMatrixClientId?: string;
  iosCombinedClientId?: string;
  macCombinedClientId?: string;
  browserCombinedClientId?: string;
  matrixBindingEnabled?: boolean;
  /** RD-7 P-0: optional overrides for /me capability negotiation; defaults to process.env (default OFF). */
  workPhoneEnabled?: boolean;
  workPhoneAudience?: "internal" | "public";
  workPhoneCapabilitiesRevision?: string;
  /** Bounded short-TTL LRU configuration for `resolveNamedIdentity()`. */
  namedIdentityCache?: NamedIdentityCacheOptions;
}

/** A public client ID setting: empty or unset means not configured; anything else must be clean. */
function optionalClientId(env: Record<string, string | undefined>, name: string): string | undefined {
  const value = env[name];
  if (value === undefined || value === "") return undefined;
  if (value.length > 1024 || value.trim() !== value || /[\r\n\0]/.test(value)) throw new MatrixAuthorityError(503);
  return value;
}

/** The installed iPhone clients retain their paired configuration. Combined
 * clients (iPhone, Mac, Web) can each be enabled independently with their own static ULID. */
function optionalAudienceClients(env: Record<string, string | undefined>, configured: readonly string[]) {
  const domain = optionalClientId(env, "ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID");
  const matrix = optionalClientId(env, "ATUM_MATRIX_IOS_MATRIX_CLIENT_ID");
  const iosCombined = optionalClientId(env, "ATUM_MATRIX_IOS_COMBINED_CLIENT_ID");
  const macCombined = optionalClientId(env, "ATUM_MATRIX_MAC_COMBINED_CLIENT_ID");
  const browserCombined = optionalClientId(env, "ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID");
  if (domain === undefined && matrix === undefined && iosCombined === undefined
      && macCombined === undefined && browserCombined === undefined) return {};
  if (domain !== undefined && matrix === undefined) throw new MatrixAuthorityError(503);
  for (const combined of [iosCombined, macCombined, browserCombined]) {
    if (combined && !/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(combined)) throw new MatrixAuthorityError(503);
  }
  const browserClient = optionalClientId(env, "ATUM_MATRIX_BROWSER_CLIENT_ID");
  const browserMatrix = optionalClientId(env, "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID");
  const driveCompanion = optionalClientId(env, "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID");
  const optionalRoles: ReadonlyArray<readonly [string | undefined, FirstPartyClientKind]> = [
    [browserClient, "browser_domain"],
    [browserMatrix, "browser_matrix"],
    [driveCompanion, "drive_engine"],
    [domain, "ios_domain"],
    [matrix, "ios_matrix"],
    [iosCombined, "ios_combined"],
    [macCombined, "mac_combined"],
    [browserCombined, "browser_combined"],
  ];
  if (optionalRoles.some(([id, kind]) => !isFirstPartyClientRoleMatch(id, kind))) throw new MatrixAuthorityError(503);
  const ids = [...configured, ...optionalRoles.map(([id]) => id)].filter((id): id is string => id !== undefined);
  if (new Set(ids).size !== ids.length) throw new MatrixAuthorityError(503);
  return {
    ...(domain ? { iosDomainClientId: domain } : {}),
    ...(matrix ? { iosMatrixClientId: matrix } : {}),
    ...(iosCombined ? { iosCombinedClientId: iosCombined } : {}),
    ...(macCombined ? { macCombinedClientId: macCombined } : {}),
    ...(browserCombined ? { browserCombinedClientId: browserCombined } : {}),
  };
}

export function matrixAuthorityConfig(env: Record<string, string | undefined>): MatrixAuthorityConfig | null {
  if (env.ATUM_MATRIX_DOMAIN_ENABLED !== "true") return null;
  const names = ["ISSUER", "NATIVE_CLIENT_ID", "INTROSPECTION_CLIENT_ID", "INTROSPECTION_CLIENT_SECRET", "OPERATOR_CLIENT_ID", "OPERATOR_CLIENT_SECRET"];
  const values = names.map((name) => env[`ATUM_MATRIX_${name}`]);
  if (values.some(
      (value) => !value || value.trim() !== value || /[\r\n\0]/.test(value))) throw new MatrixAuthorityError(503);
  const [issuer, nativeClientId, introspectionClientId, introspectionClientSecret, operatorClientId, operatorClientSecret] = values as string[];
  const url = new URL(issuer!);
  if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash ||
      nativeClientId === introspectionClientId || nativeClientId === operatorClientId || introspectionClientId === operatorClientId ||
      !isFirstPartyClientRoleMatch(nativeClientId, "mac_domain") ||
      !isFirstPartyClientRoleMatch(introspectionClientId, null) ||
      !isFirstPartyClientRoleMatch(operatorClientId, null))
    throw new MatrixAuthorityError(503);
  const adminBaseUrl = env.ATUM_MATRIX_ADMIN_BASE_URL;
  const profileBaseUrl=env.ATUM_MATRIX_PROFILE_BASE_URL;
  if (profileBaseUrl && (new URL(profileBaseUrl).protocol!=="https:" || new URL(profileBaseUrl).origin!==profileBaseUrl)) throw new MatrixAuthorityError(503);
  const clientId = env.ATUM_MATRIX_ADMIN_ACCESS_CLIENT_ID;
  const clientSecret = env.ATUM_MATRIX_ADMIN_ACCESS_CLIENT_SECRET;
  const roomVerifierAccessToken = env.ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN || undefined;
  const accountDeletionSynapseAdminToken = env.ATUM_ACCOUNT_DELETION_SYNAPSE_ADMIN_TOKEN || undefined;
  try {
    const admin = new URL(adminBaseUrl!);
    if (!adminBaseUrl || adminBaseUrl.trim() !== adminBaseUrl || /[\r\n\0]/.test(adminBaseUrl) ||
        admin.protocol !== "https:" || admin.username || admin.password || admin.search || admin.hash || admin.pathname !== "/")
      throw new Error("invalid admin origin");
    if (clientId || clientSecret) {
      if (!clientId || !clientSecret || [clientId, clientSecret].some(
          (v) => v.trim() !== v || /[\r\n\0]/.test(v)))
        throw new Error("invalid service access pair");
    }
    if (roomVerifierAccessToken !== undefined && (roomVerifierAccessToken.length > 8192
      || roomVerifierAccessToken.trim() !== roomVerifierAccessToken
      || /[\r\n\0]/.test(roomVerifierAccessToken))) throw new Error("invalid room verifier token");
  } catch { throw new MatrixAuthorityError(503); }
  let browser: MatrixBrowserConfig | null;
  try { browser = matrixBrowserConfig(env, { nativeClientId: nativeClientId!, introspectionClientId: introspectionClientId!, operatorClientId: operatorClientId! }); }
  catch { throw new MatrixAuthorityError(503); }
  const audiences = optionalAudienceClients(env, [nativeClientId!, introspectionClientId!, operatorClientId!]);
  return { issuer: issuer!, nativeClientId: nativeClientId!, introspectionClientId: introspectionClientId!,
    introspectionClientSecret: introspectionClientSecret!, operatorClientId: operatorClientId!, operatorClientSecret: operatorClientSecret!,
    ...(profileBaseUrl ? {profileBaseUrl}:{}), adminBaseUrl: adminBaseUrl!, ...(clientId && clientSecret ? { adminAccess: { clientId, clientSecret } } : {}),
    ...(roomVerifierAccessToken ? { roomVerifierAccessToken } : {}),
    ...(accountDeletionSynapseAdminToken ? { accountDeletionSynapseAdminToken } : {}),
    ...(browser ? { browser } : {}), ...audiences,
    ...(env.ATUM_MATRIX_IOS_BINDING_ENABLED === "true" ? { matrixBindingEnabled: true } : {}) };
}

/** The domain clients whose tokens the native routes admit: the Mac's, and the iPhone's
 * while it is configured (atum.mobile-native-api/1 §6). Every other client is refused. */
export function nativeDomainClients(config: Pick<MatrixAuthorityConfig, "nativeClientId" | "iosDomainClientId">): ReadonlySet<string> {
  return new Set(config.iosDomainClientId ? [config.nativeClientId, config.iosDomainClientId] : [config.nativeClientId]);
}

export function nativeDomainAdmission(config: Pick<MatrixAuthorityConfig,
  "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId" | "macCombinedClientId">) {
  const combinedIds = [config.iosCombinedClientId, config.macCombinedClientId]
    .filter((id): id is string => id !== undefined);
  return {
    issuer: config.issuer,
    clientIds: nativeDomainClients(config),
    ...(combinedIds.length > 0 ? { combinedClientIds: new Set<string>(combinedIds) } : {}),
  };
}

export function browserDomainAdmission(
  issuer: string,
  browser: Pick<MatrixBrowserConfig, "clientId" | "combinedClientId">,
  browserCombinedClientId?: string,
) {
  const combinedId = browser.combinedClientId ?? browserCombinedClientId;
  return {
    issuer,
    clientIds: new Set<string>([browser.clientId]),
    ...(combinedId ? { combinedClientIds: new Set<string>([combinedId]) } : {}),
  };
}

export function introspectedIdentity(result: any, admission: {
  issuer: string; clientIds: ReadonlySet<string>; combinedClientIds?: ReadonlySet<string>; combinedClientId?: string;
}, now = Date.now()): {
  issuer: string; subject: string; clientId: string; combinedProof?: ReturnType<typeof matrixBindingProof>;
} {
  const combined = typeof result?.client_id === "string" && (
    admission.combinedClientIds?.has(result.client_id) === true
    || (admission.combinedClientId !== undefined && result.client_id === admission.combinedClientId)
  );
  if (result?.active !== true || typeof result.client_id !== "string" ||
      (!combined && (!admission.clientIds.has(result.client_id) || result.scope !== "openid")) ||
      result.token_type !== "access_token" ||
      typeof result.sub !== "string" || !result.sub || result.sub.length > 1024 ||
      !Number.isFinite(result.exp) || result.exp <= now / 1000 || !Number.isFinite(result.nbf) || result.nbf > now / 1000 + 5 ||
      (result.iss !== undefined && result.iss !== admission.issuer)) throw new MatrixAuthorityError(401);
  const identity = { issuer: admission.issuer, subject: result.sub, clientId: result.client_id };
  return combined ? { ...identity, combinedProof: matrixBindingProof(result, identity, identity.clientId, true, now) } : identity;
}

export function introspectedRequestIdentity(
  result: unknown,
  admission: Parameters<typeof introspectedIdentity>[1],
  token: string,
  matrixAuthorization: string | null,
  now = Date.now(),
) {
  const identity = introspectedIdentity(result, admission, now);
  if (identity.combinedProof && matrixAuthorization !== null && matrixAuthorization !== `Bearer ${token}`)
    throw new MatrixAuthorityError(401);
  return identity;
}

export interface VerifiedMatrixBinding {
  readonly issuer: string;
  readonly subject: string;
  readonly clientId: string;
  readonly deviceId: string;
  readonly expiresAt: number;
  readonly notBefore: number;
  readonly scopeFamily: "matrix";
}

/**
 * Reusable native iPhone Matrix device-binding verifier shared by
 * `POST /api/matrix/v1/auth/matrix-binding`.
 * Enforces origin/cookie/principal-header refusal, dual-bearer presence when required,
 * MAS token introspection, same-subject binding, and single logical device proof.
 */
export async function verifyMatrixBindingRequest(
  request: Request,
  config: Pick<MatrixAuthorityConfig, "issuer" | "nativeClientId" | "iosDomainClientId" | "iosMatrixClientId" | "iosCombinedClientId" | "macCombinedClientId">,
  mas: Pick<MasAuthority, "introspect">,
  options: {
    now?: number;
    beforeMatrixIntrospection?: () => Promise<void>;
  } = {},
): Promise<VerifiedMatrixBinding> {
  if (request.headers.has("origin") || request.headers.has("cookie") || request.headers.has("x-atum-principal")) {
    throw new MatrixAuthorityError(403);
  }
  const token = /^Bearer ([^\s]+)$/.exec(request.headers.get("authorization") ?? "")?.[1];
  if (!token || token.length > 16384) throw new MatrixAuthorityError(401);
  const matrixAuthorization = request.headers.get("x-atum-matrix-authorization");
  if (!config.iosCombinedClientId && !config.macCombinedClientId && (!config.iosDomainClientId || !config.iosMatrixClientId)) {
    throw unavailable("not_configured");
  }
  const identity = introspectedRequestIdentity(
    await mas.introspect(token),
    nativeDomainAdmission(config),
    token,
    matrixAuthorization,
    options.now,
  );
  const legacyMatrixClientId = config.iosMatrixClientId;
  if (!identity.combinedProof && (!legacyMatrixClientId || identity.clientId !== config.iosDomainClientId)) {
    throw new MatrixAuthorityError(401);
  }
  if (options.beforeMatrixIntrospection) {
    await options.beforeMatrixIntrospection();
  }
  if (identity.combinedProof) {
    return identity.combinedProof;
  }
  const matrixToken = /^Bearer ([^\s]+)$/.exec(matrixAuthorization ?? "")?.[1];
  if (!matrixToken || matrixToken.length > 16384) throw new MatrixAuthorityError(401);
  return matrixBindingProof(
    await mas.introspect(matrixToken),
    identity,
    legacyMatrixClientId!,
    false,
    options.now,
  );
}

export interface MasAuthority {
  introspect(token: string): Promise<unknown>;
  endDeviceSession?(binding: { masUser: string; deviceId: string; currentDeviceId: string }): Promise<void>;
  session(action: "create" | "rotate" | "revoke", binding: any): Promise<unknown>;
  /** Exact terminal-state read for an operator-reviewed personal session. */
  personalSessionStatus?(sessionId: string): Promise<"active" | "revoked">;
  /** Fresh operator read for one canonical participant, never a user-status cache. */
  userStatus(binding: { issuer: string; masUser: string;
  }): Promise<"active" | "locked" | "deactivated">;
  fenceAccount?(issuer: string, masUser: string): Promise<void>;
  /** Verified Google subject or account email, returned only as an opaque HMAC. */
  allowanceIdentity?(binding: { issuer: string; masUser: string }): Promise<AllowanceIdentity>;
  /** Authenticated native Matrix profile read. null means a successful profile with no name. */
  userProfile?(matrixUser: string): Promise<{ displayName: string | null }>;
  /** Updates a bound Matrix agent's displayname and avatar_url via an ephemeral MAS personal session
   * and standard Matrix Client-Server API (`PUT /_matrix/client/v3/profile/{userId}/...`). */
  updateAgentProfile?(binding: {
    issuer: string;
    masUser: string;
    matrixUser: string;
    displayName: string;
    avatarMxc: string | null;
  }): Promise<void>;
  /** Exact MAS user + site resource, used only by hosted assignment composition. */
  userMatrixId?(binding: {issuer:string; masUser:string}): Promise<string>;
  /** Complete exact-email resolution. Directory privacy is deliberately not consulted. */
  emailByAddress?(email: string): Promise<
    | { state: "absent" }
    | { state: "unverified" }
    | { state: "verified"; email: string; masUser: string; matrixUser: string; proof: MasVerifiedEmailProof }>;
  /** Every ownership-proven email on the authenticated MAS account, or an explicit fail-closed state. */
  verifiedEmails?(binding: { issuer: string; masUser: string }): Promise<
    | { state: "unverified" }
    | { state: "verified"; facts: Array<{ email: string; proof: MasVerifiedEmailProof }> }>;
  /** Exact verified-email lookup. MAS owns email truth; callers never receive the email or MAS id. */
  userByEmail?(email: string): Promise<{ matrixUser: string } | null>;
  /** The Synapse-backed discovery preference for a MAS-resolved local Matrix user. */
  userDiscoveryEnabled?(matrixUser: string): Promise<boolean>;
  /** Global Matrix user account data read via Synapse admin API (verifier bearer). */
  synapseUserAccountData?(matrixUser: string): Promise<Record<string, unknown>>;
  /** Live homeserver media upload limit (`m.upload.size`) read via authenticated media config. */
  synapseMediaConfig?(): Promise<{ uploadSize: number }>;
  /** Trusted operator inventory of a dedicated actor, before the first device exists. */
  personalActorSessions?(masUser: string): Promise<Array<{ id: string; humanName: string; scope: string }>>;
  /** Complete bounded enumeration for reconciling a lost app-bot session create. */
  personalSessions?(binding: { masUser: string; deviceId: string }): Promise<Array<{ id: string; humanName: string; scope: string }>>;
  /** The rooms a local Matrix user has joined, from Synapse's admin joined-rooms read on the same
   * verifier bearer. An unknown user has none. Only the alias contacts read uses it, and only to
   * intersect two people's lists; room IDs are never returned to a client. */
  synapseJoinedRooms?(matrixUser: string): Promise<string[]>;
  /** One bounded GET to the Synapse room-state admin endpoint, authenticated
   * by the dedicated pre-provisioned verifier bearer. */
  synapseRoomState?(roomId: string): Promise<unknown | null>;
  /** One bounded GET to the Synapse event-context admin endpoint (the exact
   * event plus its surrounding state), on the same verifier bearer. */
  synapseFirstOwnerEvent?(room: string, boundary: number, owner: string): Promise<string | null>;
  synapseRoomPosition?(roomId: string): Promise<unknown>;
  synapseRoomEvent?(roomId: string, eventId: string): Promise<unknown | null>;
  /** Read-only credential canary over the same endpoint and bearer. Only the
   * closed credential-refusal distinction is exposed to the maintenance job. */
  synapseRoomCanary?(roomId: string): Promise<"ok" | "room_not_found" | "credential_refused">;
  /** Shell-owned plain two-member owner DM; deterministic alias recovers lost creates. */
  ownerDirectRoom?(binding: { owner: DomainIdentity; agent: string; token: string; deviceId: string }): Promise<string>;
  guestIntroDelivery?(binding: {
    agentPrincipal: string;
    agentMasUser: string;
    agentMxid: string;
    guestMxid: string;
    existingRoom: string | null;
    messageBody: string;
    beforeSend: (room: string) => Promise<{ room: string; introEvent?: string | null }>;
  }): Promise<{ room: string; introEventId: string }>;
  peerBotRoomCreate?(binding: {
    agentPrincipal: string;
    initiatorMasUser: string;
    initiatorAgentMxid: string;
    initiatorMxid: string;
    peerMxid: string;
    peerAgentMxid?: string | null;
    beforeBind: (room: string) => Promise<unknown>;
  }): Promise<{ room: string; bound: unknown }>;
  peerBotEnsureInitiatorInvited?(binding: {
    agentPrincipal: string;
    room: string;
    initiatorMasUser: string;
    initiatorMxid: string;
  }): Promise<void>;
  peerBotRoomAccept?(binding: {
    room: string;
    initiatorAgentMasUser: string;
    initiatorAgentMxid: string;
    initiatorMxid: string;
    peerAgentPrincipal: string;
    peerAgentMasUser: string;
    peerAgentMxid: string;
    peerMxid: string;
  }): Promise<void>;
  peerBotRoomLeave?(binding: {
    room: string;
    agentPrincipal: string;
    agentMasUser: string;
  }): Promise<void>;
  strangerRoomStart?(binding: {
    agentPrincipal: string;
    agentMasUser: string;
    agentMxid: string;
    callerMxid: string;
    callerDisplayName: string;
    ownerDisplayName: string;
    ownerRoom: string | null;
    existingRoom: string | null;
    publicGreeting: string | null;
    introNote: string | null;
    beforeBind?: (room: string) => Promise<{
      room: string;
      state: string;
      sessionId: string | null;
      created: boolean;
      bindAs?: "contact" | "friend" | "stranger";
    }>;
  }): Promise<{ room: string; greetingEventId: string | null; ownerNoticeEventId: string | null }>;
  strangerRoomRevoke?(binding: {
    agentPrincipal: string;
    agentMasUser: string;
    room: string;
    visitorMxid: string;
  }): Promise<{ revokedMatrix: boolean }>;
  /** Creates the reserved passwordless agent user, or finds it after an interrupted create. */
  agentUser(username: string, displayName?: string): Promise<{ id: string; matrixUser: string }>;
  /** Owner console only (/admin/people): one bounded GET of a MAS admin read resource — users,
   * user emails, upstream links and providers, and sessions. Never a write, never another route. */
  adminRead?(route: string): Promise<unknown>;
}

/** The exact MAS admin reads the owner console may make: a list with an encoded query, or one user. */
export const MAS_ADMIN_READ_ROUTE =
  /^\/api\/admin\/v1\/(?:(?:users|user-emails|upstream-oauth-links|upstream-oauth-providers|user-sessions|oauth2-sessions|compat-sessions)\?[A-Za-z0-9%=&._~-]{1,600}|users\/[0-9A-HJKMNP-TV-Z]{26})$/u;

const masTimestamp = (value: unknown) => value === null ||
  (typeof value === "string" && value.length <= 64
  && /^\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d{1,9})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/.test(value)
  && Number.isFinite(Date.parse(value))
  && new Date(`${value.slice(0, 10)}T00:00:00Z`).toISOString().slice(0, 10) === value.slice(0, 10));

// Use maintained OIDC for discovery, confidential-client authentication and
// introspection. Pin issuer and forbid redirects even for administrative writes.
export interface MasAuthorityOptions {
  /** Pause before the single repeat of a MAS call (default 150 ms). */
  readRetryDelayMs?: number;
  /** Per-attempt limit of an idempotent call (default 2 s) and the whole-operation budget (default 7 s);
   * see mas-transport.ts for the arithmetic. Constants, not environment: these are for tests. */
  attemptTimeoutMs?: number;
  operationBudgetMs?: number;
  /** The two transports, for tests: ordinary pooled calls, and the repeat on a connection of its own. */
  pooledFetch?: MasFetch;
  freshFetch?: MasFetch;
  /** Synapse Admin API transport for tests; production uses global fetch. */
  synapseFetch?: typeof fetch;
  /**
   * Narrow provenance seam for MAS 1.24, whose user-email list has no verified
   * field. Production leaves this unset until operator additions are proven to
   * carry ownership verification. Tests and a future audited adapter may assert
   * one closed proof for an exact resource; null is fail-closed.
   */
  verifiedEmailProof?: (resource: Readonly<{ id: string; masUser: string; email: string; createdAt: string }>) => MasVerifiedEmailProof | null;
  /** Dedicated Shell+Synapse HMAC secret for zero-latency stranger room broker proofs (never given to assistants). */
  strangerBrokerSecret?: string;
  /** Clock for bounded metadata caches (defaults to Date.now); tests inject a deterministic clock. */
  now?: () => number;
  /** Bounded TTL for validated MAS /api/admin/v1/site-config server_name metadata (default 5 minutes). */
  siteConfigCacheTtlMs?: number;
  report?: MatrixDiagnostics;
}
/** Bounded TTL for static MAS `/api/admin/v1/site-config` `server_name` metadata (5 minutes). */
export const MAS_SITE_CONFIG_CACHE_TTL_MS = 5 * 60_000;
const MAS_SERVER_NAME = /^[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u;
const MAS_ULID = /^[0-9A-HJKMNP-TV-Z]{26}$/u;
const MAS_USER_ID = /^[0-9A-Za-z]{1,64}$/u;
const MAS_USERNAME = /^[a-z0-9._=\/-]{1,255}$/u;
const MATRIX_EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/u;
const FULL_MXID_RE = /^@[a-z0-9._=\/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u;
const MXID_NO_COMMA = /^@[^\s,]{1,255}:[^\s,]{1,255}$/;
const AGENT_MXID_NO_COMMA = /^@agent-[0-9a-f]{20}:[^\s,]{1,255}$/;
const ROOM_NO_COMMA = /^![^\s,]{1,255}:[^\s,]{1,255}$/;
const ROOM_ID_BASIC = /^![^\s]+:[^\s]+$/;
const EVENT_ID_SHORT = /^\$[^\s]{1,255}$/;

export type MasVerifiedEmailProof = "password_registration" | "upstream_verified_claim" | "privileged_verified_assertion";
/** A slot for one shared in-flight promise (a discovery, an operator grant). */
interface Shared<T> { pending?: Promise<T> | undefined }
export function masAuthority(config: MatrixAuthorityConfig, options: MasAuthorityOptions = {}): MasAuthority {
  const timings = { attemptTimeoutMs: options.attemptTimeoutMs ?? DEFAULT_MAS_TIMINGS.attemptTimeoutMs,
    retryDelayMs: options.readRetryDelayMs ?? DEFAULT_MAS_TIMINGS.retryDelayMs,
    operationBudgetMs: options.operationBudgetMs ?? DEFAULT_MAS_TIMINGS.operationBudgetMs };
  const report = options.report ?? consoleDiagnostics;
  const now = options.now ?? (() => Date.now());
  const siteConfigCacheTtlMs = options.siteConfigCacheTtlMs ?? MAS_SITE_CONFIG_CACHE_TTL_MS;
  const synapseFetch = options.synapseFetch ?? fetch;
  const resolveBrokerSecret = () => resolveStrangerBrokerSecret(options.strangerBrokerSecret);
  const matrixClientBase = config.profileBaseUrl ?? config.adminBaseUrl;
  const adminAccessHeaders: Record<string, string> = config.adminAccess
    ? { "CF-Access-Client-Id": config.adminAccess.clientId, "CF-Access-Client-Secret": config.adminAccess.clientSecret }
    : {};
  const matrixClientAccess: Record<string, string> =
    config.adminAccess && new URL(matrixClientBase).origin === new URL(config.adminBaseUrl).origin ? adminAccessHeaders : {};
  const phaseFetch = masTransport({ timings,
    ...(options.pooledFetch ? { pooled: options.pooledFetch } : {}), ...(options.freshFetch ? { fresh: options.freshFetch } : {}),
    recovered: (failure) => { try { report("atum_mas_retry", { phase: failure.phase, kind: failure.kind }); } catch { /* diagnostics never change an outcome */ } } });
  /** One MAS operation under the shared time budget; a 503 mas_unavailable leaving it names the failed phase. */
  const operation = <T>(fn: () => Promise<T>) => masOperation(timings.operationBudgetMs, fn);
  /** A failure the transport did not see (an HTTP answer, a body that would not parse) still names its phase. */
  const noteFailure = (phase: "discovery" | "token" | "introspect", error: unknown) => {
    if (!masHasFailure()) recordMasFailure(phase, failureKindOf(error));
  };
  const reader: Shared<oidc.Configuration> = {}, operator: Shared<oidc.Configuration> = {}, grants: Shared<string> = {};
  // Admin-resource reads remain fresh; only the confidential-client grant is cached below its expiry.
  let operatorAuthorization: { accessToken: string; reusableUntil: number } | undefined;
  const operatorCacheMaxMs = 5 * 60_000, operatorCacheSafetyMs = 10_000;
  // Bounded cache for validated static MAS `/api/admin/v1/site-config` `server_name` metadata ONLY.
  // Introspection uses in-flight single-flight coalescing only, discarded immediately on settle.
  let cachedSiteServerName: { serverName: string; expiresAt: number } | undefined;
  let pendingSiteServerName: Promise<string> | undefined;
  const inFlightIntrospections = new Map<string, Promise<unknown>>();
  const cloneIntrospectionSnapshot = (value: unknown): unknown =>
    value === null || typeof value !== "object" ? value : structuredClone(value);

  // Message boundaries, session enumeration and account fencing expose boundedJson's original error.
  const adminJson = (response: Response, limit: number, preserveJsonError = false) => {
    const body = boundedJson(response, limit);
    return preserveJsonError ? body : body.catch(() => { throw unavailable("mas_unavailable"); });
  };
  /** Shared GET transport for Synapse Admin API reads authenticated by the pre-provisioned verifier bearer. */
  const synapseAdminGet = async (
    path: string,
    maxBytes: number,
    opts: { preserveJsonError?: boolean; notFoundAsNull?: boolean; exposeCredentialRefusal?: boolean } = {},
  ): Promise<{ state: "ok"; body: any } | { state: "not_found" } | { state: "credential_refused" }> => {
    const token = config.roomVerifierAccessToken;
    if (!token) throw unavailable("not_configured");
    let response: Response;
    try {
      response = await synapseFetch(new URL(path, config.adminBaseUrl), {
        method: "GET", redirect: "error", signal: AbortSignal.timeout(8_000),
        headers: { authorization: `Bearer ${token}`, accept: "application/json", ...adminAccessHeaders },
      });
    } catch { throw unavailable("mas_unavailable"); }
    if (opts.exposeCredentialRefusal && (response.status === 401 || response.status === 403)) {
      await response.body?.cancel().catch(() => {});
      return { state: "credential_refused" };
    }
    if (opts.notFoundAsNull && response.status === 404) {
      const body = await adminJson(response, 16_384);
      if (object(body) && body.errcode === "M_NOT_FOUND") return { state: "not_found" };
      throw unavailable("mas_unavailable");
    }
    if (!response.ok) { await response.body?.cancel().catch(() => {}); throw unavailable("mas_unavailable"); }
    const body = await adminJson(response, maxBytes, opts.preserveJsonError);
    return { state: "ok", body };
  };
  const readSynapseRoomState = async (roomId: string, exposeCredentialRefusal: boolean) => {
    if (!config.roomVerifierAccessToken) throw unavailable("not_configured");
    if (!/^![!-~]+$/u.test(roomId) || roomId.length > 1_024) throw unavailable("binding_invalid");
    const res = await synapseAdminGet(`/_synapse/admin/v1/rooms/${encodeURIComponent(roomId)}/state`, 256 * 1_024,
      { notFoundAsNull: true, exposeCredentialRefusal });
    return res.state === "not_found" ? { state: "room_not_found" as const } : res;
  };
  // Starts a shared attempt, or joins the one in flight. A failed attempt is never kept.
  const sharedAttempt = <T>(slot: Shared<T>, start: () => Promise<T>, keep: boolean): Promise<T> => {
    if (slot.pending) return slot.pending;
    const pending = start();
    slot.pending = pending;
    pending.then(
      () => { if (!keep && slot.pending === pending) slot.pending = undefined; },
      () => { if (slot.pending === pending) slot.pending = undefined; },
    );
    return pending;
  };
  // A caller that JOINED a failed attempt tries once itself on a fresh connection.
  const joined = async <T>(slot: Shared<T>, start: () => Promise<T>, keep: boolean, ready?: () => T | undefined): Promise<T> => {
    const owner = slot.pending === undefined;
    try { return await sharedAttempt(slot, start, keep); }
    catch (error) { if (owner || !masCanRepeat()) { adoptMasFailure(error); throw error; } }
    masBeginRepeat();
    try { return ready?.() ?? await sharedAttempt(slot, start, keep); }
    catch (error) { adoptMasFailure(error); throw error; }
  };
  const awaitWithinBudget = async <T>(
    pending: Promise<T>,
    phase: "admin" | "introspect",
    makeTimeoutError: () => MatrixAuthorityError,
  ): Promise<T> => {
    const remainingMs = masRemainingMs();
    if (!Number.isFinite(remainingMs)) {
      try { return await pending; }
      catch (error) { adoptMasFailure(error); throw error; }
    }
    if (remainingMs <= 0) {
      recordMasFailure(phase, "timeout");
      throw tagMasFailure(makeTimeoutError());
    }
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      return await Promise.race([
        pending,
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => { recordMasFailure(phase, "timeout"); reject(tagMasFailure(makeTimeoutError())); }, remainingMs);
        }),
      ]);
    } catch (error) { adoptMasFailure(error); throw error; }
    finally { if (timer !== undefined) clearTimeout(timer); }
  };
  const libraryFetch = (phase: "discovery" | "introspect" | "token") => phaseFetch(phase) as unknown as oidc.CustomFetch;
  const discover = async (client: string, secret: string, phase: "introspect" | "token") => {
    const configuration = await oidc.discovery(new URL(config.issuer), client, secret, oidc.ClientSecretBasic(secret),
      { timeout: timings.operationBudgetMs / 1000, [oidc.customFetch]: libraryFetch("discovery") });
    configuration[oidc.customFetch] = libraryFetch(phase);
    return configuration;
  };
  const readConfig = () => joined(reader, () => discover(config.introspectionClientId, config.introspectionClientSecret, "introspect")
    .catch((error) => { noteFailure("discovery", error); throw tagMasFailure(new MasTransientError()); }), true);
  const operatorConfig = () => joined(operator, () => discover(config.operatorClientId, config.operatorClientSecret, "token")
    .catch((error) => { noteFailure("discovery", error); throw tagMasFailure(new MasTransientError()); }), true);
  const clearOperatorAuthorization = (rejected?: string) => {
    if (rejected === undefined || operatorAuthorization?.accessToken === rejected) operatorAuthorization = undefined;
  };
  const reusableAuthorization = () =>
    operatorAuthorization && Date.now() < operatorAuthorization.reusableUntil ? operatorAuthorization.accessToken : undefined;
  const operatorAccessToken = async (): Promise<string> => {
    const cached = reusableAuthorization();
    if (cached !== undefined) return cached;
    clearOperatorAuthorization();
    return joined(grants, async () => {
      let grant: Awaited<ReturnType<typeof oidc.clientCredentialsGrant>>;
      try { grant = await oidc.clientCredentialsGrant(await operatorConfig(), { scope: "urn:mas:admin" }); }
      catch (error) { noteFailure("token", error); throw tagMasFailure(error instanceof MatrixAuthorityError ? error : new MasTransientError()); }
      const accessToken = grant.access_token;
      if (typeof accessToken !== "string" || !accessToken || accessToken.length > 8192 ||
        accessToken.trim() !== accessToken || /[\r\n\0]/.test(accessToken)) throw unavailable("mas_unavailable");
      const expiresIn = grant.expires_in;
      if (typeof expiresIn === "number" && Number.isFinite(expiresIn) && expiresIn > 0) {
        const reusableUntil = Date.now() + Math.min(expiresIn * 1000, operatorCacheMaxMs) - operatorCacheSafetyMs;
        if (reusableUntil > Date.now()) operatorAuthorization = { accessToken, reusableUntil };
      }
      return accessToken;
    }, false, reusableAuthorization);
  };
  const operatorRequest = async (route: string, method: "GET" | "POST", body?: string): Promise<Response> => {
    const accessToken = await operatorAccessToken();
    // A read repeats once on a fresh connection; a write is never replayed and keeps its old limit.
    const send = phaseFetch("admin", method === "GET" ? { retry: true } : { retry: false, attemptTimeoutMs: MAS_WRITE_TIMEOUT_MS });
    let response: Response;
    try {
      response = await send(new URL(route, config.adminBaseUrl), {
        method, redirect: "error",
        headers: { Authorization: `Bearer ${accessToken}`, ...(body === undefined ? {} : { "Content-Type": "application/json" }), ...adminAccessHeaders },
        ...(body === undefined ? {} : { body }),
      });
    } catch { throw new MasTransientError(); }
    if (!response.ok) recordMasFailure("admin", `http_${response.status}`);
    if (response.status === 401 || response.status === 403) {
      clearOperatorAuthorization(accessToken);
      await response.body?.cancel();
      throw new MasTransientError();
    }
    return response;
  };
  const operatorGetJson = async (
    route: string,
    maxBytes: number,
    opts: { on404?: UnavailableReason; transientNonOk?: boolean; nonTransient?: boolean; preserveJsonError?: boolean } = {},
  ): Promise<any> => {
    const response = await operatorRequest(route, "GET");
    if (!response.ok) {
      await response.body?.cancel();
      if (opts.on404 && response.status === 404) throw unavailable(opts.on404);
      if (opts.nonTransient) throw unavailable("mas_unavailable");
      throw opts.transientNonOk || response.status >= 500 || response.status === 429 || response.status === 408
        ? new MasTransientError() : unavailable("mas_unavailable");
    }
    return adminJson(response, maxBytes, opts.preserveJsonError);
  };
  const readOnce = async <T>(read: () => Promise<T>): Promise<T> => {
    try { return await read(); }
    catch (error) {
      if (!(error instanceof MasTransientError) || masTransportRetried() || masRepeated() || !masCanRepeat()) throw error;
    }
    masBeginRepeat();
    if (timings.retryDelayMs > 0) await new Promise((resolve) => setTimeout(resolve, timings.retryDelayMs));
    return read();
  };
  type EmailResource = { id: string; masUser: string; email: string; createdAt: string };
  const parseEmailItem = (item: any, strictEmail = false): EmailResource => {
    const attrs = item?.attributes;
    if (!object(item) || item.type !== "user-email" || typeof item.id !== "string" || !MAS_ULID.test(item.id)
      || !object(attrs) || typeof attrs.user_id !== "string" || !MAS_ULID.test(attrs.user_id)
      || typeof attrs.email !== "string" || typeof attrs.created_at !== "string" || !masTimestamp(attrs.created_at))
      throw unavailable("mas_unavailable");
    const email = attrs.email.toLowerCase();
    if (strictEmail
      ? (attrs.email !== attrs.email.trim() || email.length === 0 || email.length > 254 || !MATRIX_EMAIL_RE.test(email))
      : attrs.email.length > 254)
      throw unavailable("mas_unavailable");
    return { id: item.id, masUser: attrs.user_id, email, createdAt: attrs.created_at };
  };
  const emailResources = async (filter: "email" | "user", value: string, maximum: number): Promise<EmailResource[]> => {
    const query = new URLSearchParams({ [`filter[${filter}]`]: value, "page[first]": String(maximum + 1), count: "true" });
    const body = await operatorGetJson(`/api/admin/v1/user-emails?${query}`, 64 * 1024);
    const count = body?.meta?.count;
    if (!Array.isArray(body?.data) || !object(body?.links) || body.links.next != null
      || !Number.isSafeInteger(count) || count !== body.data.length || count > maximum)
      throw unavailable("mas_unavailable");
    return body.data.map((item: any) => parseEmailItem(item));
  };
  const siteServerName = async (): Promise<string> => {
    if (cachedSiteServerName !== undefined) {
      if (now() < cachedSiteServerName.expiresAt) return cachedSiteServerName.serverName;
      cachedSiteServerName = undefined;
    }
    if (!pendingSiteServerName) {
      const fetchPromise = masFreshOperation(timings.operationBudgetMs, async () => {
        try {
          const body = await operatorGetJson("/api/admin/v1/site-config", 16_384);
          const serverName = object(body) ? body.server_name : undefined;
          if (typeof serverName !== "string" || !MAS_SERVER_NAME.test(serverName)) throw unavailable("mas_unavailable");
          if (Number.isFinite(siteConfigCacheTtlMs) && siteConfigCacheTtlMs > 0)
            cachedSiteServerName = { serverName, expiresAt: now() + siteConfigCacheTtlMs };
          return serverName;
        } catch (error) { throw tagMasFailure(error); }
      });
      pendingSiteServerName = fetchPromise;
      void fetchPromise.then(
        () => { if (pendingSiteServerName === fetchPromise) pendingSiteServerName = undefined; },
        () => { if (pendingSiteServerName === fetchPromise) pendingSiteServerName = undefined; },
      );
    }
    return awaitWithinBudget(pendingSiteServerName, "admin", () => new MasTransientError());
  };
  const readMatrixUser = async (
    masUser: string,
    opts: { nonTransient?: boolean; mismatchReason?: UnavailableReason; checkActive?: "throw" | "null" | "ignore" } = {},
  ): Promise<string | null> => {
    const [result, server] = await Promise.all([
      operatorGetJson(`/api/admin/v1/users/${masUser}`, 16_384, opts.nonTransient ? { nonTransient: true } : { transientNonOk: true }),
      siteServerName(),
    ]);
    const user = result?.data, attrs = user?.attributes, username = attrs?.username;
    if (user?.type !== "user" || user.id !== masUser) throw unavailable(opts.mismatchReason ?? "mas_unavailable");
    if (!object(attrs) || typeof username !== "string" || !MAS_USERNAME.test(username)) throw unavailable("mas_unavailable");
    if (opts.checkActive !== "ignore") {
      if (!masTimestamp(attrs.locked_at) || !masTimestamp(attrs.deactivated_at)) throw unavailable("mas_unavailable");
      if (attrs.locked_at !== null || attrs.deactivated_at !== null) {
        if (opts.checkActive === "null") return null;
        throw unavailable("mas_unavailable");
      }
    }
    return `@${username}:${server}`;
  };

  // Shared Synapse Client-Server transport and ephemeral MAS session wrapper for all agent room choreography.
  type MatrixClientRes = { status: number; headers: Headers; body: any };
  type MatrixClient = (path: string, method: string, body?: unknown, opts?: { discardBody?: boolean }) => Promise<MatrixClientRes>;
  const matrixClient = (token: string, mode: "agent" | "owner-room" = "agent"): MatrixClient => async (path, method, body, opts) => {
    const response = await synapseFetch(new URL(`/_matrix/client/v3/${path}`, matrixClientBase), {
      method,
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json", ...matrixClientAccess },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      signal: AbortSignal.timeout(8000),
      redirect: "error",
    });
    if (opts?.discardBody) {
      await response.body?.cancel();
      return { status: response.status, headers: response.headers, body: null };
    }
    // Signup requires valid JSON on success and only inspects small error bodies for invite races.
    const ownerRoom = mode === "owner-room";
    let parsed: any = null;
    try { parsed = await boundedJson(response, ownerRoom && !response.ok ? 16 * 1024 : 256 * 1024); }
    catch (error) { if (ownerRoom && response.ok) throw error; }
    return { status: response.status, headers: response.headers, body: parsed };
  };
  const withAgentMatrixSession = async <T>(
    masUser: string,
    deviceId: string,
    fn: (client: MatrixClient, openSession: (user: string, device: string) => Promise<MatrixClient>) => Promise<T>,
    mode: "agent" | "owner-room" = "agent",
  ): Promise<T> => {
    const sessions: string[] = [];
    const openSession = async (user: string, device: string) => {
      const session: any = await authority.session("create", { masUser: user, kind: "chat_view", deviceId: device });
      const sessionId = session?.data?.id, token = session?.data?.attributes?.access_token;
      if (typeof sessionId !== "string") throw unavailable("mas_unavailable");
      sessions.push(sessionId);
      if (typeof token !== "string" || !token) throw unavailable("mas_unavailable");
      return matrixClient(token, mode);
    };
    let completed = false;
    try {
      const result = await fn(await openSession(masUser, deviceId), openSession);
      completed = true;
      return result;
    } finally {
      // Revoke peer and initiator sessions concurrently under independent budgets.
      let cleanupError: unknown;
      const reversed = [...sessions].reverse();
      const settled = await Promise.allSettled(
        reversed.map((sessionId) => masFreshOperation(MAS_WRITE_TIMEOUT_MS, () => authority.session("revoke", { sessionId }))),
      );
      for (const outcome of settled) {
        if (outcome.status === "rejected") cleanupError = outcome.reason;
      }
      if (completed && cleanupError !== undefined) throw cleanupError;
    }
  };
  const assertSynapseOk = (res: MatrixClientRes, on403?: MatrixRefusalReason) => {
    if (on403 && res.status === 403) throw new MatrixAuthorityError(403, undefined, undefined, undefined, on403);
    if (res.status === 429) throw synapseRateLimitError(res.headers, res.body);
    if (res.status !== 200) throw unavailable("mas_unavailable");
  };
  const cleanupAgentRoom = async (client: MatrixClient, roomId: string, kickUsers: readonly string[]) => {
    const encoded = encodeURIComponent(roomId);
    await Promise.allSettled(
      kickUsers.map((user_id) => client(`rooms/${encoded}/kick`, "POST", { user_id }).catch(() => undefined)),
    );
    try { await client(`rooms/${encoded}/leave`, "POST", {}); } catch { /* best-effort */ }
    try { await client(`rooms/${encoded}/forget`, "POST", {}); } catch { /* best-effort */ }
  };
  const createPrivateAgentRoom = async (client: MatrixClient, payload: Record<string, unknown>): Promise<string> => {
    const created = await client("createRoom", "POST", payload);
    if (created.status === 429) throw synapseRateLimitError(created.headers, created.body);
    if (created.status !== 200 || typeof created.body?.room_id !== "string" || !ROOM_ID_BASIC.test(created.body.room_id))
      throw unavailable("mas_unavailable");
    return created.body.room_id as string;
  };
  const verifyTwoMemberAgentRoom = async (
    client: MatrixClient,
    roomId: string,
    agentMxid: string,
    peerMxid: string,
    mode: "guest" | "stranger",
  ): Promise<{ needsInvite: boolean }> => {
    const encoded = encodeURIComponent(roomId);
    const [joinRules, historyVisibility, members] = await Promise.all([
      client(`rooms/${encoded}/state/m.room.join_rules/`, "GET"),
      client(`rooms/${encoded}/state/m.room.history_visibility/`, "GET"),
      client(`rooms/${encoded}/members`, "GET"),
    ]);
    if (mode === "stranger") {
      const limited = [joinRules, historyVisibility, members].find((r) => r.status === 429);
      if (limited) throw synapseRateLimitError(limited.headers, limited.body);
    }
    if (joinRules.status === 403 || historyVisibility.status === 403 || members.status === 403)
      throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
    if (joinRules.status !== 200 || historyVisibility.status !== 200 || members.status !== 200)
      throw unavailable("mas_unavailable");
    const vis = String(historyVisibility.body?.history_visibility);
    if (joinRules.body?.join_rule !== "invite" || !["invited", "joined"].includes(vis) || !Array.isArray(members.body?.chunk))
      throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
    const byUser = new Map<string, string>();
    for (const ev of members.body.chunk) {
      if (object(ev) && ev.type === "m.room.member" && typeof ev.state_key === "string"
        && object(ev.content) && typeof ev.content.membership === "string")
        byUser.set(ev.state_key, ev.content.membership);
    }
    if (byUser.get(agentMxid) !== "join")
      throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
    const peerMembership = byUser.get(peerMxid);
    if (mode === "guest") {
      if ((peerMembership !== "join" && peerMembership !== "invite") || (peerMembership === "invite" && vis !== "invited"))
        throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
    } else if (peerMembership === "ban") {
      throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
    }
    for (const [userId, membership] of byUser.entries()) {
      if ((membership === "join" || membership === "invite" || membership === "knock")
        && userId !== agentMxid && userId !== peerMxid)
        throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
    }
    return { needsInvite: peerMembership !== "join" && peerMembership !== "invite" };
  };
  const shouldCleanupCreatedRoom = (error: unknown, bindAttempted: boolean, bindCommitted: boolean, allowFlag = false) => {
    const status = typeof error === "object" && error !== null && typeof (error as { status?: unknown }).status === "number"
      ? (error as { status: number }).status : undefined;
    const confirmed4xx = status !== undefined && status >= 400 && status < 500;
    const flagRequested = allowFlag && error instanceof MatrixAuthorityError && error.refusalDetails?.cleanupCreatedRoom === true;
    return !bindCommitted && (!bindAttempted || confirmed4xx || flagRequested);
  };

  const listActorSessions = async (masUser: string, requireComplete = false) => {
    const sessions: Array<{ id: string; humanName: string; scope: string }> = [];
    let after: string | undefined;
    for (let page = 0; page < 10; page++) {
      const query = new URLSearchParams({ "filter[actor_user]": masUser,
        "filter[status]": "active", "page[first]": "100", ...(after ? { "page[after]": after } : {}) });
      const body = await operatorGetJson(`/api/admin/v1/personal-sessions?${query}`, 256 * 1024, { nonTransient: true, preserveJsonError: true });
      if (!Array.isArray(body?.data) || body.data.length > 100) throw unavailable("mas_unavailable");
      if (requireComplete && (!object(body.links) || !(body.links.next == null ||
        (typeof body.links.next === "string" && body.links.next.length > 0)))) throw unavailable("mas_unavailable");
      for (const item of body.data) {
        const attrs = item?.attributes;
        if (item?.type !== "personal-session" || typeof item.id !== "string" || !MAS_USER_ID.test(item.id)
          || !object(attrs) || typeof attrs.human_name !== "string" || typeof attrs.scope !== "string"
          || attrs.actor_user_id !== masUser || attrs.revoked_at !== null) throw unavailable("mas_unavailable");
        sessions.push({ id: item.id, humanName: attrs.human_name, scope: attrs.scope });
      }
      if (!body.links?.next) return sessions;
      const last = body.data.at(-1)?.id;
      if (!last || last === after) throw unavailable("mas_unavailable");
      after = last;
    }
    throw unavailable("mas_unavailable");
  };
  const authority: MasAuthority = {
    introspect: (token) => operation(async () => {
      const key = `${config.issuer}\0${config.introspectionClientId}\0${createHash("sha256").update(token, "utf8").digest("hex")}`;
      let pending = inFlightIntrospections.get(key);
      if (!pending) {
        let fetchPromise: Promise<unknown> | undefined;
        fetchPromise = (async () => {
          try {
            return await masFreshOperation(timings.operationBudgetMs, async () => {
              try {
                return await readOnce(async () => {
                  try { return await oidc.tokenIntrospection(await readConfig(), token); }
                  catch (error) { noteFailure("introspect", error); throw error instanceof MasTransientError ? error : new MasTransientError(); }
                });
              } catch { throw tagMasFailure(unavailable("mas_unavailable")); }
            });
          } finally {
            if (inFlightIntrospections.get(key) === fetchPromise) inFlightIntrospections.delete(key);
          }
        })();
        fetchPromise.catch(() => undefined);
        inFlightIntrospections.set(key, fetchPromise);
        pending = fetchPromise;
      }
      try {
        return cloneIntrospectionSnapshot(await awaitWithinBudget(pending, "introspect", () => unavailable("mas_unavailable")));
      } catch (error) {
        adoptMasFailure(error);
        throw unavailable("mas_unavailable");
      }
    }),
    allowanceIdentity: (binding) => operation(async () => {
      try {
        if (binding.issuer !== config.issuer || !MAS_USER_ID.test(binding.masUser)) throw unavailable("binding_invalid");
        return await readOnce(async () => {
          const user = encodeURIComponent(binding.masUser);
          const [links, providers, emails] = await Promise.all([
            operatorGetJson(`/api/admin/v1/upstream-oauth-links?filter%5Buser%5D=${user}&page%5Bfirst%5D=100&count=false`, 32_768),
            operatorGetJson("/api/admin/v1/upstream-oauth-providers?page%5Bfirst%5D=32&count=false", 32_768),
            operatorGetJson(`/api/admin/v1/user-emails?filter%5Buser%5D=${user}&page%5Bfirst%5D=100&count=false`, 32_768),
          ]);
          try { return allowanceIdentityFromMas(binding.masUser, links, providers, emails); }
          catch { throw unavailable("binding_invalid"); }
        });
      } catch (error) { throw asUnavailable(error); }
    }),
    emailByAddress: (email) => operation(async () => {
      try {
        if (email !== email.trim().toLowerCase() || email.length > 254 || !MATRIX_EMAIL_RE.test(email))
          throw unavailable("binding_invalid");
        return await readOnce(async () => {
          const matches = await emailResources("email", email, 1);
          if (matches.length === 0) return { state: "absent" as const };
          const resource = matches[0]!;
          if (resource.email !== email) throw unavailable("mas_unavailable");
          const matrixUser = (await readMatrixUser(resource.masUser, { checkActive: "throw" }))!;
          const proof = options.verifiedEmailProof?.(resource) ?? null;
          return proof === null ? { state: "unverified" as const }
            : { state: "verified" as const, email, masUser: resource.masUser, matrixUser, proof };
        });
      } catch (error) { throw asUnavailable(error); }
    }),
    verifiedEmails: (binding) => operation(async () => {
      try {
        if (binding.issuer !== config.issuer || !MAS_ULID.test(binding.masUser)) throw unavailable("binding_invalid");
        return await readOnce(async () => {
          await readMatrixUser(binding.masUser, { checkActive: "throw" });
          const resources = await emailResources("user", binding.masUser, 8);
          const facts: Array<{ email: string; proof: MasVerifiedEmailProof }> = [];
          for (const resource of resources) {
            if (resource.masUser !== binding.masUser) throw unavailable("mas_unavailable");
            const proof = options.verifiedEmailProof?.(resource) ?? null;
            if (proof === null) return { state: "unverified" as const };
            facts.push({ email: resource.email, proof });
          }
          return { state: "verified" as const, facts };
        });
      } catch (error) { throw asUnavailable(error); }
    }),
    adminRead: (route) => operation(async () => {
      try {
        if (!MAS_ADMIN_READ_ROUTE.test(route)) throw unavailable("binding_invalid");
        return await readOnce(() => operatorGetJson(route, 512 * 1024));
      } catch (error) { throw asUnavailable(error); }
    }),
    userByEmail: (email) => operation(async () => {
      try {
        if (email !== email.trim().toLowerCase() || email.length > 254 || !MATRIX_EMAIL_RE.test(email))
          throw unavailable("binding_invalid");
        return await readOnce(async () => {
          const query = new URLSearchParams({ "filter[email]": email, "page[first]": "2", count: "false" });
          const listed = await operatorGetJson(`/api/admin/v1/user-emails?${query}`, 32 * 1024, { transientNonOk: true });
          if (!object(listed) || !Array.isArray(listed.data) || listed.data.length > 2) throw unavailable("mas_unavailable");
          const parsed = listed.data.map((item: any) => parseEmailItem(item, true));
          const matches = parsed.filter((item: EmailResource) => item.email === email);
          if (matches.length !== 1) return null;
          const matrixUser = await readMatrixUser(matches[0]!.masUser, { checkActive: "null" });
          return matrixUser === null ? null : { matrixUser };
        });
      } catch (error) { throw asUnavailable(error); }
    }),
    userDiscoveryEnabled: (matrixUser) => operation(async () => {
      const global = await authority.synapseUserAccountData!(matrixUser);
      const value = global["io.atum.profile.discovery"];
      return !(object(value) && value.enabled === false);
    }),
    synapseUserAccountData: (matrixUser) => operation(async () => {
      if (!config.roomVerifierAccessToken) throw unavailable("not_configured");
      if (!FULL_MXID_RE.test(matrixUser)) throw unavailable("binding_invalid");
      const res = await synapseAdminGet(`/_synapse/admin/v1/users/${encodeURIComponent(matrixUser)}/accountdata`, 256 * 1024);
      const global = res.state === "ok" ? res.body?.account_data?.global : undefined;
      if (!object(global)) throw unavailable("mas_unavailable");
      return global as Record<string, unknown>;
    }),
    synapseMediaConfig: () => operation(async () => {
      const token = config.roomVerifierAccessToken;
      if (!token) throw unavailable("not_configured");
      const readConfigAt = (path: string) => synapseFetch(new URL(path, matrixClientBase), {
        method: "GET", redirect: "error", signal: AbortSignal.timeout(8_000),
        headers: { authorization: `Bearer ${token}`, accept: "application/json", ...matrixClientAccess },
      });
      let response: Response;
      try {
        response = await readConfigAt("/_matrix/client/v1/media/config");
        if (response.status === 404) { await response.body?.cancel().catch(() => {}); response = await readConfigAt("/_matrix/media/v3/config"); }
      } catch { throw unavailable("mas_unavailable"); }
      if (!response.ok) { await response.body?.cancel().catch(() => {}); throw unavailable("mas_unavailable"); }
      const body = await boundedJson(response, 16_384).catch(() => { throw unavailable("mas_unavailable"); });
      const uploadSize = body?.["m.upload.size"];
      if (typeof uploadSize !== "number" || !Number.isSafeInteger(uploadSize) || uploadSize < 1) throw unavailable("mas_unavailable");
      return { uploadSize };
    }),
    synapseJoinedRooms: (matrixUser) => operation(async () => {
      if (!config.roomVerifierAccessToken) throw unavailable("not_configured");
      if (!FULL_MXID_RE.test(matrixUser)) throw unavailable("binding_invalid");
      const res = await synapseAdminGet(`/_synapse/admin/v1/users/${encodeURIComponent(matrixUser)}/joined_rooms`, 1024 * 1024, { notFoundAsNull: true });
      if (res.state === "not_found") return [];
      const joined = res.state === "ok" ? res.body?.joined_rooms : undefined;
      if (!Array.isArray(joined) || joined.length > 20_000 || !joined.every(room => typeof room === "string" && room.length <= 1_024))
        throw unavailable("mas_unavailable");
      return joined as string[];
    }),
    userProfile: (matrixUser) => operation(async () => {
      if (!config.roomVerifierAccessToken || !/^@[^\s:]+:[^\s]+$/.test(matrixUser)) throw unavailable("not_configured");
      const response = await synapseFetch(new URL(`/_matrix/client/v3/profile/${encodeURIComponent(matrixUser)}`, matrixClientBase), {
        method: "GET", redirect: "error", signal: AbortSignal.timeout(750),
        headers: { authorization: `Bearer ${config.roomVerifierAccessToken}`, accept: "application/json", ...matrixClientAccess },
      });
      const body = await boundedJson(response, 64 * 1024);
      if (response.status === 404 && body?.errcode === "M_NOT_FOUND") return { displayName: null };
      if (!response.ok) throw unavailable("mas_unavailable");
      if (!object(body) || !(body.displayname === undefined || body.displayname === null || typeof body.displayname === "string")
        || (typeof body.displayname === "string" && body.displayname.length > 256)) throw unavailable("mas_unavailable");
      return { displayName: (body.displayname ?? null) as string | null };
    }),
    userMatrixId: (binding) => operation(async () => {
      try {
        if (binding.issuer !== config.issuer || !MAS_USER_ID.test(binding.masUser)) throw unavailable("binding_invalid");
        return (await readMatrixUser(binding.masUser, { nonTransient: true, mismatchReason: "binding_invalid", checkActive: "ignore" }))!;
      } catch (error) { throw asUnavailable(error); }
    }),
    userStatus: (binding) => operation(async () => {
      try {
        if (binding.issuer !== config.issuer || !MAS_USER_ID.test(binding.masUser)) throw unavailable("binding_invalid");
        return await readOnce(async () => {
          const body = await operatorGetJson(`/api/admin/v1/users/${binding.masUser}`, 16_384, { on404: "binding_invalid" });
          const user = body?.data, attrs = user?.attributes;
          if (user?.type !== "user" || user.id !== binding.masUser) throw unavailable("binding_invalid");
          if (!object(attrs) || !masTimestamp(attrs.locked_at) || !masTimestamp(attrs.deactivated_at)) throw unavailable("mas_unavailable");
          return attrs.deactivated_at !== null ? "deactivated" : attrs.locked_at !== null ? "locked" : "active";
        });
      } catch (error) { throw asUnavailable(error); }
    }),
    fenceAccount: (issuer, masUser) => operation(async () => {
      const token = config.accountDeletionSynapseAdminToken;
      if (!token || token.length > 8192 || /\s|\0/u.test(token)) throw unavailable("not_configured");
      if (issuer !== config.issuer || !/^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(masUser)) throw unavailable("binding_invalid");
      const response = await operatorRequest(`/api/admin/v1/users/${masUser}/lock`, "POST");
      if (!response.ok) { await response.body?.cancel(); throw unavailable("mas_unavailable"); }
      const { data } = await boundedJson(response, 16384);
      const lockedAt = data?.attributes?.locked_at, username = data?.attributes?.username;
      if (data?.type !== "user" || data.id !== masUser || lockedAt === null || !masTimestamp(lockedAt)
        || typeof username !== "string" || !/^[a-z0-9._=-]{1,255}$/u.test(username))
        throw unavailable("mas_unavailable");
      const suspend = async () => {
        // Account-deletion fencing intentionally reads site-config live rather than from the read-path cache.
        const server = (await operatorGetJson("/api/admin/v1/site-config", 16384, { nonTransient: true, preserveJsonError: true }))?.server_name;
        if (typeof server !== "string" || !MAS_SERVER_NAME.test(server)) throw unavailable("mas_unavailable");
        const userId = `@${username}:${server}`;
        const result = await synapseFetch(new URL(`/_synapse/admin/v1/suspend/${encodeURIComponent(userId)}`, config.adminBaseUrl), {
          method: "PUT", redirect: "error", signal: AbortSignal.timeout(8_000),
          headers: { authorization: `Bearer ${token}`, "content-type": "application/json", ...adminAccessHeaders },
          body: JSON.stringify({ suspend: true }),
        });
        if (!result.ok) { await result.body?.cancel(); throw unavailable("mas_unavailable"); }
        if ((await boundedJson(result, 16384))?.[`user_${userId}_suspended`] !== true) throw unavailable("mas_unavailable");
      };
      const results = await Promise.allSettled([suspend(), finishMasSessions({ request: operatorRequest, json: boundedJson }, masUser)]);
      for (const result of results) if (result.status === "rejected") throw result.reason;
    }),
    session: (action, binding) => operation(async () => {
      try {
        if (action !== "create" && (typeof binding.sessionId !== "string" || !/^[A-Za-z0-9]+$/.test(binding.sessionId)))
          throw unavailable("binding_invalid");
        const route = action === "create" ? "/api/admin/v1/personal-sessions" :
          `/api/admin/v1/personal-sessions/${binding.sessionId}/${action === "rotate" ? "regenerate" : "revoke"}`;
        const response = await operatorRequest(route, "POST", action === "create" ? JSON.stringify({ actor_user_id: binding.masUser,
            human_name: binding.kind === "app_bot"
              ? `Atum app bot ${binding.slug} g${binding.deviceGeneration} op ${binding.operationId}`
              : binding.kind === "owner_reader" ? `Atum companion ${binding.executorId}`
              : binding.kind === "chat_view" ? `Atum chat view ${binding.deviceId}` : `Atum Matrix executor ${binding.executorId}`, expires_in: binding.kind === "hermes" ? 86400 : 3600,
            scope: `urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:${binding.deviceId}` }) :
          action === "rotate" ? JSON.stringify({ expires_in: 3600 }) : undefined);
        if (action === "revoke" && response.status === 409) {
          await response.body?.cancel();
          const session = (await operatorGetJson(`/api/admin/v1/personal-sessions/${binding.sessionId}`, 16384, { nonTransient: true }))?.data;
          if (session?.type !== "personal-session" || session.id !== binding.sessionId || !object(session.attributes)
            || typeof session.attributes.revoked_at !== "string" || !masTimestamp(session.attributes.revoked_at))
            throw unavailable("mas_unavailable");
          return null;
        }
        if (!response.ok) { await response.body?.cancel(); throw unavailable("mas_unavailable"); }
        if (action === "revoke") { await response.body?.cancel(); return null; }
        return await boundedJson(response, 16384);
      } catch (error) { throw asUnavailable(error); }
    }),
    personalSessionStatus: (sessionId) => operation(async () => {
      try {
        if (!/^[A-Za-z0-9]{1,255}$/u.test(sessionId)) throw unavailable("binding_invalid");
        return await readOnce(async () => {
          const body = await operatorGetJson(`/api/admin/v1/personal-sessions/${sessionId}`, 16_384, { on404: "binding_invalid" });
          const session = body?.data, attrs = session?.attributes;
          if (session?.type !== "personal-session" || session.id !== sessionId || !object(attrs) || !masTimestamp(attrs.revoked_at))
            throw unavailable("mas_unavailable");
          return attrs.revoked_at === null ? "active" : "revoked";
        });
      } catch (error) { throw asUnavailable(error); }
    }),
    endDeviceSession: (binding) => operation(async () => {
      try { await finishOwnDeviceSessions({ request: operatorRequest, json: boundedJson }, binding); }
      catch (error) { throw asUnavailable(error); }
    }),
    personalActorSessions: (masUser) => operation(async () => {
      if (!MAS_USER_ID.test(masUser)) throw unavailable("binding_invalid");
      return listActorSessions(masUser, true);
    }),
    personalSessions: (binding) => operation(async () => {
      if (!MAS_USER_ID.test(binding.masUser) || !/^(?:ATUM_APP_BOT_[A-Z]+_[1-9][0-9]*|ATUM_HERMES_[a-f0-9]{32})$/u.test(binding.deviceId))
        throw unavailable("binding_invalid");
      return listActorSessions(binding.masUser);
    }),
    synapseRoomState: (roomId) => operation(async () => {
      const result = await readSynapseRoomState(roomId, false);
      if (result.state === "room_not_found") return null;
      if (result.state === "credential_refused") throw unavailable("mas_unavailable");
      return result.body;
    }),
    synapseRoomEvent: (roomId, eventId) => operation(async () => {
      if (!config.roomVerifierAccessToken) throw unavailable("not_configured");
      if (!/^![!-~]+$/u.test(roomId) || roomId.length > 1_024 || !/^\$[!-~]+$/u.test(eventId) || eventId.length > 1_024)
        throw unavailable("binding_invalid");
      const res = await synapseAdminGet(
        `/_synapse/admin/v1/rooms/${encodeURIComponent(roomId)}/context/${encodeURIComponent(eventId)}?limit=0`,
        512 * 1_024, { notFoundAsNull: true });
      return res.state === "ok" ? res.body : null;
    }),
    synapseFirstOwnerEvent: (roomId, boundary, owner) => operation(async () => {
      if (!config.roomVerifierAccessToken || !/^![!-9;-~]+:[!-~]+$/u.test(roomId)
        || roomId.length > 1024 || !Number.isSafeInteger(boundary) || boundary < 0) throw unavailable("binding_invalid");
      const res = await synapseAdminGet(
        `/_synapse/admin/v1/rooms/${encodeURIComponent(roomId)}/messages?dir=f&from=s${boundary}&limit=1000`,
        2 * 1024 * 1024, { preserveJsonError: true });
      if (res.state !== "ok" || !object(res.body) || !Array.isArray(res.body.chunk)) throw unavailable("mas_unavailable");
      const first = res.body.chunk.find((e: any) => e.sender === owner && e.type === "m.room.message");
      return typeof first?.event_id === "string" ? first.event_id : null;
    }),
    synapseRoomPosition: (roomId) => operation(async () => {
      if (!config.roomVerifierAccessToken || !/^![!-9;-~]+:[!-~]+$/u.test(roomId) || roomId.length > 1024)
        throw unavailable("binding_invalid");
      const res = await synapseAdminGet(
        `/_synapse/admin/v1/rooms/${encodeURIComponent(roomId)}/messages?dir=b&limit=1`,
        512 * 1024, { preserveJsonError: true });
      if (res.state !== "ok" || !object(res.body)) throw unavailable("mas_unavailable");
      return res.body.start;
    }),
    synapseRoomCanary: (roomId) => operation(async () => (await readSynapseRoomState(roomId, true)).state),
    ownerDirectRoom: (binding) => operation(async () => {
      const ownerId = await authority.userMatrixId!({ issuer: binding.owner.issuer, masUser: binding.owner.subject });
      const aliasLocal = `atum-owner-${binding.owner.principal}-${binding.deviceId.toLowerCase()}`;
      const alias = `#${aliasLocal}:${binding.agent.split(":").slice(1).join(":")}`;
      const agentClient = matrixClient(binding.token, "owner-room");
      let found = await agentClient(`directory/room/${encodeURIComponent(alias)}`, "GET");
      if (found.status === 404) {
        found = await agentClient("createRoom", "POST", { room_alias_name: aliasLocal,
          visibility: "private", preset: "private_chat", is_direct: true, invite: [ownerId],
          initial_state: [{ type: "m.room.history_visibility", state_key: "", content: { history_visibility: "joined" } }],
          power_level_content_override: { users: { [binding.agent]: 100, [ownerId]: 0 }, invite: 100, events_default: 0, state_default: 100 },
        });
        if (found.status === 400 || found.status === 409) found = await agentClient(`directory/room/${encodeURIComponent(alias)}`, "GET");
      }
      const room = found.status === 200 ? found.body?.room_id : undefined;
      if (typeof room !== "string" || !ROOM_ID_BASIC.test(room)) throw unavailable("mas_unavailable");
      const encodedRoom = encodeURIComponent(room);
      if ((await agentClient(`rooms/${encodedRoom}/state/m.room.encryption/`, "GET")).status !== 404) throw unavailable("binding_invalid");
      let members = await agentClient(`rooms/${encodedRoom}/joined_members`, "GET");
      if (members.status !== 200 || !object(members.body?.joined)) throw unavailable("mas_unavailable");
      const joinedMembers = Object.keys(members.body.joined);
      if (joinedMembers.some(id => id !== ownerId && id !== binding.agent)) throw unavailable("binding_invalid");
      if (!joinedMembers.includes(ownerId)) {
        const invited = await agentClient(`rooms/${encodedRoom}/invite`, "POST", { user_id: ownerId });
        const inviteError = typeof invited.body?.error === "string" ? invited.body.error : "";
        const alreadyInRoom = invited.status === 403 && /already in the room/i.test(inviteError);
        const alreadyInvited = invited.status === 403 && /already invited/i.test(inviteError);
        if (invited.status !== 200 && !alreadyInRoom && !alreadyInvited) throw unavailable("mas_unavailable");
        if (!alreadyInRoom) {
          await withAgentMatrixSession(
            binding.owner.subject,
            `ATUM_SIGNUP_${binding.owner.principal.replaceAll("-", "")}`,
            async (ownerClient) => {
              if ((await ownerClient(`join/${encodedRoom}`, "POST", {})).status !== 200) throw unavailable("mas_unavailable");
            },
            "owner-room",
          );
        }
      }
      members = await agentClient(`rooms/${encodedRoom}/joined_members`, "GET");
      if (members.status !== 200 || !object(members.body?.joined)
        || Object.keys(members.body.joined).sort().join("|") !== [ownerId, binding.agent].sort().join("|"))
        throw unavailable("binding_invalid");
      return room;
    }),
    guestIntroDelivery: async (binding) => {
      if (!uuid(binding.agentPrincipal) || !MAS_USER_ID.test(binding.agentMasUser)
        || !MXID_NO_COMMA.test(binding.agentMxid) || !MXID_NO_COMMA.test(binding.guestMxid)
        || (binding.existingRoom !== null && !ROOM_NO_COMMA.test(binding.existingRoom))
        || !binding.messageBody.trim())
        throw unavailable("binding_invalid");
      return withAgentMatrixSession(
        binding.agentMasUser,
        `ATUM_GUEST_INTRO_${binding.agentPrincipal.replaceAll("-", "")}`,
        async (client) => {
          let room = binding.existingRoom;
          if (room) {
            await verifyTwoMemberAgentRoom(client, room, binding.agentMxid, binding.guestMxid, "guest");
            const bound = await binding.beforeSend(room);
            if (bound.room !== room) {
              room = bound.room;
              await verifyTwoMemberAgentRoom(client, room, binding.agentMxid, binding.guestMxid, "guest");
            }
          } else {
            const createdRoom = await createPrivateAgentRoom(client, {
              visibility: "private", preset: "private_chat", is_direct: true,
              initial_state: [{ type: "m.room.history_visibility", state_key: "", content: { history_visibility: "invited" } }],
              power_level_content_override: { users: { [binding.agentMxid]: 100, [binding.guestMxid]: 0 }, invite: 100, events_default: 0, state_default: 100 },
            });
            let bindAttempted = false, switchedToExisting = false;
            try {
              assertSynapseOk(await client(`rooms/${encodeURIComponent(createdRoom)}/invite`, "POST", { user_id: binding.guestMxid }), "invite_denied");
              bindAttempted = true;
              const bound = await binding.beforeSend(createdRoom);
              if (bound.room !== createdRoom) {
                await cleanupAgentRoom(client, createdRoom, [binding.guestMxid]);
                switchedToExisting = true;
                room = bound.room;
                await verifyTwoMemberAgentRoom(client, room, binding.agentMxid, binding.guestMxid, "guest");
                if (typeof bound.introEvent === "string" && EVENT_ID_SHORT.test(bound.introEvent))
                  return { room, introEventId: bound.introEvent };
              } else {
                room = createdRoom;
              }
            } catch (error) {
              const confirmed4xx = error instanceof MatrixAuthorityError && error.status >= 400 && error.status < 500;
              if (!switchedToExisting && (!bindAttempted || confirmed4xx)) await cleanupAgentRoom(client, createdRoom, [binding.guestMxid]);
              throw error;
            }
          }
          const digest = createHash("sha256").update(JSON.stringify([room, binding.guestMxid, binding.messageBody])).digest("hex").slice(0, 32);
          const sent = await client(`rooms/${encodeURIComponent(room)}/send/m.room.message/${encodeURIComponent(`atum_guest_intro_${digest}`)}`, "PUT",
            { msgtype: "m.text", body: binding.messageBody });
          assertSynapseOk(sent, "invite_denied");
          if (typeof sent.body?.event_id !== "string" || !EVENT_ID_SHORT.test(sent.body.event_id)) throw unavailable("mas_unavailable");
          return { room, introEventId: sent.body.event_id as string };
        },
      );
    },
    peerBotRoomCreate: async (binding) => {
      if (!uuid(binding.agentPrincipal) || !MAS_USER_ID.test(binding.initiatorMasUser)
        || !AGENT_MXID_NO_COMMA.test(binding.initiatorAgentMxid) || !MXID_NO_COMMA.test(binding.initiatorMxid)
        || !MXID_NO_COMMA.test(binding.peerMxid)
        || (binding.peerAgentMxid !== undefined && binding.peerAgentMxid !== null && !AGENT_MXID_NO_COMMA.test(binding.peerAgentMxid)))
        throw unavailable("binding_invalid");
      return withAgentMatrixSession(
        binding.initiatorMasUser,
        `ATUM_PEER_BOT_CREATE_${binding.agentPrincipal.replaceAll("-", "")}`,
        async (client) => {
          const audienceContent: Record<string, unknown> = {
            owners: [binding.initiatorMxid, binding.peerMxid],
            initiator_agent: binding.initiatorAgentMxid,
            ...(binding.peerAgentMxid ? { peer_agent: binding.peerAgentMxid } : {}),
          };
          const createdRoom = await createPrivateAgentRoom(client, {
            visibility: "private", preset: "private_chat", is_direct: false,
            initial_state: [
              { type: "m.room.history_visibility", state_key: "", content: { history_visibility: "invited" } },
              { type: "io.atum.peer_bot.audience", state_key: "", content: audienceContent },
            ],
            power_level_content_override: {
              users: { [binding.initiatorAgentMxid]: 100, [binding.initiatorMxid]: 0, [binding.peerMxid]: 0 },
              events: { "io.atum.peer_bot.audience": 100 }, invite: 100, events_default: 0, state_default: 100,
            },
          });
          const inviteUser = async (user_id: string) =>
            assertSynapseOk(await client(`rooms/${encodeURIComponent(createdRoom)}/invite`, "POST", { user_id }), "invite_denied");
          let bindAttempted = false, bindCommitted = false;
          try {
            await inviteUser(binding.peerMxid);
            bindAttempted = true;
            const bound = await binding.beforeBind(createdRoom);
            bindCommitted = true;
            const boundRoom = object(bound) && typeof bound.room === "string" && ROOM_ID_BASIC.test(bound.room) ? bound.room : createdRoom;
            if (boundRoom !== createdRoom) {
              await cleanupAgentRoom(client, createdRoom, [binding.peerMxid, binding.initiatorMxid]);
              return { room: boundRoom, bound };
            }
            await inviteUser(binding.initiatorMxid);
            return { room: boundRoom, bound };
          } catch (error) {
            if (shouldCleanupCreatedRoom(error, bindAttempted, bindCommitted))
              await cleanupAgentRoom(client, createdRoom, [binding.peerMxid, binding.initiatorMxid]);
            throw error;
          }
        },
      );
    },
    peerBotEnsureInitiatorInvited: async (binding) => {
      if (!uuid(binding.agentPrincipal) || !ROOM_NO_COMMA.test(binding.room)
        || !MAS_USER_ID.test(binding.initiatorMasUser) || !MXID_NO_COMMA.test(binding.initiatorMxid))
        throw unavailable("binding_invalid");
      return withAgentMatrixSession(
        binding.initiatorMasUser,
        `ATUM_PEER_BOT_ENSURE_${binding.agentPrincipal.replaceAll("-", "")}`,
        async (client) => {
          const encodedRoom = encodeURIComponent(binding.room);
          const memberState = await client(`rooms/${encodedRoom}/state/m.room.member/${encodeURIComponent(binding.initiatorMxid)}`, "GET");
          if (memberState.status === 200) return;
          if (memberState.status === 429) throw synapseRateLimitError(memberState.headers, memberState.body);
          if (memberState.status !== 404 || memberState.body?.errcode !== "M_NOT_FOUND") throw unavailable("mas_unavailable");
          assertSynapseOk(await client(`rooms/${encodedRoom}/invite`, "POST", { user_id: binding.initiatorMxid }), "invite_denied");
        },
      );
    },
    peerBotRoomAccept: async (binding) => {
      if (!ROOM_NO_COMMA.test(binding.room) || !uuid(binding.peerAgentPrincipal)
        || !MAS_USER_ID.test(binding.initiatorAgentMasUser) || !AGENT_MXID_NO_COMMA.test(binding.initiatorAgentMxid)
        || !MXID_NO_COMMA.test(binding.initiatorMxid) || !MAS_USER_ID.test(binding.peerAgentMasUser)
        || !AGENT_MXID_NO_COMMA.test(binding.peerAgentMxid) || !MXID_NO_COMMA.test(binding.peerMxid))
        throw unavailable("binding_invalid");
      const allowedAudience = new Set<string>([binding.initiatorMxid, binding.peerMxid, binding.initiatorAgentMxid, binding.peerAgentMxid]);
      const encoded = encodeURIComponent(binding.room);
      return withAgentMatrixSession(
        binding.initiatorAgentMasUser,
        `ATUM_PEER_BOT_INVITE_${binding.peerAgentPrincipal.replaceAll("-", "")}`,
        async (initClient, openSession) => {
          const verifyAudienceMembers = async (requirePeerJoined: boolean) => {
            const members = await initClient(`rooms/${encoded}/members`, "GET");
            if (members.status === 403) throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
            if (members.status !== 200 || !Array.isArray(members.body?.chunk)) throw unavailable("mas_unavailable");
            const joinedSet = new Set<string>();
            for (const ev of members.body.chunk) {
              if (!object(ev) || ev.type !== "m.room.member") continue;
              const user = typeof ev.state_key === "string" ? ev.state_key : "";
              const membership = object(ev.content) && typeof ev.content.membership === "string" ? ev.content.membership : "";
              if (membership === "join" || membership === "invite" || membership === "knock") {
                if (!allowedAudience.has(user)) throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
                if (membership === "join") joinedSet.add(user);
              }
            }
            if (!joinedSet.has(binding.initiatorAgentMxid) || (requirePeerJoined && !joinedSet.has(binding.peerAgentMxid)))
              throw new MatrixAuthorityError(403, undefined, undefined, undefined, "room_audience_invalid");
            return joinedSet;
          };
          const joinedBefore = await verifyAudienceMembers(false);
          assertSynapseOk(await initClient(`rooms/${encoded}/state/io.atum.peer_bot.audience/`, "PUT", {
            owners: [binding.initiatorMxid, binding.peerMxid],
            initiator_agent: binding.initiatorAgentMxid,
            peer_agent: binding.peerAgentMxid,
          }), "room_audience_invalid");
          if (!joinedBefore.has(binding.peerAgentMxid)) {
            assertSynapseOk(await initClient(`rooms/${encoded}/invite`, "POST", { user_id: binding.peerAgentMxid }), "invite_denied");
            const peerClient = await openSession(
              binding.peerAgentMasUser,
              `ATUM_PEER_BOT_JOIN_${binding.peerAgentPrincipal.replaceAll("-", "")}`,
            );
            assertSynapseOk(await peerClient(`join/${encoded}`, "POST", {}), "invite_denied");
          }
          await verifyAudienceMembers(true);
        },
      );
    },
    peerBotRoomLeave: async (binding) => {
      if (!ROOM_NO_COMMA.test(binding.room) || !uuid(binding.agentPrincipal) || !MAS_USER_ID.test(binding.agentMasUser))
        throw unavailable("binding_invalid");
      return withAgentMatrixSession(
        binding.agentMasUser,
        `ATUM_PEER_BOT_LEAVE_${binding.agentPrincipal.replaceAll("-", "")}`,
        async (client) => { await client(`rooms/${encodeURIComponent(binding.room)}/leave`, "POST", {}, { discardBody: true }); },
      );
    },
    strangerRoomStart: async (binding) => {
      if (!uuid(binding.agentPrincipal) || !MAS_USER_ID.test(binding.agentMasUser)
        || !AGENT_MXID_NO_COMMA.test(binding.agentMxid) || !MXID_NO_COMMA.test(binding.callerMxid)
        || (binding.existingRoom !== null && !ROOM_NO_COMMA.test(binding.existingRoom))
        || (binding.ownerRoom !== null && !ROOM_NO_COMMA.test(binding.ownerRoom)))
        throw unavailable("binding_invalid");
      const brokerSecret = resolveBrokerSecret();
      if (!brokerSecret) throw unavailable("mas_unavailable");
      return withAgentMatrixSession(
        binding.agentMasUser,
        `ATUM_STRANGER_START_${binding.agentPrincipal.replaceAll("-", "")}`,
        async (client) => {
          const sendStrangerInvite = async (roomId: string) => {
            const encoded = encodeURIComponent(roomId);
            const proof = buildStrangerBrokerProof(brokerSecret, roomId, binding.agentMxid, binding.callerMxid);
            if (!proof) throw unavailable("mas_unavailable");
            assertSynapseOk(await client(`rooms/${encoded}/state/io.atum.stranger_broker/`, "PUT", proof));
            assertSynapseOk(await client(`rooms/${encoded}/invite`, "POST", { user_id: binding.callerMxid }), "invite_denied");
          };
          if (binding.existingRoom) {
            const verified = await verifyTwoMemberAgentRoom(client, binding.existingRoom, binding.agentMxid, binding.callerMxid, "stranger");
            if (verified.needsInvite) await sendStrangerInvite(binding.existingRoom);
            return { room: binding.existingRoom, greetingEventId: null, ownerNoticeEventId: null };
          }
          const createdRoom = await createPrivateAgentRoom(client, {
            visibility: "private", preset: "private_chat", is_direct: true,
            initial_state: [{ type: "m.room.history_visibility", state_key: "", content: { history_visibility: "invited" } }],
            power_level_content_override: { users: { [binding.agentMxid]: 100, [binding.callerMxid]: 0 }, invite: 100, events_default: 0, state_default: 100 },
          });
          let bindAttempted = false, bindCommitted = false, finalRoom = createdRoom;
          let bound: { room: string; state: string; sessionId: string | null; created: boolean; bindAs?: "contact" | "friend" | "stranger" } | null = null;
          try {
            let switchedToExisting = false;
            if (binding.beforeBind) {
              bindAttempted = true;
              bound = await binding.beforeBind(createdRoom);
              bindCommitted = true;
              if (bound.room !== createdRoom) {
                await cleanupAgentRoom(client, createdRoom, [binding.callerMxid]);
                finalRoom = bound.room;
                switchedToExisting = true;
              }
            }
            if (switchedToExisting) {
              const verified = await verifyTwoMemberAgentRoom(client, finalRoom, binding.agentMxid, binding.callerMxid, "stranger");
              if (verified.needsInvite) await sendStrangerInvite(finalRoom);
            } else {
              await sendStrangerInvite(finalRoom);
            }
          } catch (error) {
            if (shouldCleanupCreatedRoom(error, bindAttempted, bindCommitted, true))
              await cleanupAgentRoom(client, createdRoom, [binding.callerMxid]);
            throw error;
          }
          let greetingEventId: string | null = null, ownerNoticeEventId: string | null = null;
          const trySend = async (roomId: string, txnId: string, content: Record<string, unknown>): Promise<string | null> => {
            try {
              const sent = await client(`rooms/${encodeURIComponent(roomId)}/send/m.room.message/${encodeURIComponent(txnId)}`, "PUT", content);
              return sent.status === 200 && typeof sent.body?.event_id === "string" && EVENT_ID_SHORT.test(sent.body.event_id) ? sent.body.event_id : null;
            } catch { return null; }
          };
          if (bound && bound.created && bound.state === "pending_approval" && bound.sessionId) {
            const greetingBody = binding.publicGreeting
              ?? `Hi! I'm ${binding.ownerDisplayName}'s assistant. I've passed your message request along — they'll let you know if they approve this chat.`;
            const greetingTxn = `atum_stranger_greeting_${createHash("sha256").update(JSON.stringify([finalRoom, bound.sessionId])).digest("hex").slice(0, 32)}`;
            greetingEventId = await trySend(finalRoom, greetingTxn, { msgtype: "m.text", body: greetingBody });
            if (binding.ownerRoom) {
              const noteSuffix = binding.introNote ? `\n\n"${binding.introNote}"` : "";
              ownerNoticeEventId = await trySend(binding.ownerRoom, `atum_stranger_request_${bound.sessionId.replaceAll("-", "")}`, {
                msgtype: "m.notice",
                body: `New visitor request from ${binding.callerDisplayName} (${binding.callerMxid}).${noteSuffix}\n\nOpen Assistant settings to approve or block.`,
                "io.atum.stranger_request": { session_id: bound.sessionId, visitor_mxid: binding.callerMxid, room_id: finalRoom },
              });
            }
          }
          return { room: finalRoom, greetingEventId, ownerNoticeEventId };
        },
      );
    },
    strangerRoomRevoke: async (binding) => {
      if (!ROOM_NO_COMMA.test(binding.room) || !uuid(binding.agentPrincipal)
        || !MAS_USER_ID.test(binding.agentMasUser) || !MXID_NO_COMMA.test(binding.visitorMxid))
        throw unavailable("binding_invalid");
      return withAgentMatrixSession(
        binding.agentMasUser,
        `ATUM_STRANGER_REVOKE_${binding.agentPrincipal.replaceAll("-", "")}`,
        async (client) => {
          const encoded = encodeURIComponent(binding.room);
          let ok = true;
          try {
            if ((await client(`rooms/${encoded}/ban`, "POST", { user_id: binding.visitorMxid, reason: "Blocked by owner" }, { discardBody: true })).status !== 200)
              await client(`rooms/${encoded}/kick`, "POST", { user_id: binding.visitorMxid, reason: "Blocked by owner" }, { discardBody: true });
          } catch { ok = false; }
          try {
            if ((await client(`rooms/${encoded}/leave`, "POST", {}, { discardBody: true })).status !== 200) ok = false;
          } catch { ok = false; }
          try { await client(`rooms/${encoded}/forget`, "POST", {}, { discardBody: true }); } catch { /* best-effort */ }
          return { revokedMatrix: ok };
        },
      );
    },
    updateAgentProfile: async (binding) => {
      if (binding.issuer !== config.issuer || !MAS_USER_ID.test(binding.masUser)
        || !/^@[^\s,:]{1,255}:[^\s,:]{1,255}$/.test(binding.matrixUser)
        || typeof binding.displayName !== "string" || binding.displayName.trim().length < 1 || binding.displayName.length > 128)
        throw unavailable("binding_invalid");
      const userServer = binding.matrixUser.slice(binding.matrixUser.indexOf(":") + 1);
      if (binding.avatarMxc !== null) {
        const mxcMatch = /^mxc:\/\/([A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?)\/[A-Za-z0-9_-]{1,255}$/.exec(binding.avatarMxc);
        if (!mxcMatch || mxcMatch[1]!.toLowerCase() !== userServer.toLowerCase()) throw unavailable("binding_invalid");
      }
      return withAgentMatrixSession(
        binding.masUser,
        `ATUM_BOT_PROFILE_${binding.masUser.slice(0, 32)}`,
        async (client) => {
          const putProfile = async (field: "displayname" | "avatar_url", body: Record<string, string>) => {
            const res = await client(`profile/${encodeURIComponent(binding.matrixUser)}/${field}`, "PUT", body, { discardBody: true });
            if (res.status < 200 || res.status >= 300) throw unavailable("mas_unavailable");
          };
          await putProfile("displayname", { displayname: binding.displayName });
          // `avatar_url` is a required body key; empty string clears the avatar.
          await putProfile("avatar_url", { avatar_url: binding.avatarMxc ?? "" });
        },
      );
    },
    agentUser: (username, displayName = "Atum") => operation(async () => {
      try {
        if (!/^agent-[0-9a-f]{20}$/.test(username)) throw unavailable("binding_invalid");
        const admin = (route: string, body?: unknown) => operatorRequest(route, body === undefined ? "GET" : "POST",
          body === undefined ? undefined : JSON.stringify(body));
        const serverName = await siteServerName();
        let response = await admin("/api/admin/v1/users", { username, displayname: displayName });
        if (response.status === 409) {
          await response.body?.cancel();
          response = await admin(`/api/admin/v1/users/by-username/${username}`);
        }
        if (!response.ok) { await response.body?.cancel(); throw unavailable("mas_unavailable"); }
        const user = (await boundedJson(response, 16384))?.data, attrs = user?.attributes;
        if (typeof user?.id !== "string" || !MAS_USER_ID.test(user.id) || attrs?.username !== username
          || attrs.admin !== false || attrs.locked_at || attrs.deactivated_at) throw unavailable("binding_invalid");
        return { id: user.id, matrixUser: `@${username}:${serverName}` };
      } catch (error) { throw asUnavailable(error); }
    }),
  };
  return authority;
}

function resolveStrangerBrokerSecret(explicit?: string): string | undefined {
  const raw = (explicit ?? process.env.ATUM_MATRIX_STRANGER_BROKER_SECRET ?? "").trim();
  return raw.length >= 32 && !/\s/.test(raw) ? raw : undefined;
}

function buildStrangerBrokerProof(
  secret: string | undefined,
  roomId: string,
  agent: string,
  visitor: string,
): { room_id: string; agent: string; visitor: string; issued_at: number; nonce: string; sig: string } | null {
  if (!secret || secret.length < 32 || /\s/.test(secret)) return null;
  const issued_at = Math.floor(Date.now() / 1000);
  const nonce = randomBytes(16).toString("hex");
  const message = `atum.stranger-broker/v2\n${roomId}\n${agent}\n${visitor}\n${issued_at}\n${nonce}`;
  const sig = createHmac("sha256", secret).update(message, "utf8").digest("hex");
  return { room_id: roomId, agent, visitor, issued_at, nonce, sig };
}

function synapseRetryAfterSeconds(headers: Headers | undefined, body: unknown): number {
  const rawHeader = headers?.get("retry-after")?.trim();
  if (rawHeader) {
    const asNumber = Number(rawHeader);
    if (Number.isFinite(asNumber) && asNumber > 0) {
      return Math.max(1, Math.min(300, Math.ceil(asNumber)));
    }
    const asDate = Date.parse(rawHeader);
    if (Number.isFinite(asDate)) {
      const delta = Math.ceil((asDate - Date.now()) / 1000);
      if (delta > 0) return Math.max(1, Math.min(300, delta));
    }
  }
  const rawMs = body && typeof body === "object" && !Array.isArray(body)
    ? (body as { retry_after_ms?: unknown }).retry_after_ms : undefined;
  if (typeof rawMs === "number" && Number.isFinite(rawMs) && rawMs > 0) {
    return Math.max(1, Math.min(300, Math.ceil(rawMs / 1000)));
  }
  return 5;
}

function synapseRateLimitError(headers: Headers | undefined, body: unknown): MatrixAuthorityError {
  const seconds = synapseRetryAfterSeconds(headers, body);
  const rawMs = body && typeof body === "object" && !Array.isArray(body)
    ? (body as { retry_after_ms?: unknown }).retry_after_ms : undefined;
  const retryAfterMs = typeof rawMs === "number" && Number.isFinite(rawMs) && rawMs > 0
    ? Math.max(1, Math.min(300_000, Math.round(rawMs)))
    : seconds * 1000;
  return new MatrixAuthorityError(429, undefined, seconds, undefined, "rate_limited", {
    retry_after_ms: retryAfterMs,
  });
}

export async function boundedJson(message: Request | Response, limit: number): Promise<any> {
  try {
    return await readBoundedJson(message, limit, { requireBody: true });
  } catch {
    throw new MatrixAuthorityError(400);
  }
}

async function requireEmptyBody(request: Request): Promise<void> {
  try {
    await readBoundedEmpty(request);
  } catch {
    throw new MatrixAuthorityError(400);
  }
}
const uuid = isUuid;
// An app proxy's MAS display name: the registry's reviewed name when it is plain text of
// 1-120 characters (the registry's own limit), otherwise the route's validated slug.
const proxyDisplayName = (name: unknown, slug: string) => typeof name === "string" && name.length >= 1 && name.length <= 120
  && name.trim() === name && !/[\u0000-\u001F\u007F]/.test(name) ? name : slug;
const object = isPlainObject;
/** POST /assistant takes `{}` (Mac-first: today's behaviour, no consent shown) or `{ disclosureVersion }` (the cloud
 * disclosure the person was shown: cloud at sign-up). Anything else is not a provisioning request. */
function assistantInput(input: unknown): { disclosureVersion?: number } | undefined {
  if (!object(input)) return undefined;
  const keys = Object.keys(input);
  if (keys.length === 0) return {};
  const version = input.disclosureVersion;
  return keys.length === 1 && keys[0] === "disclosureVersion" && typeof version === "number" && Number.isSafeInteger(version)
    && version >= 1 && version <= 2 ** 31 - 1 ? { disclosureVersion: version } : undefined;
}
const matrixUser = (v: unknown): v is string => typeof v === "string" && /^@[^:\s]+:[^\s]+$/.test(v) && v.length <= 1024;

function agentTaskInput(v: unknown): v is Record<string, unknown> {
  if (!object(v) || Object.keys(v).sort().join(",") !== ["created_at","expires_at","main_principal","main_user","origin_principal",
    "origin_user","owner","target_principal","target_user","task_id","v"].sort().join(",") || v.v !== 1
    || !uuid(v.task_id) || !uuid(v.origin_principal) || !uuid(v.target_principal) || !uuid(v.main_principal)
    || !matrixUser(v.owner) || !matrixUser(v.origin_user) || !matrixUser(v.target_user) || !matrixUser(v.main_user)
    || !Number.isSafeInteger(v.created_at) || Number(v.created_at) < 0
    || !Number.isSafeInteger(v.expires_at) || Number(v.expires_at) <= Number(v.created_at)
    || Number(v.expires_at) - Number(v.created_at) > 30 * 60_000
    || v.origin_principal === v.target_principal || v.origin_user === v.target_user) return false;
  return true;
}
// One answering executor per assistant (0145): exactly an operation and the caller's executor.
function leaseInput(v: unknown): v is { operation: "acquire" | "release"; executorId: string } {
  return (
    object(v) && (v.operation === "acquire" || v.operation === "release") && uuid(v.executorId) &&
    (v.protocol === undefined || v.protocol === 2) &&
    (v.leaseToken === undefined || (v.protocol === 2 && uuid(v.leaseToken))) &&
    Object.keys(v).every((k) => ["operation","executorId","protocol","leaseToken"].includes(k),
    ));
}

// A dispatched Mac invocation can be queued again (0237, atum.agent-turns/1.2): what the spent run is
// known to have done, as a closed effect and at most 12 tool NAMES (never arguments or content).
const requeueEffects = ["none", "read_only", "side_effect_possible"];
function requeueFacts(v: Record<string, unknown>): boolean {
  return requeueEffects.includes(String(v.effect)) && Array.isArray(v.tools) && v.tools.length <= 12 &&
    v.tools.every((tool) => typeof tool === "string" && /^[A-Za-z0-9_.:/-]{1,64}$/.test(tool));
}

// Local recovery may name the agent whose reply it recovers (0146); app proxies may not.
function invocationInput(v: unknown, agent = false): v is Record<string, unknown> {
  if (object(v) && v.operation === "recover") return (
    typeof v.roomId === "string" && /^!.+/.test(v.roomId) && v.roomId.length <= 1024 &&
    typeof v.eventId === "string" && /^\$.+/.test(v.eventId) && v.eventId.length <= 1024 &&
    typeof v.requestHash === "string" && /^[a-f0-9]{64}$/.test(v.requestHash) &&
    (v.agentPrincipal === undefined || (agent && uuid(v.agentPrincipal))) &&
    Object.keys(v).every((k) => ["operation","roomId","eventId","requestHash","agentPrincipal"].includes(k)));
  return (
    object(v) && ["claim","dispatch","complete","published",...(agent ? ["heartbeat","requeue"] : [])].includes(String(v.operation)) &&
    uuid(v.executorId) && typeof v.roomId === "string" && /^!.+/.test(v.roomId) && v.roomId.length <= 1024 &&
    typeof v.eventId === "string" && /^\$.+/.test(v.eventId) && v.eventId.length <= 1024 &&
    typeof v.requestHash === "string" && /^[a-f0-9]{64}$/.test(v.requestHash) &&
    typeof v.senderDevice === "string" && v.senderDevice.length > 0 && v.senderDevice.length <= 255 &&
    (v.operation === "claim" || uuid(v.invocationId)) &&
    (v.operation === "requeue" ? requeueFacts(v) && v.group === undefined && v.task === undefined && v.publishedEvent === undefined :
      v.effect === undefined && v.tools === undefined) &&
    (v.operation !== "published" || (typeof v.publishedEvent === "string" && /^\$.+/.test(v.publishedEvent) && v.publishedEvent.length <= 1024)) &&
    (v.protocol === undefined ? v.admission === undefined && v.leaseToken === undefined :
      agent && v.protocol === 2 && ["automatic","interactive"].includes(String(v.admission)) &&
      (v.leaseToken === undefined || (v.admission === "automatic" && uuid(v.leaseToken))) &&
      (v.admission !== "automatic" || !["claim","dispatch","heartbeat"].includes(String(v.operation)) || uuid(v.leaseToken))) &&
    (v.group === undefined || (agent && v.task === undefined && matrixGroupBudgetInput(v.group))) &&
    (v.task === undefined || (agent && v.group === undefined && agentTaskInput(v.task)
      && v.senderDevice === `agent:${v.task.origin_principal}`)) &&
    Object.keys(v).every((k) => ["operation","executorId","roomId","eventId","requestHash","senderDevice","invocationId","publishedEvent",
      ...(agent ? ["protocol","admission","leaseToken","group","task","effect","tools"] : [])].includes(k),
    ));
}

/** One durable agent identity reservation shared by desktop creation and the
 * phone's composed lifecycle. Provider ambiguity is recovered by the reserved
 * random MAS username; callers must repeat the same request UUID. */
export async function createMatrixAgent(
  owner: DomainIdentity,
  requestId: string,
  displayName: string,
  dependencies: {
    rpc: Rpc;
    mas: MasAuthority;
    reservation?: unknown;
    pending?: (reason: "mas_user_unconfirmed") => void;
    hireConfirmed?: boolean;
    listingId?: string;
  },
) {
  let created = dependencies.reservation ?? await dependencies.rpc(dependencies.listingId ? "matrix_open_agent_hire" : "matrix_agent_create_begin", {
    ...(dependencies.listingId ? { p_listing: dependencies.listingId } : {}),
    p_owner: owner.principal,
    p_request: requestId,
    p_name: displayName,
    p_hire_confirmed: dependencies.hireConfirmed === true,
  });
  if (created?.state === "create") {
    if (typeof created.username !== "string" || typeof created.displayName !== "string") {
      throw unavailable("store_unavailable");
    }
    let user: { id: string; matrixUser: string };
    try {
      user = await dependencies.mas.agentUser(created.username, created.displayName);
    } catch (error) {
      dependencies.pending?.("mas_user_unconfirmed");
      throw error;
    }
    created = await dependencies.rpc("matrix_agent_create_finish", {
      p_owner: owner.principal,
      p_request: requestId,
      p_issuer: owner.issuer,
      p_mas_user: user.id,
      p_matrix_user: user.matrixUser,
    });
  }
  if (created?.state !== "bound" || !object(created.agent) || !uuid(created.agent.id)
    || !uuid(created.agent.principal) || typeof created.agent.matrixUser !== "string") {
    throw unavailable("store_unavailable");
  }
  return created.agent;
}

/** Shared 0156 participant checks and native executor lifecycle. The operator
 * hooks are server composition only, never selected by a route or request. */
export function matrixExecutorAuthority(
  mas: Pick<MasAuthority, "userStatus" | "session">, call: Rpc, note: MatrixDiagnostics,
  personal?: {
    begin(action: "enroll" | "revoke", checkedActor?: string): Promise<any>;
    verify(session: string, token: string, expiresAt: number): Promise<number>;
    finish(operation: string, session: string, expiresAt: number, late: boolean): Promise<boolean>;
    activate(session: string, token: string, expiresAt: number): Promise<void>;
  },
) {
  // Only SQL resolves the target: never trust a client-supplied MAS user or principal.
  // Local agents and MAS-bound app proxies share this seam; an external Turn provider's
  // own service identity is unrelated. Cleanup/recovery/completion never call it.
  async function activeParticipant(owner: DomainIdentity, name: string, args: Record<string, unknown>) {
    const binding = await call(name, { p_owner: owner.principal, ...args });
    if (!object(binding) || binding.issuer !== owner.issuer || !uuid(binding.agentPrincipal)
      || typeof binding.masUser !== "string" || !/^[0-9A-Za-z]{1,64}$/.test(binding.masUser)
      || !(binding.appId === null || uuid(binding.appId))) throw unavailable("binding_invalid");
    let status;
    try { status = await mas.userStatus({ issuer: binding.issuer, masUser: binding.masUser }); }
    catch (error) { throw asUnavailable(error); }
    if (status === "locked" || status === "deactivated") {
      const suspended = await call("matrix_suspend_mas_participant", { p_owner: owner.principal,
        p_agent: binding.agentPrincipal, p_issuer: binding.issuer, p_mas_user: binding.masUser });
      if (suspended !== true) throw unavailable("binding_invalid");
      throw new MatrixAuthorityError(403);
    }
    if (status !== "active") throw unavailable("binding_invalid");
    return binding;
  }
  const activeExecutor = (owner: DomainIdentity, executorId: string, extra: Record<string, unknown> = {}) =>
    activeParticipant(owner, "matrix_executor_mas_binding", { p_executor: executorId, ...extra });
  // A local executor serves the named agent, or the person's default agent (0146).
  async function enroll(owner: DomainIdentity, executorId: string, revoke: boolean, app?: { id: string; version: string | null }, agent?: string, hostDevice?: string) {
    const begin = personal?.begin ?? ((action: "revoke" | "enroll") => call(!app && hostDevice !== undefined && action === "enroll" ? "matrix_local_executor_begin" : app ? "matrix_app_executor_begin" : agent ? "matrix_agent_executor_begin" : "matrix_executor_begin", {
      p_owner: owner.principal, p_executor: executorId, p_action: action,
      ...(app ? { p_app: app.id, p_version: app.version } : hostDevice !== undefined && action === "enroll"
        ? { p_agent: agent ?? null, p_host_device: hostDevice } : agent ? { p_agent: agent } : {}),
    }));
    // Before begin: an unavailable/malformed status must leave the same UUID retryable,
    // not durably create a pending executor for a personal session we never attempted.
    const checked = revoke ? null : await activeExecutor(owner, executorId, { p_enroll: true,
      ...(app ? { p_app: app.id } : agent ? { p_agent: agent } : {}) });
    const binding = await begin(revoke ? "revoke" : "enroll", checked?.masUser as string | undefined);
    if (binding.issuer !== owner.issuer) throw new MatrixAuthorityError(403);
    if (checked && (binding.issuer !== checked.issuer || binding.masUser !== checked.masUser
      || binding.agentPrincipal !== checked.agentPrincipal || (binding.appId ?? null) !== checked.appId))
      throw unavailable("binding_invalid");
    if (binding.action === "done") return null;
    if (binding.action === "pending") {
      // Fenced, but its MAS session was never recorded: an unknown create or one lost
      // before finish. The operator reconciles it by this UUID (runbook step 3).
      note("atum_matrix_executor_pending", { executor: executorId, reason: "session_unknown" });
      throw unavailable("binding_invalid");
    }
    if (binding.action === "revoke") {
      await mas.session("revoke", binding).catch((error) => {
        note("atum_matrix_executor_revoke_unconfirmed", { executor: executorId, reason: "provider_revoke_failed" });
        throw error;
      });
      await call("matrix_executor_revoked", { p_owner: owner.principal, p_executor: executorId, p_session: binding.sessionId })
        .catch((error) => {
          note("atum_matrix_executor_revoke_unconfirmed", { executor: executorId, reason: "terminal_record_failed" });
          throw error;
        });
      return null;
    }
    if (!["create","rotate"].includes(binding.action) || revoke) throw unavailable("binding_invalid");
    const finish = (session: string, expiresAt: number, late = false) => personal
      ? personal.finish(binding.operationId, session, expiresAt, late)
      : call("matrix_executor_finish", { p_owner: owner.principal, p_executor: executorId,
        p_operation: binding.operationId, p_session: session, p_expires: new Date(expiresAt).toISOString() });
    let result: any;
    try { result = await mas.session(binding.action, { ...binding, executorId }); }
    catch {
      // A failed rotation has a known session: withdraw local authority and
      // attempt revocation. An unknown create cannot safely be repeated.
      if (binding.action === "rotate") {
        const fenced = await begin("revoke").then(() => true, () => false);
        const revoked = await mas.session("revoke", binding).then(() => true, () => false);
        const terminal = revoked &&
          (await call("matrix_executor_revoked", {
          p_owner: owner.principal, p_executor: executorId, p_session: binding.sessionId,
        }).then(() => true, () => false,
          ));
        note("atum_matrix_executor_compensation", { executor: executorId, reason: "rotate_failed", fenced, revoked, terminal });
      } else note("atum_matrix_executor_pending", { executor: executorId, reason: "create_outcome_unknown" });
      throw unavailable("mas_unavailable");
    }
    const session = result?.data?.id, attrs = result?.data?.attributes;
    let expiresAt = Date.parse(attrs?.expires_at);
    if (typeof session !== "string" || !/^[A-Za-z0-9]+$/.test(session) || session.length > 255) {
      // A session exists that this response cannot name: nothing here can revoke it.
      note("atum_matrix_executor_pending", { executor: executorId,
        reason: binding.action === "create" ? "create_response_unusable" : "rotate_response_unusable" });
      throw unavailable("mas_unavailable");
    }
    let failure = "credential_invalid";
    try {
      if (typeof attrs?.access_token !== "string" || !attrs.access_token || attrs.access_token.length > 8192 ||
        !Number.isFinite(expiresAt) || expiresAt <= Date.now() || expiresAt > Date.now() + 3605000) throw unavailable("mas_unavailable");
      if (app && (binding.appId !== app.id || binding.appVersionId !== app.version ||
        !uuid(binding.installationId) || !Number.isSafeInteger(binding.linkEpoch) || binding.linkEpoch < 1)) {
        failure = "app_binding_mismatch";
        throw unavailable("binding_invalid");
      }
      failure = "finish_failed";
      if (personal) expiresAt = await personal.verify(session, attrs.access_token, expiresAt);
      const accepted = await finish(session, expiresAt);
      if (accepted !== true) {
        failure = "finish_rejected";
        throw unavailable("store_unavailable");
      }
      if (personal) {
        await personal.activate(session, attrs.access_token, expiresAt);
        return null;
      }
      return { ...owner, executorId, agentPrincipal: binding.agentPrincipal, userId: binding.userId,
        deviceId: binding.deviceId, accessToken: attrs.access_token, expiresAt,
        ...(app ? { appId: binding.appId, installationId: binding.installationId,
          appVersionId: binding.appVersionId, linkEpoch: binding.linkEpoch } : {}) };
    } catch {
      // A received but uncommitted credential must not escape. Best-effort revoke;
      // an outage retains the pending operation for operator reconciliation.
      const fenced = await begin("revoke").then(() => true, () => false);
      // The first finish may have failed before committing the known session.
      // On the now-revoking row, finish records the ID without activating it.
      const recorded = fenced && Number.isFinite(expiresAt) && expiresAt > Date.now() &&
        (await finish(session, expiresAt, true).then(() => true, () => false));
      const revoked = await mas.session("revoke", { sessionId: session }).then(() => true, () => false);
      const terminal = revoked &&
        (await call("matrix_executor_revoked", {
        p_owner: owner.principal, p_executor: executorId, p_session: session,
      }).then(() => true, () => false,
        ));
      note("atum_matrix_executor_compensation", { executor: executorId, reason: failure, fenced, recorded, revoked, terminal });
      throw unavailable(failure === "app_binding_mismatch" ? "binding_invalid" : failure === "credential_invalid" ? "mas_unavailable" : "store_unavailable");
    }
  }
  return { activeParticipant, activeExecutor, enroll };
}

export function matrixDomainHandler(config: Pick<MatrixAuthorityConfig,"issuer"|"nativeClientId"|"iosDomainClientId"|"iosMatrixClientId"|"iosCombinedClientId"|"macCombinedClientId"|"browserCombinedClientId"|"matrixBindingEnabled"|"workPhoneEnabled"|"workPhoneAudience"|"workPhoneCapabilitiesRevision"|"namedIdentityCache">, mas: MasAuthority, rpc: Rpc, appLinks?: MatrixAppLinks, appWorkspace?: MatrixAppWorkspace, appProxies?: MatrixAppProxies, agentDefinitions?: MatrixAgentDefinitions, report: MatrixDiagnostics = consoleDiagnostics, wallet?: MatrixWallet, browser?: MatrixBrowserConfig, cloud?: MatrixCloudDomain,
  store?: MatrixStoreDomain,
  protonCheckout?: MatrixProtonCheckoutDomain,
  company?: MatrixCompanyWorkspace,
  aliases?: MatrixAliasDirectory,
  pets?: MatrixPetsDomain,
  appBots?: AppBotsUserDomain,
  s1?: MatrixS1Domain,
  officialAccounts?: MatrixOfficialAccounts,
  agentLifecycle?: MatrixAgentLifecycleDomain,
  cloudSignup?: CloudSignup,
  cloudAgents?: CloudAgentCreate,
  chats?: MatrixChatsDomain,
  recall?: MatrixRecallDomain,
  apple?: AppleDomain,
  agentAttribution?: (owner: DomainIdentity, request: Request) => Promise<Response>,
  publicAgentStart?: (owner: DomainIdentity, request: Request) => Promise<Response>,
) {
  // The browser adapter admits only the browser clients, never a Mac or iPhone token.
  const admission = browser
    ? browserDomainAdmission(config.issuer, browser, config.browserCombinedClientId)
    : nativeDomainAdmission(config);
  const call = async (name: string, args: Record<string, unknown>) => {
    try { return await rpc(name, args); }
    catch (error) {
      if (error instanceof MatrixAuthorityError) throw error;
      throw unavailable("store_unavailable");
    }
  };
  // Diagnostics never change an outcome: a failing reporter is ignored.
  const note = (event: MatrixDiagnosticEvent, fields: Record<string, string | boolean | number>) => {
    try { report(event, fields); } catch { /* the request's own result stands */ }
  };
  // The person's own Matrix user ID, from MAS for this resolved owner (0177): recorded at
  // first sign-in and on directory use, so others can message them once they hold a handle.
  const recordHuman = matrixHumanUserRecorder(rpc, mas, {
    report: (reason) => note("atum_matrix_human_user_unrecorded", { reason }) });
  const ensureAllowanceIdentity = async (owner: DomainIdentity) => {
    const status = await call("matrix_allowance_identity_status", { p_owner: owner.principal });
    if (status === true) return;
    if (status !== false) throw unavailable("store_unavailable");
    if (!mas.allowanceIdentity) throw unavailable("not_configured");
    let identity: AllowanceIdentity;
    try { identity = await mas.allowanceIdentity({ issuer: owner.issuer, masUser: owner.subject }); }
    catch (error) { throw asUnavailable(error); }
    const bound = await call("matrix_allowance_identity_bind", {
      p_owner: owner.principal,p_identity_kind: identity.kind,p_identity_key: identity.fingerprint,
    });
    if (!object(bound) || bound.state !== "bound" || bound.kind !== identity.kind)
      throw unavailable("store_unavailable");
  };
  // A deferred bind is logged and recorded for operators (0390) as closed codes only: the unavailable
  // reason and the MAS phase:kind behind it (e.g. admin:http_404). Neither ever changes the company call.
  // A slow store delays it by at most ALLOWANCE_DEFERRAL_RECORD_MS: the request is then aborted, and the
  // SQL function's own 200 ms lock_timeout ends any server-side wait, so the record is lost, not late.
  const ALLOWANCE_DEFERRAL_RECORD_MS = 250;
  const deferAllowanceIdentity = async (owner: DomainIdentity, error: unknown) => {
    const reason = error instanceof MatrixAuthorityError ? error.reason ?? `http_${error.status}` : "error";
    const failure = masFailureOf(error);
    const detail = failure && /^[a-z][a-z0-9_]{0,31}$/.test(failure.phase) && /^[a-z0-9_]{1,31}$/.test(failure.kind)
      ? `${failure.phase}:${failure.kind}` : "none";
    note("atum_matrix_allowance_identity_deferred", { reason, detail });
    const abort = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined;
    const record = Promise.resolve()
      .then(() => rpc("matrix_allowance_identity_deferred",
        { p_owner: owner.principal, p_reason: reason, p_detail: detail }, { signal: abort.signal }))
      .catch(() => { /* best effort: the record is a diagnostic */ });
    try {
      await Promise.race([record, new Promise<void>(resolve => {
        timer = setTimeout(() => { abort.abort(); resolve(); }, ALLOWANCE_DEFERRAL_RECORD_MS);
      })]);
    } finally { clearTimeout(timer); }
  };
  const { activeParticipant, activeExecutor, enroll } = matrixExecutorAuthority(mas, call, note);
  // A MAS user create whose outcome is unknown is retried through its reservation, where
  // a 409 finds the account the earlier attempt made; never a second account.
  async function reservedUser(kind: "default" | "agent" | "app", create: () => Promise<{ id: string; matrixUser: string }>) {
    try { return await create(); }
    catch (error) {
      note("atum_matrix_provision_pending", { kind, reason: "mas_user_unconfirmed" });
      throw error;
    }
  }
  // First sign-in: the default agent account (created here, never named by the client)
  // and the starter Protons. Every step is idempotent, so the client simply retries.
  // `disclosureVersion` is the cloud disclosure the person was shown at sign-in (POST /assistant
  // {disclosureVersion}); `{}` also permits server service-policy placement (cloud-signup.ts), and cloud signup never changes whether provisioning succeeds.
  async function provisionAssistant(owner: DomainIdentity, disclosureVersion?: number) {
    let agent = await call("matrix_agent_provision_begin", { p_owner: owner.principal });
    if (agent?.state === "create") {
      const user = await reservedUser("default", () => mas.agentUser(agent.username));
      agent = await call("matrix_agent_provision_finish", { p_owner: owner.principal, p_issuer: owner.issuer,
        p_mas_user: user.id, p_matrix_user: user.matrixUser });
    }
    if (agent?.state !== "bound" || !uuid(agent.agentPrincipal) || typeof agent.matrixUser !== "string")
      throw unavailable("store_unavailable");
    const starter = await call("matrix_starter_grant", { p_owner: owner.principal });
    if (!object(starter) || !["granted", "deferred"].includes(starter.state as string)) throw unavailable("store_unavailable");
    // Never past provisioning: the helper reports its own outcome and does not throw; this guards a future change.
    if (cloudSignup) {
      try { remember(owner.principal, await cloudSignup.ensure(owner, agent.agentPrincipal, { ...(disclosureVersion === undefined ? {} : { disclosureVersion }) })); }
      catch { note("atum_cloud_signup", { state: "error", reason: "unexpected" }); }
    }
    return { agentPrincipal: agent.agentPrincipal, matrixUser: agent.matrixUser,
      starter: starter.state === "granted" ? { state: "granted", amount: starter.amount } : { state: "deferred" } };
  }
  // GET /agents on a native client. Three things beyond the read, none of which may fail it:
  //  - phone-first: an owner with no active default assistant is provisioned here, exactly as POST /assistant
  //    would (the phone never calls it), and the projection is read again;
  //  - a cloud sign-up that is waiting (the controller has not trusted the enrollment yet, or had no seat) is
  //    carried forward on EVERY read including defaults born answering `cloud`, so a person who only waits gets
  //    the cloud assistant without relaunching. The call is idempotent (the switch is `p_expected: local`); it runs
  //    at most once per owner per interval in this process, and the read in between reports the last answer;
  //  - the sign-up's honest outcome rides on the default agent's row as `cloud_signup` (additive,
  //    spec/cloud-first-use/v1.1), so a client says "getting ready" or "no seat right now" and not nothing.
  // Consent is never implied here.
  const resumeAfter = new Map<string, number>();
  const resumeDue = (owner: string) => {
    const now = Date.now();
    if (now - (resumeAfter.get(owner) ?? 0) < 20_000) return false;
    if (resumeAfter.size >= 2048) resumeAfter.delete(resumeAfter.keys().next().value as string);
    resumeAfter.set(owner, now);
    return true;
  };
  // The last thing this process learned about an owner's sign-up (best effort: another instance learns its own).
  // A read without consent cannot recompute "no seat" or "not on offer" (no enrollment exists to find), so it keeps the
  // earlier answer; only a state that ends the sign-up (an existing account, someone else's enrollment) forgets it.
  const lastOutcome = new Map<string, { outcome: SignupOutcome; at: number }>();
  const OUTCOME_TTL_MS = 600_000;
  const remember = (owner: string, result: CloudSignupOutcome) => {
    if (result.outcome) {
      if (lastOutcome.size >= 2048) lastOutcome.delete(lastOutcome.keys().next().value as string);
      lastOutcome.set(owner, { outcome: result.outcome, at: Date.now() });
    } else if (result.state !== "no_consent" && result.state !== "error") lastOutcome.delete(owner);
  };
  const outcomeOf = (owner: string) => {
    const known = lastOutcome.get(owner);
    return known && (known.outcome === "placed" || Date.now() - known.at < OUTCOME_TTL_MS) ? known.outcome : undefined;
  };
  const defaultAgent = (rows: unknown) => Array.isArray(rows)
    ? rows.find(row => object(row) && row.is_default === true && row.status === "active" && uuid(row.principal)) as Record<string, unknown> | undefined
    : undefined;
  const IANA_TIME_ZONE = /^[A-Z][A-Za-z0-9_+-]{0,63}(\/[A-Z][A-Za-z0-9_+-]{0,63}){0,2}$/;
  const OWNER_LANGUAGES = new Set(["en", "vi", "ja", "zh", "zh-hant"]);
  const OWNER_LANGUAGE_SOURCES = new Set(["explicit", "reported"]);
  const LOCATION_CITY_MAX = 96, LOCATION_REGION_MAX = 96, LOCATION_COUNTRY = /^[A-Z]{2}$/;
  const BEST_EFFORT_REPORT_TIMEOUT_MS = 1000;
  async function raceRpcTimeout(name: string, args: Record<string, unknown>, timeoutMs = BEST_EFFORT_REPORT_TIMEOUT_MS) {
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      return await Promise.race([
        call(name, args),
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new Error("timeout")), timeoutMs);
          (timer as unknown as { unref?: () => void }).unref?.();
        }),
      ]);
    } finally { if (timer !== undefined) clearTimeout(timer); }
  }
  async function reportRequestOwnerTimeZone(owner: DomainIdentity, request: Request) {
    if (browser) return null;
    const zone = request.headers.get("Atum-Time-Zone");
    if (zone === null) return null;
    let outcome: "accepted" | "invalid" | "failed" = "invalid";
    if (zone.length <= 64 && IANA_TIME_ZONE.test(zone)) {
      try { outcome = (await raceRpcTimeout("owner_time_zone_report", { p_owner: owner.principal, p_zone: zone })) === true ? "accepted" : "invalid"; }
      catch { outcome = "failed"; }
    }
    note("atum_owner_time_zone", { outcome });
    return { zone, outcome } as const;
  }
  async function reportRequestOwnerLanguage(owner: DomainIdentity, request: Request) {
    if (browser) return null;
    const language = request.headers.get("Atum-Language");
    if (language === null) return null;
    const source = request.headers.get("Atum-Language-Source") ?? "";
    let result: { outcome: "accepted"; stored: string } | { outcome: "invalid" | "failed" } = { outcome: "invalid" };
    if (OWNER_LANGUAGES.has(language) && OWNER_LANGUAGE_SOURCES.has(source)) {
      try {
        const stored = await raceRpcTimeout("owner_language_report", { p_owner: owner.principal, p_language: language, p_source: source });
        result = typeof stored === "string" && OWNER_LANGUAGES.has(stored) ? { outcome: "accepted", stored } : { outcome: "invalid" };
      } catch { result = { outcome: "failed" }; }
    }
    note("atum_owner_language", { outcome: result.outcome });
    return result;
  }
  function locationHeader(request: Request, name: string): string | null {
    const raw = request.headers.get(name);
    if (raw === null) return null;
    let value = raw;
    try { value = decodeURIComponent(raw); } catch { return null; }
    if (value !== value.trim() || !value) return null;
    return /[\u0000-\u001f\u007f]/.test(value) ? null : value;
  }
  async function reportRequestOwnerLocation(owner: DomainIdentity, request: Request) {
    if (browser) return null;
    const city = locationHeader(request, "x-vercel-ip-city");
    const region = locationHeader(request, "x-vercel-ip-country-region");
    const rawCountry = locationHeader(request, "x-vercel-ip-country");
    const country = rawCountry && LOCATION_COUNTRY.test(rawCountry.toUpperCase()) ? rawCountry.toUpperCase() : null;
    const zone = request.headers.get("Atum-Time-Zone");
    const validZone = zone !== null && zone.length <= 64 && IANA_TIME_ZONE.test(zone) ? zone : null;
    const source = country ? "edge" as const : validZone ? "zone" as const : null;
    if (source === null) return null;
    if (source === "edge" && ((city && city.length > LOCATION_CITY_MAX) || (region && region.length > LOCATION_REGION_MAX))) {
      note("atum_owner_location", { outcome: "invalid", source });
      return { source, outcome: "invalid" as const };
    }
    let outcome: "accepted" | "disabled" | "invalid" | "failed";
    try {
      const status = await raceRpcTimeout("owner_location_report_status", {
        p_owner: owner.principal,
        p_city: city && city.length <= LOCATION_CITY_MAX ? city : null,
        p_region: region && region.length <= LOCATION_REGION_MAX ? region : null,
        p_country: country, p_zone: validZone, p_source: source,
      });
      outcome = status === "accepted" || status === "disabled" || status === "invalid" ? status : "invalid";
    } catch { outcome = "failed"; }
    note("atum_owner_location", { outcome, source });
    return { source, outcome } as const;
  }
  function validateOwnerLocation(value: unknown, stripWhenOff = false): Record<string, unknown> {
    if (!object(value) || typeof value.enabled !== "boolean"
      || !Object.keys(value).every(key => ["enabled", "city", "region", "country"].includes(key))
      || ["city", "region", "country"].some(key => value[key] !== undefined && typeof value[key] !== "string"))
      throw unavailable("store_unavailable");
    return stripWhenOff && !value.enabled ? { enabled: false } : value;
  }
  const namedIdentityCacheTtlMs = config.namedIdentityCache?.ttlMs === undefined
    ? DEFAULT_NAMED_IDENTITY_CACHE_TTL_MS
    : (Number.isFinite(config.namedIdentityCache.ttlMs) && config.namedIdentityCache.ttlMs > 0
      ? config.namedIdentityCache.ttlMs : 0);
  const namedIdentityCacheMaxEntries = config.namedIdentityCache?.maxEntries === undefined
    ? DEFAULT_NAMED_IDENTITY_CACHE_MAX_ENTRIES
    : (Number.isSafeInteger(config.namedIdentityCache.maxEntries) && config.namedIdentityCache.maxEntries > 0
      ? config.namedIdentityCache.maxEntries : 0);
  const namedIdentityNow = config.namedIdentityCache?.now ?? (() => performance.now());
  const namedIdentityKey = (issuer: string, subject: string) => JSON.stringify([issuer, subject]);
  const namedIdentities = new Map<string, { promise: Promise<DomainIdentity>; invalidated: boolean }>();
  const resolvedNamedIdentities = new Map<string, { value: DomainIdentity; expiresAt: number }>();

  function invalidateNamedIdentity(issuer: string, subject: string): void {
    const key = namedIdentityKey(issuer, subject);
    resolvedNamedIdentities.delete(key);
    const flight = namedIdentities.get(key);
    if (flight) {
      flight.invalidated = true;
      namedIdentities.delete(key);
    }
  }
  function clearNamedIdentityCache(): void {
    resolvedNamedIdentities.clear();
    for (const flight of namedIdentities.values()) flight.invalidated = true;
    namedIdentities.clear();
  }
  function isCompleteNamedIdentity(
    identity: { issuer: string; subject: string },
    value: unknown,
  ): value is DomainIdentity & { handle: unknown; legacy?: unknown; state?: unknown } {
    if (!object(value) || value.legacy === true) return false;
    if (value.issuer !== identity.issuer || value.subject !== identity.subject) return false;
    if (!uuid(value.principal) || value.principal !== value.principal.toLowerCase()) return false;
    if ("state" in value && value.state !== "active") return false;
    const handle = value.handle;
    const hasHandle = (typeof handle === "string" && handle.length > 0)
      || (object(handle) && typeof handle.handle === "string" && handle.handle.length > 0);
    return hasHandle;
  }
  function storeNamedIdentity(key: string, value: DomainIdentity): void {
    if (namedIdentityCacheTtlMs <= 0 || namedIdentityCacheMaxEntries <= 0) return;
    resolvedNamedIdentities.delete(key);
    while (resolvedNamedIdentities.size >= namedIdentityCacheMaxEntries) {
      const oldest = resolvedNamedIdentities.keys().next().value;
      if (oldest === undefined) break;
      resolvedNamedIdentities.delete(oldest);
    }
    resolvedNamedIdentities.set(key, {
      value: { issuer: value.issuer, subject: value.subject, principal: value.principal },
      expiresAt: namedIdentityNow() + namedIdentityCacheTtlMs,
    });
  }
  async function resolveNamedIdentityAfterHandleMiss(identity: { issuer: string; subject: string }): Promise<{
    resolved: DomainIdentity;
    cacheable: boolean;
  }> {
    let displayName: string | null = null;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      displayName = await Promise.race([
        (async () => {
          const mxid = await mas.userMatrixId!({ issuer: identity.issuer, masUser: identity.subject });
          return (await mas.userProfile!(mxid)).displayName;
        })(),
        new Promise<never>((_resolve, reject) => { timer = setTimeout(() => reject(new Error("profile_timeout")), 750); }),
      ]);
    } catch { note("atum_matrix_handle_profile_unavailable", { reason: "timeout_or_unavailable" }); }
    finally { clearTimeout(timer); }
    const named = await call("matrix_resolve_principal_named", {
      p_issuer: identity.issuer, p_subject: identity.subject, p_display_name: displayName,
    }) as DomainIdentity;
    return { resolved: named, cacheable: isCompleteNamedIdentity(identity, named) };
  }
  async function lookupNamedIdentityUncached(identity: { issuer: string; subject: string }): Promise<{
    resolved: DomainIdentity;
    cacheable: boolean;
  }> {
    const ready = await call("matrix_identity_handle", { p_issuer: identity.issuer, p_subject: identity.subject });
    if (ready?.legacy === true) {
      const legacy = await call("matrix_resolve_principal", { p_issuer: identity.issuer, p_subject: identity.subject }) as DomainIdentity;
      return { resolved: legacy, cacheable: false };
    }
    if (ready) {
      if ("state" in ready && ready.state !== "active") throw new MatrixAuthorityError(403);
      return { resolved: ready as DomainIdentity, cacheable: isCompleteNamedIdentity(identity, ready) };
    }
    return resolveNamedIdentityAfterHandleMiss(identity);
  }
  function resolveNamedIdentity(
    identity: { issuer: string; subject: string },
    options?: { fresh?: boolean },
  ): Promise<DomainIdentity> {
    const key = namedIdentityKey(identity.issuer, identity.subject);
    if (options?.fresh === true) {
      invalidateNamedIdentity(identity.issuer, identity.subject);
      return lookupNamedIdentityUncached(identity).then(({ resolved }) => resolved);
    }
    if (namedIdentityCacheTtlMs > 0 && namedIdentityCacheMaxEntries > 0) {
      const cached = resolvedNamedIdentities.get(key);
      if (cached !== undefined) {
        if (namedIdentityNow() < cached.expiresAt) {
          resolvedNamedIdentities.delete(key);
          resolvedNamedIdentities.set(key, cached);
          return Promise.resolve({ ...cached.value });
        }
        resolvedNamedIdentities.delete(key);
      }
    }
    const pending = namedIdentities.get(key);
    if (pending) return pending.promise;
    const flight: { promise: Promise<DomainIdentity>; invalidated: boolean } = {
      promise: Promise.resolve(undefined as unknown as DomainIdentity),
      invalidated: false,
    };
    flight.promise = lookupNamedIdentityUncached(identity)
      .then(({ resolved, cacheable }) => {
        if (cacheable && !flight.invalidated) storeNamedIdentity(key, resolved);
        return resolved;
      })
      .finally(() => {
        if (namedIdentities.get(key) === flight) namedIdentities.delete(key);
      });
    namedIdentities.set(key, flight);
    return flight.promise;
  }
  // MAS introspection cannot observe a platform suspension on another worker.
  // Only the public alias read (which also queries alias_of) can reuse a binding.
  function requiresFreshNamedIdentity(resource: MatrixResource, request: Request): boolean {
    return request.method !== "GET" || typeof resource === "string"
      || resource.kind !== "alias" || resource.action !== "current"
      || new URL(request.url).search !== "";
  }
  async function listAgents(owner: DomainIdentity, read: MatrixAgentDefinitions) {
    let rows = await read(owner, "agents", undefined);
    let current = defaultAgent(rows);
    let provisioned = false;
    if (!current) {
      await recordHuman(owner);
      try {
        await provisionAssistant(owner);
        provisioned = true;
        rows = await read(owner, "agents", undefined);
        current = defaultAgent(rows);
      } catch { note("atum_matrix_provision_pending", { kind: "default", reason: "read_provision_failed" }); }
    }
    // One interval gate for everything a read carries forward: the default's sign-up and the agents created later.
    let due: boolean | undefined;
    const isDue = () => due ??= (provisioned ? false : resumeDue(owner.principal));
    // Agents the platform placed in the cloud at creation (cloud-agent-create.ts) whose switch waits for the controller.
    if (cloudAgents?.waiting(rows) && isDue()) {
      await recordHuman(owner);
      if (await cloudAgents.carryForward(owner, rows)) {
        rows = await read(owner, "agents", undefined);
        current = defaultAgent(rows);
      }
    }
    if (current && (current.answering === "local" || current.answering === "cloud" || current.runtime === "hermes") && cloudSignup) {
      if (outcomeOf(owner.principal) !== "placed" && isDue()) {
        await recordHuman(owner);
        const result = await cloudSignup.ensure(owner, current.principal as string, { timeoutMs: 3000 });
        remember(owner.principal, result);
        if (result.state === "cloud") {
          rows = await read(owner, "agents", undefined);
          current = defaultAgent(rows);
        }
      }
      const outcome = outcomeOf(owner.principal);
      if (outcome && current && Array.isArray(rows)) {
        rows = rows.map(row => row === current ? { ...row, cloud_signup: outcome } : row);
      }
    }
    return rows;
  }
  // An app proxy's identity (0150), provisioned for its owner as first sign-in provisions
  // the default agent, and only while SQL finds the owner's own ready link to an eligible
  // app. The client names no identity. An existing binding, whoever made it, is reused.
  async function provisionAppProxy(owner: DomainIdentity, appId: string, displayName: string) {
    let proxy = await call("matrix_app_proxy_provision_begin", { p_owner: owner.principal, p_app: appId });
    if (proxy?.state === "create") {
      if (typeof proxy.username !== "string") throw unavailable("store_unavailable");
      const user = await reservedUser("app", () => mas.agentUser(proxy.username, displayName));
      proxy = await call("matrix_app_proxy_provision_finish", { p_owner: owner.principal, p_app: appId,
        p_issuer: owner.issuer, p_mas_user: user.id, p_matrix_user: user.matrixUser });
    }
    if (proxy?.state !== "bound" || !uuid(proxy.agentPrincipal) || typeof proxy.matrixUser !== "string")
      throw unavailable("store_unavailable");
  }
  // Retiring is final. The agent's executors stop in the same transaction; their MAS
  // sessions are then revoked as DELETE /local-hermes would, at most 8 per call, and a
  // repeated DELETE continues. That is best effort: a session left behind cannot rotate
  // and expires within the hour.
  async function retireAgent(owner: DomainIdentity, assistantId: string) {
    const retired = await call("matrix_agent_retire", { p_owner: owner.principal, p_assistant: assistantId });
    if (!object(retired) || retired.status !== "retired" || !Array.isArray(retired.executors)
      || retired.executors.length > 8 || !retired.executors.every(uuid) || !Number.isSafeInteger(retired.knownPending)
      || Number(retired.knownPending) < retired.executors.length) throw unavailable("store_unavailable");
    const revoked = await Promise.allSettled(retired.executors.map((executorId) => enroll(owner, executorId, true)));
    return { id: assistantId, status: "retired",
      sessionCleanup: revoked.some((outcome) => outcome.status === "rejected") ? "unconfirmed"
        : Number(retired.knownPending) > retired.executors.length ? "pending" : "complete" };
  }
  const NO_COOKIE_OR_PRINCIPAL_STRINGS = new Set([
    "matrix-binding", "group-notice", "official-accounts", "chats", "recall",
    "agent-attribution", "public-agent-start", "agent-model-bootstrap",
  ]);
  const CLOUD_STRINGS = new Set([
    "cloud-status", "cloud-file-status", "cloud-disclosure", "cloud-trial", "cloud-funding",
    "cloud-enrollments", "cloud-stop", "cloud-file-grants", "drive-account", "cloud-workspaces",
  ]);
  const S1_GOOGLE_STRINGS = new Set(["google-connect", "google-status", "google-disconnect"]);
  const S1_GOOGLE_AGENT_ACTIONS = new Set(["google-token", "google-latch"]);
  const S1_HOME_ACTIONS = new Set([
    "home", "home-moves", "home-drain", "home-checkpoints", "home-readiness", "home-publications", "home-key",
    "home-checkpoint-archive", "home-owner", "home-owner-preflight", "home-owner-moves", "home-owner-progress",
    "home-catalogs", "home-catalog", "home-owner-model-choice", "home-owner-model-application",
    "home-model-application", "home-imports", "home-import",
  ]);
  const S1_MAC_JOB_ACTIONS = new Set(["job-snapshot", "job-fire", "job-occurrence", "job-grant"]);
  const S1_SWEEP_ACTIONS = new Set(["background-sweep", "background-sweep-executor"]);
  const S1_SOURCE_ACTIONS = new Set(["sources", "source-gates", "source-authority"]);
  const S1_GUEST_ACTIONS = new Set(["guests", "guests-intro"]);
  const S1_PEER_BOT_ACTIONS = new Set(["peer-bots", "peer-bots-accept", "peer-bots-revoke", "peer-bots-room"]);
  const S1_STRANGER_ACTIONS = new Set([
    "access-policy", "strangers", "strangers-approve", "strangers-block", "strangers-unblock",
    "contacts-block", "contacts-unblock", "contacts-blocks",
  ]);
  const S1_EXEC_POLICY_ACTIONS = new Set(["execution-policy", "execution-status"]);
  const S1_MODEL_CHOICE_ACTIONS = new Set(["models", "model-choice", "model-destinations", "model-daily-cap"]);
  const ALIAS_POST_ACTIONS = new Set(["claim", "rename", "contacts", "search", "invite", "accept"]);

  const handler = async (request: Request, resource: MatrixResource): Promise<Response> => {
    const started = performance.now();
    const headers: Record<string, string> = { "cache-control": "no-store", "content-type": "application/json", "x-content-type-options": "nosniff", "referrer-policy": "no-referrer", ...(browser ? { vary: "Origin" } : {}) };
    const withHeaders = (response: Response): Response => {
      for (const [key, value] of Object.entries(headers)) response.headers.set(key, value);
      return response;
    };
    const jsonOk = (body: unknown) => new Response(JSON.stringify(body), { status: 200, headers });
    const hasCookieOrPrincipal = () => request.headers.has("cookie") || request.headers.has("x-atum-principal");
    const requireNativeOnly = () => { if (browser || hasCookieOrPrincipal()) throw new MatrixAuthorityError(403); };
    const requireJson = (limit = 4096) => {
      if (request.headers.get("content-type") !== "application/json") throw new MatrixAuthorityError(400);
      return boundedJson(request, limit);
    };
    const requireGetNoQuery = async () => {
      if (request.method !== "GET" || new URL(request.url).search) throw new MatrixAuthorityError(400);
      await requireEmptyBody(request);
    };
    try {
      if (browser) {
        const cors = matrixBrowserHeaders(request, browser);
        if (!cors) throw new MatrixAuthorityError(403);
        Object.assign(headers, Object.fromEntries(cors));
        if (!matrixBrowserResourceAllowed(resource, request.method)) throw new MatrixAuthorityError(404);
      } else if (request.headers.has("origin")) throw new MatrixAuthorityError(403);
      const token = /^Bearer ([^\s]+)$/.exec(request.headers.get("authorization") ?? "")?.[1];
      const hasBearer = token !== undefined && token.length <= 16384;
      const isCompany = typeof resource === "object" && resource.kind === "company";
      if (isCompany && resource.action === "conversation-convert" && !hasBearer) throw new MatrixAuthorityError(401);
      if (((typeof resource === "string" && NO_COOKIE_OR_PRINCIPAL_STRINGS.has(resource))
        || isCompany || (typeof resource === "object" && resource.kind === "alias")) && hasCookieOrPrincipal())
        throw new MatrixAuthorityError(403);
      if (resource === "group-notice" && (request.method !== "POST" || new URL(request.url).search)) throw new MatrixAuthorityError(400);
      if (!hasBearer) throw new MatrixAuthorityError(401);
      if (resource === "matrix-binding") {
        if (config.matrixBindingEnabled !== true) throw new MatrixAuthorityError(404);
        const proof = await verifyMatrixBindingRequest(request, config, mas, {
          beforeMatrixIntrospection: async () => {
            if (request.method !== "POST" || new URL(request.url).search) throw new MatrixAuthorityError(400);
            await requireEmptyBody(request);
          },
        });
        return jsonOk(proof);
      }
      const matrixAuthorization = request.headers.get("x-atum-matrix-authorization");
      const identity = introspectedRequestIdentity(await mas.introspect(token), admission, token, matrixAuthorization);
      const supplementalMatrixToken = () => {
        const matrixToken = /^Bearer ([^\s]+)$/.exec(matrixAuthorization ?? "")?.[1];
        if (!matrixToken || matrixToken.length > 16384) throw new MatrixAuthorityError(401);
        return matrixToken;
      };
      const authenticatedDevice = async () => identity.combinedProof?.deviceId
        ?? currentMatrixDevice(await mas.introspect(supplementalMatrixToken()), identity.issuer, identity.subject);
      const freshIdentity = requiresFreshNamedIdentity(resource, request);
      const evictAfterMutation = request.method !== "GET";
      let preloadedMeAudience: "internal" | "public" | "lookup_failed" | undefined;
      let owner: DomainIdentity;
      if (resource === "me" && request.method === "GET" && !browser && mas.userProfile && mas.userMatrixId) {
        invalidateNamedIdentity(identity.issuer, identity.subject);
        const meReady = await call("matrix_me_read", { p_issuer: identity.issuer, p_subject: identity.subject });
        if (meReady?.legacy === true) {
          owner = (await lookupNamedIdentityUncached(identity)).resolved;
        } else if (meReady) {
          if ("state" in meReady && meReady.state !== "active") throw new MatrixAuthorityError(403);
          owner = meReady as DomainIdentity;
          if (meReady.audience === "internal" || meReady.audience === "public") {
            preloadedMeAudience = meReady.audience;
          } else {
            note("atum_matrix_beta_audience_unavailable", { reason: "invalid_response" });
            preloadedMeAudience = "lookup_failed";
          }
        } else {
          owner = (await resolveNamedIdentityAfterHandleMiss(identity)).resolved;
        }
      } else {
        owner = mas.userProfile && mas.userMatrixId
          ? await resolveNamedIdentity(identity, { fresh: freshIdentity })
          : (await call("matrix_resolve_principal", { p_issuer: identity.issuer, p_subject: identity.subject })) as DomainIdentity;
      }
      let sourceGateDevice: string | undefined;
      if (typeof resource === "object" && resource.kind === "agent" && (resource.action === "source-gates" || resource.action === "source-authority")
        && ((request.method === "PUT" && (identity.combinedProof || matrixAuthorization !== null)) || resource.action === "source-authority")) {
        sourceGateDevice = await authenticatedDevice();
      }
      const nativeTransport: MatrixNativeTransport = (
        (config.iosCombinedClientId !== undefined && identity.clientId === config.iosCombinedClientId)
        || (config.iosDomainClientId !== undefined && identity.clientId === config.iosDomainClientId)
      ) ? "ios" : "desktop";
      if (typeof resource === "object" && resource.kind === "app" && resource.action === "manifest")
        headers.vary = [headers.vary, "Atum-App-Launch-Profile", "Atum-App-Panel-Profile", "Atum-App-Manage-Profile", "Atum-App-Route-Review", PANEL_CONTEXT_NEGOTIATION_HEADER].filter(Boolean).join(", ");
      if (typeof resource === "object" && resource.kind === "app" && resource.action === "launch")
        headers.vary = [headers.vary, "Atum-App-Route-Review"].filter(Boolean).join(", ");

      // Declarative S1 owner sub-router (device services, google, home, sweeps, sources, guests, peer-bots, strangers, models, answering).
      const resolveS1 = (): (() => Promise<Response>) | null => {
        if (typeof resource === "string") {
          if (S1_GOOGLE_STRINGS.has(resource)) return () => {
            if (!s1!.google) throw new MatrixAuthorityError(503);
            return s1!.google(owner, request, resource as MatrixGoogleResource);
          };
          if (resource === "device-services") return () => s1!.deviceServices(owner, request, resource);
          if (resource === "agent-model-bootstrap") return () => {
            if (!s1!.agentModelBootstrap) throw unavailable("not_configured");
            return s1!.agentModelBootstrap(owner, request);
          };
          return null;
        }
        if (resource.kind === "device-service") return () => s1!.deviceServices(owner, request, resource);
        if (resource.kind !== "agent") return null;
        const { id, action } = resource;
        if (S1_GOOGLE_AGENT_ACTIONS.has(action)) return () => {
          if (!s1!.google) throw new MatrixAuthorityError(503);
          return s1!.google(owner, request, resource as MatrixGoogleResource);
        };
        if (action === "computer" || action.startsWith("browser-import-")) return async () => {
          if (!s1!.browserImport) throw unavailable("not_configured");
          await recordHuman(owner);
          return s1!.browserImport(owner, request, resource as MatrixBrowserImportResource);
        };
        if (S1_HOME_ACTIONS.has(action)) return async () => {
          if (!s1!.home) throw unavailable("not_configured");
          await recordHuman(owner);
          return s1!.home(owner, request, resource as MatrixAgentHomeResource, nativeTransport);
        };
        if (S1_MAC_JOB_ACTIONS.has(action)) return () => {
          if (!s1!.macJobs) throw unavailable("not_configured");
          return s1!.macJobs(owner, request, resource as MatrixMacJobResource);
        };
        if (S1_SWEEP_ACTIONS.has(action)) return async () => {
          await recordHuman(owner);
          return s1!.sweep(owner, request, resource as MatrixAgentSweepResource);
        };
        if (S1_SOURCE_ACTIONS.has(action)) return async () => {
          if (!s1!.sources) throw unavailable("not_configured");
          await recordHuman(owner);
          return s1!.sources(owner, request, resource as MatrixAgentSourcesResource, sourceGateDevice);
        };
        if (S1_GUEST_ACTIONS.has(action)) return async () => {
          if (!s1!.guests) throw unavailable("not_configured");
          if (action === "guests-intro") await recordHuman(owner);
          return s1!.guests(owner, request, id, action as "guests" | "guests-intro");
        };
        if (S1_PEER_BOT_ACTIONS.has(action)) return async () => {
          if (!s1!.peerBots) throw unavailable("not_configured");
          await recordHuman(owner);
          return s1!.peerBots(owner, request, id, action as any, "roomId" in resource ? resource.roomId : undefined);
        };
        if (S1_STRANGER_ACTIONS.has(action)) return async () => {
          if (!s1!.strangers) throw unavailable("not_configured");
          await recordHuman(owner);
          return s1!.strangers(owner, request, id, action as any, "sessionId" in resource ? resource.sessionId : undefined);
        };
        if (action === "answering") return () => s1!.answering(owner, request, id, (executorId) => enroll(owner, executorId, true));
        if (S1_EXEC_POLICY_ACTIONS.has(action)) return () => s1!.executionPolicy(owner, request, id, action as MatrixExecutionPolicyResource["action"]);
        if (S1_MODEL_CHOICE_ACTIONS.has(action)) return () => s1!.modelChoice(owner, request, id, action as MatrixManagedModelResource["action"]);
        if (action === "daily-cap-notice") return () => s1!.dailyCapNotice(owner, request, id);
        if (action === "service-status") return () => s1!.serviceStatus(owner, request, id);
        return null;
      };

      const handleAgentDefinition = async (res: MatrixAgentResource) => {
        if (!agentDefinitions) throw unavailable("not_configured");
        let input: unknown;
        if (request.method !== "GET") {
          if (res === "agents"
            || request.method !== (res === "agent-profiles" || (typeof res === "object" && res.action === "routines") ? "POST" : "PUT"))
            throw new MatrixAuthorityError(400);
          input = await requireJson(typeof res === "string" ? 262144
            : res.action === "skill" || res.action === "avatar" ? MAX_SKILL_BUNDLE_REQUEST_BYTES
            : res.action === "pet" || res.action === "presentation" ? 4096 : 262144);
        } else if (res === "agent-profiles") {
          throw new MatrixAuthorityError(400);
        }
        if (res === "agents" && request.method === "GET" && !browser) {
          const [timeZone, location, language, rows] = await Promise.all([
            reportRequestOwnerTimeZone(owner, request),
            reportRequestOwnerLocation(owner, request),
            reportRequestOwnerLanguage(owner, request),
            listAgents(owner, agentDefinitions),
          ]);
          if (timeZone?.outcome === "accepted") headers["Atum-Time-Zone-Ack"] = timeZone.zone;
          if (location?.outcome === "accepted") headers["Atum-Location-Ack"] = location.source;
          if (language?.outcome === "accepted") headers["Atum-Language-Ack"] = language.stored;
          return rows;
        }
        return agentDefinitions(owner, res, input);
      };

      const handleAppResource = async (res: "apps" | Extract<MatrixResource, { kind: "app" }>) => {
        let input: unknown = undefined;
        if (res === "apps" || res.action === "connection" || res.action === "manifest" || (res.action === "panel-link" && request.method === "GET")) {
          if (request.method !== "GET") throw new MatrixAuthorityError(400);
        } else {
          if (request.method !== "POST") throw new MatrixAuthorityError(400);
          input = await requireJson(4096);
        }
        if (res === "apps" || res.action === "manifest" || res.action === "launch" || res.action === "history" || res.action === "panel-link") {
          if (!appWorkspace) throw unavailable("not_configured");
          if (typeof res === "object" && (res.action === "panel-link" || res.action === "launch")) await recordHuman(owner);
          return appWorkspace(owner, res, input, request, nativeTransport);
        }
        if (!appLinks) throw unavailable("not_configured");
        const linked = await appLinks(owner, res as MatrixAppResource, input, nativeTransport);
        if (res.action !== "disconnect" || !appProxies) return linked;
        let cleanup: "complete" | "pending" | "unconfirmed" = "unconfirmed";
        try {
          const appId = await requireProxyAppId(appProxies, res.slug);
          const pending = await call("matrix_app_proxy_revocations", { p_owner: owner.principal, p_app: appId });
          if (!object(pending) || !Array.isArray(pending.executors) || pending.executors.length > 8
            || !pending.executors.every(uuid) || !Number.isSafeInteger(pending.knownPending)
            || !Number.isSafeInteger(pending.unknownPending) || Number(pending.knownPending) < pending.executors.length
            || Number(pending.unknownPending) < 0) throw unavailable("store_unavailable");
          const results = await Promise.allSettled(pending.executors.map((executorId) => enroll(owner, executorId, true, { id: appId, version: null })));
          cleanup = results.some((value) => value.status === "rejected") ? "unconfirmed"
            : Number(pending.unknownPending) > 0 || Number(pending.knownPending) > pending.executors.length ? "pending" : "complete";
        } catch {
          note("atum_matrix_cleanup_unconfirmed", { reason: "app_proxy_drain_failed" });
        }
        return { ...(object(linked) ? linked : {}), proxyCleanup: cleanup };
      };

      const dispatchCloud = async (res: MatrixCloudResource): Promise<Response> => {
        if (!cloud) throw unavailable("not_configured");
        return withHeaders(await cloud(owner, request, res));
      };
      const dispatchProviderConnections = async (res: MatrixProviderConnectionsResource): Promise<Response> => {
        requireNativeOnly();
        if (!s1?.providerConnections) throw unavailable("not_configured");
        return withHeaders(await s1.providerConnections(owner, request, res));
      };
      const dispatchChatGptRelay = async (res: MatrixChatGptRelayResource): Promise<Response> => {
        requireNativeOnly();
        if (!s1?.chatGptRelay) throw unavailable("not_configured");
        return withHeaders(await s1.chatGptRelay(owner, request, res));
      };

      // Declarative route table for string resources.
      const STRING_ROUTES: Record<string, () => Promise<unknown>> = {
        "end-device-session": async () => {
          requireNativeOnly();
          if (request.method !== "POST" || new URL(request.url).search) throw new MatrixAuthorityError(400);
          const input = EndOwnDeviceSessionRequestSchema.safeParse(await requireJson(4096));
          if (!input.success) throw new MatrixAuthorityError(400);
          const currentDeviceId = await authenticatedDevice();
          if (currentDeviceId === input.data.deviceId) throw new MatrixAuthorityError(409);
          if (!mas.endDeviceSession) throw unavailable("not_configured");
          await mas.endDeviceSession({ masUser: identity.subject, deviceId: input.data.deviceId, currentDeviceId });
          return EndOwnDeviceSessionResponseSchema.parse({ schemaVersion: 1, deviceId: input.data.deviceId, status: "ended" });
        },
        "pet-roaming": async () => {
          if (hasCookieOrPrincipal()) throw new MatrixAuthorityError(400);
          await requireGetNoQuery();
          const res = await call("matrix_pet_roaming_read", { p_owner: owner.principal });
          if (!object(res) || Object.keys(res).sort().join(",") !== "owner,petRoaming,revision" || res.owner !== owner.principal
            || !Number.isSafeInteger(res.revision) || Number(res.revision) < 0 || typeof res.petRoaming !== "boolean")
            throw unavailable("store_unavailable");
          return res;
        },
        "local-executor-capabilities": async () => {
          if (hasCookieOrPrincipal()) throw new MatrixAuthorityError(400);
          await requireGetNoQuery();
          const res = await call("matrix_local_executor_capabilities", { p_owner: owner.principal });
          if (!object(res) || Object.keys(res).sort().join(",") !== "hostDevice,protocol" || res.protocol !== 2 || res.hostDevice !== true)
            throw unavailable("store_unavailable");
          return res;
        },
        "provider-connections": () => dispatchProviderConnections("provider-connections"),
        "chatgpt-relay": () => dispatchChatGptRelay("chatgpt-relay"),
        "owner-location": async () => {
          requireNativeOnly();
          if (request.method === "GET") {
            await requireGetNoQuery();
            return validateOwnerLocation(await call("owner_location_read", { p_owner: owner.principal }), true);
          }
          if (request.method === "PUT") {
            const input = await requireJson(4096);
            if (!object(input) || Object.keys(input).length !== 1 || typeof input.enabled !== "boolean") throw new MatrixAuthorityError(400);
            return validateOwnerLocation(await call("owner_location_set_enabled", { p_owner: owner.principal, p_enabled: input.enabled }));
          }
          throw new MatrixAuthorityError(400);
        },
        me: async () => {
          if (request.method !== "GET") throw new MatrixAuthorityError(400);
          if (!object(owner) || owner.issuer !== identity.issuer || owner.subject !== identity.subject
            || !uuid(owner.principal) || owner.principal !== owner.principal.toLowerCase())
            throw unavailable("store_unavailable");
          const profile: DomainIdentity = { issuer: owner.issuer, subject: owner.subject, principal: owner.principal };
          if (browser) return profile;
          let audience: "internal" | "public" | "lookup_failed" = preloadedMeAudience ?? "lookup_failed";
          if (preloadedMeAudience === undefined) {
            try {
              const policy = await call("roster_policy_effective", { p_owner: owner.principal });
              if (!object(policy) || (policy.audience !== "internal" && policy.audience !== "public"))
                note("atum_matrix_beta_audience_unavailable", { reason: "invalid_response" });
              else audience = policy.audience;
            } catch { note("atum_matrix_beta_audience_unavailable", { reason: "lookup_failed" }); }
          }
          return evaluateMobileMeResponse({
            caller: "native",
            capabilitiesHeaderPresent: request.headers.get(WORK_PHONE_CAPABILITIES_HEADER) === WORK_PHONE_CAPABILITIES_HEADER_VALUE,
            flagEnabled: config.workPhoneEnabled ?? (process.env.ATUM_WORK_PHONE_ENABLED === "true"),
            audience,
            targetAudience: config.workPhoneAudience ?? (process.env.ATUM_WORK_PHONE_AUDIENCE === "public" ? "public" : "internal"),
            issuer: profile.issuer, subject: profile.subject, principal: profile.principal,
            revision: config.workPhoneCapabilitiesRevision ?? "cap-rev-1",
          });
        },
        "official-accounts": async () => {
          await requireGetNoQuery();
          if (!officialAccounts) throw unavailable("not_configured");
          return officialAccounts(owner);
        },
        chats: async () => {
          if (request.method !== "POST" || new URL(request.url).search || request.headers.get("content-type") !== "application/json")
            return new Response('{"error":"invalid"}', { status: 400, headers });
          if (!chats) throw unavailable("not_configured");
          let input: unknown;
          try { input = await boundedJson(request, 4096); } catch { return new Response('{"error":"invalid"}', { status: 400, headers }); }
          const answer = await chats({ principal: owner.principal, issuer: owner.issuer, masUser: owner.subject }, input, { route: "native", agent: request.headers.get("atum-agent") });
          return new Response(JSON.stringify(answer.body), { status: answer.status, headers: { ...headers, ...answer.headers } });
        },
        "agent-attribution": async () => {
          requireNativeOnly();
          if (!agentAttribution) throw unavailable("not_configured");
          await recordHuman(owner);
          return withHeaders(await agentAttribution(owner, request));
        },
        "public-agent-start": async () => {
          requireNativeOnly();
          if (!publicAgentStart) throw unavailable("not_configured");
          await recordHuman(owner);
          return withHeaders(await publicAgentStart(owner, request));
        },
        recall: async () => {
          if (request.method !== "POST" || new URL(request.url).search || request.headers.get("content-type") !== "application/json")
            return new Response('{"error":"invalid"}', { status: 400, headers });
          let input: unknown;
          try { input = await boundedJson(request, 16_384); } catch { return new Response('{"error":"invalid"}', { status: 400, headers }); }
          const parsed = ManagedRecallRequestSchema.safeParse(input);
          if (!parsed.success) return new Response('{"error":"invalid"}', { status: 400, headers });
          const rows = await call("matrix_agents_projection", { p_owner: owner.principal });
          if (!Array.isArray(rows)) throw unavailable("store_unavailable");
          const matches = rows.filter((row) => object(row) && row.agentPrincipal === parsed.data.agentPrincipal);
          if (matches.length === 0) throw new MatrixAuthorityError(403);
          if (matches.length !== 1 || !uuid(matches[0].id) || matches[0].status !== "active") throw unavailable("binding_invalid");
          if (!recall) throw unavailable("not_configured");
          const answer = await recall(owner, parsed.data.agentPrincipal, parsed.data, { route: "native", signal: request.signal });
          if (answer.status === 503) note("atum_matrix_503", { route: "recall", reason: "internal", ms: elapsedMs(started) });
          return new Response(JSON.stringify(answer.body), { status: answer.status, headers });
        },
        wallet: async () => {
          if (request.method !== "GET") throw new MatrixAuthorityError(400);
          await requireEmptyBody(request);
          if (!wallet) throw unavailable("not_configured");
          return wallet(owner, "wallet", new URL(request.url).searchParams, request.headers);
        },
        "wallet-history": async () => {
          if (request.method !== "GET") throw new MatrixAuthorityError(400);
          await requireEmptyBody(request);
          if (!wallet) throw unavailable("not_configured");
          return wallet(owner, "wallet-history", new URL(request.url).searchParams, request.headers);
        },
        "agent-lifecycle": async () => {
          if (!agentLifecycle || new URL(request.url).search) throw new MatrixAuthorityError(agentLifecycle ? 400 : 503);
          if (request.method === "GET") { await requireEmptyBody(request); return agentLifecycle.capability(owner); }
          if (request.method === "POST") return agentLifecycle.operation(owner, await requireJson(4096));
          throw new MatrixAuthorityError(400);
        },
        agents: async () => {
          if (request.method === "GET" && new URL(request.url).searchParams.get("catalog") === "open") {
            await requireEmptyBody(request);
            return call("matrix_open_agent_catalog", { p_owner: owner.principal });
          }
          if (request.method !== "POST") return handleAgentDefinition("agents");
          const input = await requireJson(4096);
          const keys = Object.keys(input).sort();
          const asked = keys.includes("disclosureVersion");
          const allowed = keys.every((key) => ["requestId", "displayName", "disclosureVersion", "hireConfirmed", "listingId"].includes(key))
            && keys.includes("requestId") && keys.includes("displayName");
          if (!object(input) || !allowed || !uuid(input.requestId) || typeof input.displayName !== "string"
            || (asked && !(Number.isSafeInteger(input.disclosureVersion) && Number(input.disclosureVersion) >= 1 && Number(input.disclosureVersion) <= 2 ** 31 - 1))
            || ("hireConfirmed" in input && typeof input.hireConfirmed !== "boolean")
            || ("listingId" in input && (typeof input.listingId !== "string" || input.listingId.length < 1 || input.listingId.length > 128)))
            throw new MatrixAuthorityError(400);
          if (input.listingId && !cloudAgents) throw new MatrixAuthorityError(503);
          const hireConfirmed = input.hireConfirmed === true;
          if (typeof input.listingId === "string") await call("matrix_open_agent_hire", {
            p_owner: owner.principal, p_request: input.requestId, p_listing: input.listingId,
            p_name: input.displayName, p_hire_confirmed: hireConfirmed });
          const plain = () => createMatrixAgent(owner, input.requestId as string, input.displayName as string, {
            rpc: call, mas, hireConfirmed,
            ...(typeof input.listingId === "string" ? { listingId: input.listingId } : {}),
            pending: reason => note("atum_matrix_provision_pending", { kind: "agent", reason }),
          });
          if (cloudAgents) await recordHuman(owner);
          return cloudAgents
            ? cloudAgents.create(owner, { requestId: input.requestId as string, displayName: input.displayName as string,
              disclosureVersion: input.disclosureVersion as number, hireConfirmed,
              ...(typeof input.listingId === "string" ? { listingId: input.listingId } : {}) }, plain)
            : plain();
        },
        "agent-profiles": () => handleAgentDefinition("agent-profiles"),
        apps: () => handleAppResource("apps"),
        assistant: async () => {
          const input = await requireJson(4096);
          const assistantBody = request.method === "POST" ? assistantInput(input) : undefined;
          if (!assistantBody) throw new MatrixAuthorityError(400);
          const [, , language] = await Promise.all([
            reportRequestOwnerTimeZone(owner, request),
            reportRequestOwnerLocation(owner, request),
            reportRequestOwnerLanguage(owner, request),
          ]);
          await recordHuman(owner);
          const res = await provisionAssistant(owner, assistantBody.disclosureVersion);
          if (language?.outcome === "accepted") headers["Atum-Language-Ack"] = language.stored;
          return res;
        },
        executor: async () => {
          const input = await requireJson(4096);
          if (!["POST", "DELETE"].includes(request.method) || !object(input) || !uuid(input.executorId)
            || !Object.keys(input).every(key => key === "executorId" || (request.method === "POST" && ["agentPrincipal", "hostDevice"].includes(key)))
            || (input.agentPrincipal !== undefined && !uuid(input.agentPrincipal))
            || (input.hostDevice !== undefined && (typeof input.hostDevice !== "string" || !/^[!-~]{1,255}$/.test(input.hostDevice))))
            throw new MatrixAuthorityError(400);
          const res = await enroll(owner, input.executorId, request.method === "DELETE", undefined,
            typeof input.agentPrincipal === "string" ? input.agentPrincipal : undefined,
            typeof input.hostDevice === "string" ? input.hostDevice : undefined);
          return request.method === "DELETE" ? new Response(null, { status: 204, headers }) : res;
        },
        "agent-identity": async () => {
          const input = await requireJson(4096);
          if (request.method !== "POST" || !object(input) || Object.keys(input).length !== 1 || !uuid(input.executorId))
            throw new MatrixAuthorityError(400);
          const binding = await activeExecutor(owner, input.executorId);
          const row = await call("matrix_agent_identity", { p_owner: owner.principal, p_executor: input.executorId });
          if (!object(row) || row.executorId !== input.executorId.toLowerCase() || row.agentPrincipal !== binding.agentPrincipal
            || !matrixUser(row.userId) || typeof row.deviceId !== "string" || typeof row.initializer !== "boolean")
            throw unavailable("binding_invalid");
          return { executorId: row.executorId, agentPrincipal: row.agentPrincipal, userId: row.userId,
            deviceId: row.deviceId, initializer: row.initializer };
        },
        lease: async () => {
          const input = await requireJson(4096);
          if (request.method !== "POST" || !leaseInput(input)) throw new MatrixAuthorityError(400);
          if (input.operation === "acquire") await activeExecutor(owner, input.executorId);
          return call("matrix_executor_lease", { p_owner: owner.principal, p_input: input });
        },
        "group-notice": async () => {
          const input = await requireJson(4096);
          if (request.method !== "POST" || !matrixGroupNoticeInput(input)) throw new MatrixAuthorityError(400);
          await activeExecutor(owner, input.executorId);
          return call("matrix_group_notice", { p_owner: owner.principal, p_input: input });
        },
        invocation: async () => {
          const input = await requireJson(4096);
          if (request.method !== "POST" || !invocationInput(input, true)) throw new MatrixAuthorityError(400);
          if (input.operation === "claim" || input.operation === "dispatch") await activeExecutor(owner, input.executorId as string);
          if (input.group !== undefined) {
            let capabilities: unknown;
            try { capabilities = await call("matrix_group_budget_capabilities", { p_owner: owner.principal }); }
            catch (error) {
              if (error instanceof MatrixAuthorityError && error.status !== 503) throw error;
              throw new MatrixAuthorityError(503, undefined, undefined, undefined, "group_budget_unavailable");
            }
            if (!object(capabilities) || capabilities.version !== 1)
              throw new MatrixAuthorityError(503, undefined, undefined, undefined, "group_budget_unavailable");
          }
          return input.operation !== "recover"
            ? call("matrix_invocation", { p_owner: owner.principal, p_input: input })
            : input.agentPrincipal === undefined
            ? call("matrix_invocation_result", { p_owner: owner.principal, p_room: input.roomId, p_event: input.eventId, p_request_hash: input.requestHash })
            : call("matrix_agent_invocation_result", { p_owner: owner.principal, p_agent: input.agentPrincipal,
              p_room: input.roomId, p_event: input.eventId, p_request_hash: input.requestHash });
        },
      };

      // Declarative route table for object resources keyed by `resource.kind`.
      const KIND_ROUTES: Record<string, (res: any) => Promise<unknown>> = {
        company: async (res: MatrixCompanyResource) => {
          if (!company) throw unavailable("not_configured");
          requireNativeOnly();
          if (res.action === "create" || res.action === "list") {
            try { await ensureAllowanceIdentity(owner); }
            catch (error) { await deferAllowanceIdentity(owner, error); }
          }
          return withHeaders(await company(owner, request, res));
        },
        alias: async (res: MatrixAliasResource) => {
          if (!aliases) throw unavailable("not_configured");
          let input: unknown;
          if (ALIAS_POST_ACTIONS.has(res.action)) {
            if (request.method !== "POST") throw new MatrixAuthorityError(400);
            input = await requireJson(res.action === "contacts" ? 16384 : 4096);
          } else {
            if (request.method !== "GET") throw new MatrixAuthorityError(400);
            await requireEmptyBody(request);
            const values: Record<string, string> = {};
            for (const [key, value] of new URL(request.url).searchParams) {
              if (Object.hasOwn(values, key)) throw new MatrixAuthorityError(400);
              values[key] = value;
            }
            input = values;
          }
          let recording: Promise<void> = Promise.resolve();
          try { return await aliases(owner, res, input, () => { recording = recordHuman(owner); }); }
          finally { await recording; }
        },
        "apple-purchases": async (res: AppleResource) => {
          headers["cache-control"] = "private, no-store";
          if (!apple) throw new MatrixAuthorityError(503, undefined, undefined, undefined, "unavailable");
          return apple(owner, request, res);
        },
        "proton-checkout": async (res: MatrixProtonCheckoutResource) => {
          if (!protonCheckout) throw unavailable("not_configured");
          return protonCheckout(owner, request, res);
        },
        store: async (res: MatrixStoreResource) => {
          if (!store) throw unavailable("not_configured");
          return store(owner, request, res);
        },
        pets: async (res: MatrixPetsResource) => {
          if (!pets) throw unavailable("not_configured");
          return pets(owner, request, res);
        },
        work: async (res: MatrixWorkPetResource) => {
          if (!pets) throw unavailable("not_configured");
          const action = res.action === "pet" ? "work_selection" : res.action === "pets" ? "work_catalog" : "work_visit";
          return pets(owner, request, { kind: "pets", action });
        },
        "cloud-enrollment": (res: MatrixCloudResource) => dispatchCloud(res),
        audience: async (res: MatrixAudienceResource) => {
          requireNativeOnly();
          if (!s1?.audience) throw unavailable("not_configured");
          return withHeaders(await s1.audience(owner, request, res));
        },
        "provider-connections": (res: MatrixProviderConnectionsResource) => dispatchProviderConnections(res),
        "chatgpt-relay": (res: MatrixChatGptRelayResource) => dispatchChatGptRelay(res),
        "app-bot": async (res: AppBotUserResource) => {
          if (!appBots) throw unavailable("not_configured");
          return appBots(owner, request, res, nativeTransport);
        },
        app: (res: Extract<MatrixResource, { kind: "app" }>) => handleAppResource(res),
        "app-proxy": async (res: MatrixAppProxyResource) => {
          if (!appProxies || !/^[a-z][a-z0-9_-]{0,63}$/.test(res.slug)) throw unavailable("not_configured");
          const input = await requireJson(res.action === "turn" ? 131072 : 4096);
          const revoke = res.action === "executor" && request.method === "DELETE";
          const recover = res.action === "invocation" && object(input) && input.operation === "recover";
          if (!revoke && !recover && !appProxies.enabled()) throw unavailable("not_configured");
          const appId = await requireProxyAppId(appProxies, res.slug);
          if (res.action === "turn") {
            if (request.method !== "POST" || !object(input) || Object.keys(input).length !== 3 || !uuid(input.invocationId)
              || typeof input.text !== "string" || !input.text.trim() || input.text.length > 20000
              || Buffer.from(input.text, "utf8").toString("utf8") !== input.text
              || !Array.isArray(input.mentionedUserIds) || input.mentionedUserIds.length < 1 || input.mentionedUserIds.length > 100
              || !input.mentionedUserIds.every((id: unknown) => typeof id === "string" && /^@[^:]+:.+$/.test(id)
                && id.length <= 1024 && Buffer.from(id, "utf8").toString("utf8") === id)) throw new MatrixAuthorityError(400);
            const approved = await appProxies.resolveVersion(res.slug);
            if (!approved || approved.appId !== appId) throw new MatrixAuthorityError(403);
            if (!appProxies.turn) throw unavailable("not_configured");
            request.signal.throwIfAborted();
            await activeParticipant(owner, "matrix_app_provider_mas_binding", { p_app: appId, p_invocation: input.invocationId });
            return appProxies.turn(owner, res.slug, approved,
              { invocationId: input.invocationId, text: input.text, mentionedUserIds: input.mentionedUserIds }, request.signal);
          }
          if (res.action === "executor") {
            if (!object(input) || !uuid(input.executorId)
              || (revoke ? Object.keys(input).length !== 1 : request.method !== "POST" || Object.keys(input).length !== 3
                || input.disclosureAccepted !== true || !uuid(input.appVersionId))) throw new MatrixAuthorityError(400);
            let version: string | null = null;
            if (!revoke) {
              const approved = await appProxies.resolveVersion(res.slug);
              if (!approved || approved.appId !== appId || approved.appVersionId !== input.appVersionId) throw new MatrixAuthorityError(403);
              version = approved.appVersionId;
              await provisionAppProxy(owner, appId, proxyDisplayName(approved.displayName, res.slug));
            }
            const enrolled = await enroll(owner, input.executorId, revoke, { id: appId, version });
            return revoke ? new Response(null, { status: 204, headers }) : enrolled;
          }
          if (request.method !== "POST" || !invocationInput(input)) throw new MatrixAuthorityError(400);
          const approved = recover ? null : await appProxies.resolveVersion(res.slug);
          if (!recover && approved?.appId !== appId) throw new MatrixAuthorityError(403);
          if (input.operation === "claim" || input.operation === "dispatch")
            await activeExecutor(owner, input.executorId as string, { p_app: appId });
          return recover
            ? call("matrix_app_invocation_result", { p_owner: owner.principal, p_app: appId,
              p_room: input.roomId, p_event: input.eventId, p_request_hash: input.requestHash })
            : call("matrix_app_invocation", { p_owner: owner.principal, p_app: appId, p_input: input, p_version: approved!.appVersionId });
        },
        agent: async (res: Extract<MatrixResource, { kind: "agent" }>) => {
          if (pets && res.action === "pet") return pets(owner, request, { kind: "pets", action: "selection", assistantId: res.id });
          if (res.action === "retire") {
            if (request.method !== "DELETE" || !uuid(res.id)) throw new MatrixAuthorityError(400);
            await requireEmptyBody(request);
            return retireAgent(owner, res.id);
          }
          if (res.action === "renew") {
            if (request.method !== "POST" || !uuid(res.id)) throw new MatrixAuthorityError(400);
            const input = await requireJson(1024);
            if (!object(input) || Object.keys(input).length !== 1 || !uuid(input.requestId)) throw new MatrixAuthorityError(400);
            return call("agent_hire_renew", { p_owner: owner.principal, p_assistant: res.id, p_idempotency_key: input.requestId });
          }
          return handleAgentDefinition(res as MatrixAgentResource);
        },
      };

      const s1Action = resolveS1();
      try {
        let outcome: unknown;
        if (s1Action) {
          if (!s1 || browser || hasCookieOrPrincipal()) throw new MatrixAuthorityError(s1 ? 403 : 503);
          return withHeaders(await s1Action());
        } else if (typeof resource === "string") {
          if (CLOUD_STRINGS.has(resource)) return await dispatchCloud(resource as MatrixCloudResource);
          if (!Object.hasOwn(STRING_ROUTES, resource)) throw new MatrixAuthorityError(400);
          outcome = await STRING_ROUTES[resource]!();
        } else {
          if (!Object.hasOwn(KIND_ROUTES, resource.kind)) throw new MatrixAuthorityError(400);
          outcome = await KIND_ROUTES[resource.kind]!(resource);
        }
        return outcome instanceof Response ? outcome : jsonOk(outcome);
      } finally {
        if (evictAfterMutation) invalidateNamedIdentity(identity.issuer, identity.subject);
      }
    } catch (error) {
      const status = error instanceof MatrixAuthorityError ? error.status : 503;
      // One structural line per 503: route, closed reason, milliseconds. Nothing from the request.
      const unavailableReason = status === 503 ? unavailableReasonOf(error) : undefined;
      if (status === 503) {
        const reason = error instanceof MatrixAuthorityError && error.reason ? error.reason : unavailableReason!;
        note("atum_matrix_503", { route: resourceRoute(resource), reason, ms: elapsedMs(started), ...failureFields(reason, masFailureOf(error)) });
      }
      // The Mac's executor routes publish the closed reason; the phone's routes keep the bare contract 503.
      const publish = status === 503 && publishesUnavailableReason(resource);
      const appleRoute = typeof resource === "object" && resource.kind === "apple-purchases";
      const bodyReason = appleRoute && status === 503 ? "unavailable"
        : error instanceof MatrixAuthorityError && error.reason && (publish || !isUnavailableReason(error.reason))
          ? error.reason : publish ? unavailableReason : undefined;
      return new Response(JSON.stringify({
        error: error instanceof MatrixAuthorityError && error.nameError ? error.nameError : `matrix_${status}`,
        ...(error instanceof MatrixAuthorityError && error.launchError ? { details: { launch_error: error.launchError } } : {}),
        ...(bodyReason ? { details: { reason: bodyReason,
          ...(error instanceof MatrixAuthorityError && error.refusalDetails ? error.refusalDetails : {}) } } : {}),
      }), { status, headers: { ...headers,
        ...(status === 429 && error instanceof MatrixAuthorityError && Number.isFinite(error.retryAfterSeconds)
          ? { "Retry-After": String(Math.max(1, Math.ceil(error.retryAfterSeconds!))) } : {}),
      } });
    }
  };
  domainHandlerIdentityCaches.set(handler, { invalidateNamedIdentity, clearNamedIdentityCache });
  return handler;
}

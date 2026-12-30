import type { MasAuthority } from './matrix-authority.ts';
import { companyStore, type CompanyStoreAction } from "./matrix-company-store.ts";
import { themeConflict, themeInput, themeRgb, themeSummary } from "./company-workspace-theme.ts";
import { readBoundedEmpty, readBoundedJson } from "./http-body.ts";
import {
  NO_STORE_JSON_HEADERS as companyHeaders,
  UUID_LOWER_RE as UUID,
  exactKeys as exact,
  isLowerUuid as uuid,
  isPlainObject as object,
} from "./http-guards.ts";
import { createHash, createHmac, randomBytes, randomUUID } from "node:crypto";

import {
  CompanyAdminSnapshot13ResponseSchema,
  CompanyAdminSnapshot110ResponseSchema,
  CompanyCapabilities110ResponseSchema,
  CompanyInvitationCreate110RequestSchema,
  CompanyInvitationCreate110ResponseSchema,
  CompanyInvitationMutation110ResponseSchema,
  CompanyInvitationResend110ResponseSchema,
  CompanyBoardCardSchema,
  CompanyAvatarSet17RequestSchema,
  CompanyAvatarSet17ResponseSchema,
  CompanyAdmittedChannelPage18ResponseSchema,
  CompanyCapabilities13ResponseSchema,
  CompanyChannelMemberPage18ResponseSchema,
  CompanyChannelAdmittedDirectory14ResponseSchema,
  CompanyChannelAdmittedSnapshot14Schema,
  CompanyChannelBrowse14ResponseSchema,
  CompanyChannelBrowse16ResponseSchema,
  CompanyChannelCommand15RequestSchema,
  CompanyChannelCommand15ResponseSchema,
  COMPANY_CHANNEL_COMMAND_PROFILE_HEADER,
  COMPANY_CHANNEL_COMMAND_PROFILE_VALUE,
  CompanyChannelCommand14RequestSchema,
  CompanyChannelCommand14ResponseSchema,
  CompanyChannelInvitation14ResponseSchema,
  CompanyChannelMembers14ResponseSchema,
  CompanyConversationDirectory15ResponseSchema,
  CompanyConversationPage18ResponseSchema,
  CompanyConversationHidden15RequestSchema,
  CompanyConversationHidden15ResponseSchema,
  CompanyConversationOpen15RequestSchema,
  CompanyConversationExpand15RequestSchema,
  CompanyConversationOpen15ResponseSchema,
  CompanyInvitationAdminAction13RequestSchema,
  CompanyInvitationCreate13RequestSchema,
  CompanyInvitationCreate13ResponseSchema,
  CompanyInvitationMutation13ResponseSchema,
  CompanyInvitationResend13RequestSchema,
  CompanyInvitationResend13ResponseSchema,
  CompanyInvitationSelfAction13RequestSchema,
  CompanyInvitationSelfDirectory16ResponseSchema,
  CompanyInvitationPage18ResponseSchema,
  CompanyInviteLinkCreateRequestSchema,
  CompanyInviteLinkCreateResponseSchema,
  CompanyInviteLinkListResponseSchema,
  CompanyInviteLinkPage18ResponseSchema,
  CompanyInviteLinkPreviewRequestSchema,
  CompanyInviteLinkPreviewResponseSchema,
  CompanyInviteLinkRedeemRequestSchema,
  CompanyInviteLinkRedeemResponseSchema,
  CompanyInviteLinkRevokeRequestSchema,
  CompanyInviteLinkRevokeResponseSchema,
  CompanyOwnershipTransfer13RequestSchema,
  CompanyOwnershipTransfer13ResponseSchema,
  COMPANY_POLICY_PROFILE_HEADER,
  COMPANY_INVITES_PROFILE_HEADER,
  COMPANY_WORK_CAPABILITY_HEADER,
  CompanyWorkCapabilitiesResponseSchema,
  evaluateCompanyCapabilitiesProfile,
  CompanyEmailInvitationStatus19ResponseSchema,
  CompanyInviteCapabilities2Schema,
  CompanyInviteCapabilities3Schema,
  CompanyInviteCapabilitiesSchema,
  CompanyMemberAdd112RequestSchema,
  CompanyMemberAdd112ResponseSchema,
  CompanyMemberAddReadiness112ResponseSchema,
  CompanyPolicyUpdate3RequestSchema,
  CompanyPolicyUpdate3ResponseSchema,
  CompanyAdminSnapshotPolicy3ResponseSchema,
  CompanyPolicyUpdate12RequestSchema,
  CompanyPolicyUpdate12ResponseSchema,
  CompanyAdminSnapshotPolicy12ResponseSchema,
  CompanyPolicyUpdate11RequestSchema,
  CompanyPolicyUpdate11ResponseSchema,
  CompanyAdminSnapshotPolicy11ResponseSchema,
  CompanyPolicyUpdate13RequestSchema,
  CompanyPolicyUpdate13ResponseSchema,
  CompanyRoleChange13RequestSchema,
  CompanyRoleChange13ResponseSchema,
  CompanyMemberPage18ResponseSchema,
  CompanyPublicChannelPage18ResponseSchema,
  CompanyWorkspaceCreate112RequestSchema,
  CompanyWorkspaceCreateBotResultSchema,
} from "@atum/protocol";

import { MatrixAuthorityError, type DomainIdentity, type MatrixRefusalReason, type Rpc } from "./matrix-authority.ts";
import {
  companyWorkRolloutEnabled,
  companyWorkTargetAudience,
  isCompanyWorkCallerEntitled,
} from "./company-work-config.ts";
import type { CompanyEmailInvitationService } from "./matrix-company-email-invitations.ts";
import { inviteLinkTokenDigest } from "./invite-link-digest.ts";
import type {
  CompanyAIFundingOptions,
  CompanyAIFundingRouteResource,
} from "./company-ai-funding.ts";

/**
 * C1's native company-workspace boundary. The Matrix-domain handler has already
 * authenticated the MAS token and resolved `owner`; this module never accepts an
 * actor, payer, room, generation, or Matrix identity from the client.
 */
import { teamSpaceWave2, type TeamSpaceWave2Action } from "./team-space-wave2.ts";

export type MatrixCompanyAction =
  | "list"
  | "read"
  | "create"
  | "invite"
  | "accept"
  | "remove-member"
  | "leave"
  | "create-project"
  | "project-member";

export type MatrixCompanyChannelAction =
  | "browse-channels"
  | "list-channels"
  | "read-channel"
  | "channel-members"
  | "create-channel"
  | "join-channel"
  | "leave-channel"
  | "invite-channel"
  | "accept-channel"
  | "decline-channel"
  | "cancel-channel"
  | "remove-channel-member"
  | "set-channel-visibility"
  | "update-channel-metadata"
  | "archive-channel"
  | "restore-channel"
  | "reserve-file"
  | "status-file"
  | "publish-file"
  | "download-file";

export type MatrixCompanyFundingAction = "wallet" | "funding";
export type MatrixCompanyFundingV2Action =
  | "wallet-v2"
  | "wallet-packs-v2"
  | "wallet-order-create-v2"
  | "wallet-order-v2"
  | "wallet-fund-v2";
export type MatrixCompanyAdministrationAction =
  | "company-capabilities"
  | "invitation-self-directory"
  | "admin-read"
  | "role-change"
  | "ownership-transfer"
  | "policy-update"
  | "invitation-create"
  | "invitation-accept"
  | "invitation-decline"
  | "invitation-cancel"
  | "invitation-resend"
  | "set-avatar"
  | "invite-link-create"
  | "invite-link-list"
  | "invite-link-revoke"
  | "invite-link-preview"
  | "invite-link-redeem"
  | "email-invitation-create"
  | "email-invitation-claim"
  | "email-invitation-status"
  | "member-add"
  | "member-add-readiness";
export type MatrixCompanyConversationAction = "conversation-directory" | "conversation-read"
  | "conversation-open" | "conversation-expand" | "conversation-hidden" | "conversation-convert";
export type MatrixCompanyFileV12Action = "reserve-file-v12" | "publish-file-v12" | "status-file-v12"
  | "download-grant-file-v12" | "preview-file-v12";
export type MatrixCompanyProjectAction = "project-sources" | "project-reader" | "project-brief"
  | "project-brief-correction" | "project-brain-task";
export type MatrixCompanyBoardAction = "board-list" | "board-revision" | "board-card"
  | "board-activity" | "board-search" | "board-command" | "board-execution-capability" | "board-executions";
export type MatrixCompanyAIAction =
  | "company-ai-profile"
  | "private-cos-profile"
  | "company-bot-profile"
  | "company-bot-handle"
  | "company-bot-handle-check"
  | "company-ai-view"
  | "company-ai-configure"
  | "company-ai-stop";
export type MatrixCompanyPrivateCosAction = "private-cos-view" | "private-cos-ensure"
  | "private-cos-receipt" | "private-cos-stop" | "private-cos-budget" | "private-cos-spend";
export type MatrixCompanyOnboardingAction = "onboarding-status" | "onboarding-retry";

export interface MatrixCompanyResource {
  kind: "company";
  action: MatrixCompanyAction | MatrixCompanyFundingAction | MatrixCompanyChannelAction | MatrixCompanyProjectAction
    | MatrixCompanyAdministrationAction | MatrixCompanyConversationAction | MatrixCompanyFileV12Action
    | MatrixCompanyFundingV2Action | MatrixCompanyBoardAction | MatrixCompanyAIAction
    | MatrixCompanyPrivateCosAction | MatrixCompanyOnboardingAction | CompanyStoreAction | TeamSpaceWave2Action | "workspace-theme";
  scheduledPostId?: string;
  id?: string;
  storeId?: string;
  projectId?: string;
  channelId?: string;
  fileId?: string;
  cardId?: string;
  invitationId?: string;
  linkId?: string;
  conversationId?: string;
  requestId?: string;
  orderId?: string;
  taskId?: string;
}

export type MatrixCompanyWorkspace = (
  owner: DomainIdentity,
  request: Request,
  resource: MatrixCompanyResource,
) => Promise<Response>;

export interface CompanyFundingV2Configuration {
  enabled(): boolean;
  options(owner: DomainIdentity): CompanyAIFundingOptions;
}

export interface CompanyBoardConfiguration {
  enabled(): boolean;
  executionEnabled?(): boolean;
}

export interface CompanyAIConfiguration {
  enabled(): boolean;
}
export interface CompanyPrivateCosConfiguration {
  enabled(): boolean;
}

const COMPANY_ROLES = new Set(["admin", "member"]);
const MEMBER_STATES = new Set(["invited", "active", "revoking", "removed"]);

type ObjectValue = Record<string, unknown>;
const printableTrimmed = (value: unknown): value is string =>
  typeof value === "string" && value.length >= 1 && value.length <= 120 && value.trim() === value
  && !/[\u0000-\u001F\u007F]/.test(value) && Buffer.from(value, "utf8").toString("utf8") === value;
const channelDisplayName = (value: unknown): value is string =>
  typeof value === "string" && [...value].length >= 1 && [...value].length <= 80 && value.trim() === value
  && !/[\u0000-\u001F\u007F]/.test(value) && Buffer.from(value, "utf8").toString("utf8") === value;
const safeInteger = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value);
const digest = (token: string) => createHash("sha256").update(token).digest("hex");

function fail(status: 400 | 503 = 503): never {
  throw new MatrixAuthorityError(status);
}

function company(value: unknown): { id: string; displayName: string; role: "admin" | "member"; authorityGeneration: number } {
  if (!object(value) || !exact(value, ["id", "displayName", "role", "authorityGeneration"])
    || !uuid(value.id) || !printableTrimmed(value.displayName) || !COMPANY_ROLES.has(value.role as string)
    || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1) fail();
  return {
    id: value.id,
    displayName: value.displayName,
    role: value.role as "admin" | "member",
    authorityGeneration: value.authorityGeneration,
  };
}

function invitation(value: unknown): { id: string; companyId: string; displayName: string; role: "admin" | "member" } {
  if (!object(value) || !exact(value, ["id", "companyId", "displayName", "role"])
    || !uuid(value.id) || !uuid(value.companyId) || !printableTrimmed(value.displayName)
    || !COMPANY_ROLES.has(value.role as string)) fail();
  return { id: value.id, companyId: value.companyId, displayName: value.displayName, role: value.role as "admin" | "member" };
}

function member(value: unknown): { principal: string; role: "admin" | "member"; state: "invited" | "active" | "revoking" | "removed" } {
  if (!object(value) || !exact(value, ["principal", "role", "state"])
    || !uuid(value.principal) || !COMPANY_ROLES.has(value.role as string) || !MEMBER_STATES.has(value.state as string)) fail();
  return {
    principal: value.principal,
    role: value.role as "admin" | "member",
    state: value.state as "invited" | "active" | "revoking" | "removed",
  };
}

function project(value: unknown): { id: string; displayName: string; memberPrincipals: string[]; collaboration: "not_provisioned" } {
  if (!object(value) || !exact(value, ["id", "displayName", "memberPrincipals", "collaboration"])
    || !uuid(value.id) || !printableTrimmed(value.displayName) || !Array.isArray(value.memberPrincipals)
    || value.memberPrincipals.length > 100 || !value.memberPrincipals.every(uuid)
    || new Set(value.memberPrincipals).size !== value.memberPrincipals.length
    || value.collaboration !== "not_provisioned") fail();
  return {
    id: value.id,
    displayName: value.displayName,
    memberPrincipals: [...value.memberPrincipals],
    collaboration: "not_provisioned",
  };
}

function listResult(value: unknown) {
  if (!object(value) || !exact(value, ["schemaVersion", "companies", "invitations"])
    || value.schemaVersion !== 1 || !Array.isArray(value.companies) || !Array.isArray(value.invitations)
    || value.companies.length > 100 || value.invitations.length > 100) fail();
  const companies = value.companies.map(company);
  const invitations = value.invitations.map(invitation);
  if (new Set(companies.map(item => item.id)).size !== companies.length
    || new Set(invitations.map(item => item.id)).size !== invitations.length) fail();
  return { schemaVersion: 1 as const, companies, invitations };
}

function snapshot(value: unknown, expectedCompany: string | undefined) {
  if (!object(value) || !exact(value, ["schemaVersion", "company", "members", "projects"])
    || value.schemaVersion !== 1 || !Array.isArray(value.members) || !Array.isArray(value.projects)
    || value.members.length > 100 || value.projects.length > 100) fail();
  const currentCompany = company(value.company);
  if (expectedCompany !== undefined && currentCompany.id !== expectedCompany) fail();
  const members = value.members.map(member);
  const projects = value.projects.map(project);
  if (new Set(members.map(item => item.principal)).size !== members.length
    || new Set(projects.map(item => item.id)).size !== projects.length) fail();
  if (currentCompany.role === "member" && members.some(item => item.state !== "active")) fail();
  const active = new Set(members.filter(item => item.state === "active").map(item => item.principal));
  if (projects.some(item => item.memberPrincipals.some(principal => !active.has(principal)))) fail();
  return { schemaVersion: 1 as const, company: currentCompany, members, projects };
}

function removalAcknowledgement(value: unknown, companyId: string, memberPrincipal: string) {
  if (!object(value) || !exact(value, ["schemaVersion", "companyId", "memberPrincipal", "state", "authorityGeneration"])
    || value.schemaVersion !== 1 || value.companyId !== companyId || value.memberPrincipal !== memberPrincipal
    || value.state !== "revoking" || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1) fail();
  return {
    schemaVersion: 1 as const,
    companyId,
    memberPrincipal,
    state: "revoking" as const,
    authorityGeneration: value.authorityGeneration,
  };
}

const COMPANY_WIRE_HEADER = "Atum-Company-Wire";
const COMPANY_WIRE_V11 = "1.1";
const COMPANY_WIRE_V111 = "1.11";
const COMPANY_WIRE_V112 = "1.12";
const COMPANY_VERSIONED_ACTIONS: ReadonlySet<string> = new Set<MatrixCompanyAction>([
  "list", "read", "create", "invite", "accept", "remove-member", "leave", "create-project", "project-member",
]);
const COMPANY_CHANNEL_ACTIONS = ["browse-channels", "list-channels", "read-channel", "channel-members",
  "create-channel", "join-channel", "leave-channel", "invite-channel", "accept-channel", "decline-channel",
  "cancel-channel", "remove-channel-member", "update-channel-metadata", "set-channel-visibility",
  "archive-channel", "restore-channel"];
const COMPANY_VERSIONED_SET: ReadonlySet<string> = new Set<string>([
  ...COMPANY_VERSIONED_ACTIONS, ...COMPANY_CHANNEL_ACTIONS,
]);
const LEGACY_COMPANY_REFUSALS: ReadonlySet<MatrixRefusalReason> = new Set<MatrixRefusalReason>([
  "invite_target_unavailable", "invite_lookup_limited", "company_creation_closed", "last_admin",
]);
const COMPANY_LEAVE_111_REFUSALS: ReadonlySet<MatrixRefusalReason> = new Set<MatrixRefusalReason>([
  ...LEGACY_COMPANY_REFUSALS,
  "company_wallet_not_empty",
]);
const TEAM_SPACE_REFUSALS: ReadonlySet<MatrixRefusalReason> = new Set<MatrixRefusalReason>([
  "invite_link_unavailable", "invite_link_limit_reached", "invite_link_rate_limited",
  "email_invite_denied", "email_invite_claim_required", "email_invite_capacity", "email_invite_limited",
  "member_add_limited", "email_invite_identity_unavailable", "email_invite_verification_unavailable",
  "owner_transfer_required", "owner_generation_conflict", "role_change_forbidden",
  "owner_target_unavailable", "invitation_unavailable", "invitation_terminal",
  "invitation_expired", "invitation_changed_input",
  "channel_unavailable", "channel_invitation_unavailable", "channel_not_admitted",
  "channel_creation_restricted", "channel_visibility_immutable", "default_channel_protected",
  "channel_archived", "channel_name_conflict", "admission_generation_conflict",
  "channel_limit_reached",
  "conversation_unavailable", "participant_unavailable", "participant_limit",
  "participant_set_conflict", "admission_epoch_conflict", "conversation_read_only",
  "conversation_limit_reached",
]);
const TEAM_SPACE_ACTIONS: ReadonlySet<string> = new Set<MatrixCompanyAdministrationAction>([
  "company-capabilities", "invitation-self-directory", "admin-read", "role-change", "ownership-transfer", "policy-update",
  "invitation-create", "invitation-accept", "invitation-decline", "invitation-cancel", "invitation-resend",
  "invite-link-create", "invite-link-list", "invite-link-revoke", "invite-link-preview", "invite-link-redeem", "set-avatar",
  "email-invitation-create", "email-invitation-claim", "email-invitation-status", "member-add", "member-add-readiness",
]);
/** The administration routes 1.10 reselects; every other route stays closed on 1.10. */
const INVITATION_110_ACTIONS: ReadonlySet<string> = new Set<MatrixCompanyAdministrationAction>([
  "admin-read", "invitation-create", "invitation-accept", "invitation-decline", "invitation-cancel", "invitation-resend",
]);
const MEMBER_REF = /^[A-Za-z0-9_-]{43}$/;
const HANDLE = /^[a-z][a-z0-9_]{2,31}$/;
const AVATAR_URI = /^mxc:\/\/[A-Za-z0-9._-]{1,255}\/[A-Za-z0-9_-]{1,255}$/;
const PAGE_CURSOR = /^[A-Za-z0-9_-]{1,512}$/;

type CompanyCollection18 = "members" | "invitations" | "invite_links" | "public_channels"
  | "admitted_channels" | "channel_members" | "conversations";
interface CompanyPageCursor18 {
  v: 1;
  collection: CompanyCollection18;
  companyId: string;
  channelId: string | null;
  rank: 0 | 1;
  createdAt: string;
  id: string;
}

function decodePageCursor18(value: string | null, collection: CompanyCollection18,
  companyId: string, channelId: string | null): CompanyPageCursor18 | null {
  if (value === null) return null;
  if (!PAGE_CURSOR.test(value)) fail(400);
  try {
    const parsed: unknown = JSON.parse(Buffer.from(value, "base64url").toString("utf8"));
    if (!object(parsed) || !exact(parsed, ["v", "collection", "companyId", "channelId", "rank", "createdAt", "id"])
      || parsed.v !== 1 || parsed.collection !== collection || parsed.companyId !== companyId
      || parsed.channelId !== channelId || ![0, 1].includes(parsed.rank as number)
      || typeof parsed.createdAt !== "string" || !Number.isFinite(Date.parse(parsed.createdAt)) || !uuid(parsed.id)) fail(400);
    return parsed as unknown as CompanyPageCursor18;
  } catch (error) {
    if (error instanceof MatrixAuthorityError) throw error;
    fail(400);
  }
}

function pageParameters18(request: Request, collection: CompanyCollection18,
  companyId: string, channelId: string | null, administration = false) {
  const url = new URL(request.url);
  const allowed = new Set(["cursor", "limit", ...(administration ? ["collection"] : [])]);
  if ([...url.searchParams.keys()].some(key => !allowed.has(key))
    || url.searchParams.getAll("cursor").length > 1 || url.searchParams.getAll("limit").length > 1
    || administration && (url.searchParams.getAll("collection").length !== 1
      || url.searchParams.get("collection") !== collection)) fail(400);
  const limitText = url.searchParams.get("limit");
  const limit = limitText === null ? 100 : Number(limitText);
  if (!Number.isSafeInteger(limit) || limit < 1 || limit > 100 || limitText !== null && String(limit) !== limitText) fail(400);
  return { cursor: decodePageCursor18(url.searchParams.get("cursor"), collection, companyId, channelId), limit };
}

function encodePageCursor18(value: unknown, collection: CompanyCollection18,
  companyId: string, channelId: string | null): string | null {
  if (value === null) return null;
  if (!object(value) || !exact(value, ["rank", "createdAt", "id"])
    || ![0, 1].includes(value.rank as number) || typeof value.createdAt !== "string"
    || !Number.isFinite(Date.parse(value.createdAt)) || !uuid(value.id)) fail();
  return Buffer.from(JSON.stringify({ v: 1, collection, companyId, channelId,
    rank: value.rank, createdAt: value.createdAt, id: value.id }), "utf8").toString("base64url");
}

async function companyCollectionPage18(owner: DomainIdentity, request: Request, rpc: Rpc,
  companyId: string, channelId: string | null, collection: CompanyCollection18,
  schema: { safeParse(value: unknown): { success: true; data: unknown } | { success: false } },
  administration = false): Promise<Response> {
  const { cursor, limit } = pageParameters18(request, collection, companyId, channelId, administration);
  const raw = await rpc("company_workspace_list_v18", {
    p_actor: owner.principal, p_collection: collection, p_company: companyId, p_channel: channelId,
    p_after_rank: cursor?.rank ?? null, p_after_created_at: cursor?.createdAt ?? null,
    p_after_id: cursor?.id ?? null, p_limit: limit,
  });
  if (!object(raw) || !exact(raw, ["schemaVersion", "collection", "items", "nextCursor"])
    || raw.schemaVersion !== 9 || raw.collection !== collection || !Array.isArray(raw.items)
    || raw.items.length > limit) fail();
  return teamSpaceReply(protocol(schema, { ...raw,
    nextCursor: encodePageCursor18(raw.nextCursor, collection, companyId, channelId),
  }));
}

const memberRef = (value: unknown): value is string => typeof value === "string" && MEMBER_REF.test(value);
const handle = (value: unknown): value is string => typeof value === "string" && HANDLE.test(value);
const profileName = (value: unknown): value is string => printableTrimmed(value) && [...value].length <= 120;
const nullable = <T>(value: unknown, check: (candidate: unknown) => candidate is T): boolean =>
  value === null || check(value);

function member11(value: unknown) {
  if (!object(value) || !memberRef(value.memberRef) || !COMPANY_ROLES.has(value.role as string)) fail();
  if (value.state === "removed") {
    if (!exact(value, ["memberRef", "role", "state", "self", "handle", "displayName"])
      || value.self !== false || value.handle !== null || value.displayName !== null) fail();
    return { memberRef: value.memberRef, role: value.role as "admin" | "member", state: "removed" as const,
      self: false, handle: null, displayName: null };
  }
  const keys = ["memberRef", "role", "state", "self", "handle", "displayName"];
  if (!exact(value, value.avatarUri === undefined ? keys : [...keys, "avatarUri"])
    || !["invited", "active", "revoking"].includes(String(value.state))
    || typeof value.self !== "boolean"
    || !nullable(value.handle, handle) || !nullable(value.displayName, profileName)
    || value.avatarUri !== undefined
      && (typeof value.avatarUri !== "string" || !AVATAR_URI.test(value.avatarUri))) fail();
  return { memberRef: value.memberRef, role: value.role as "admin" | "member",
    state: value.state as "invited" | "active" | "revoking", self: value.self,
    handle: value.handle as string | null, displayName: value.displayName as string | null,
    ...(value.avatarUri === undefined ? {} : { avatarUri: value.avatarUri as string }) };
}

function inviter11(value: unknown) {
  if (!object(value) || !exact(value, ["handle", "displayName"])
    || !nullable(value.handle, handle) || !nullable(value.displayName, profileName)) fail();
  return { handle: value.handle as string | null, displayName: value.displayName as string | null };
}

function invitation11(value: unknown) {
  if (!object(value) || !exact(value, ["id", "companyId", "displayName", "role", "inviter"])
    || !uuid(value.id) || !uuid(value.companyId) || !printableTrimmed(value.displayName)
    || !COMPANY_ROLES.has(value.role as string)) fail();
  return { id: value.id, companyId: value.companyId, displayName: value.displayName,
    role: value.role as "admin" | "member", inviter: inviter11(value.inviter) };
}

function project11(value: unknown) {
  if (!object(value) || !exact(value, ["id", "displayName", "memberRefs", "collaboration"])
    || !uuid(value.id) || !printableTrimmed(value.displayName) || !Array.isArray(value.memberRefs)
    || value.memberRefs.length > 100 || !value.memberRefs.every(memberRef)
    || new Set(value.memberRefs).size !== value.memberRefs.length
    || value.collaboration !== "not_provisioned") fail();
  return { id: value.id, displayName: value.displayName, memberRefs: [...value.memberRefs],
    collaboration: "not_provisioned" as const };
}

function list11(value: unknown) {
  if (!object(value) || !exact(value, ["schemaVersion", "companies", "invitations", "canCreate"])
    || value.schemaVersion !== 2 || !Array.isArray(value.companies) || !Array.isArray(value.invitations)
    || value.companies.length > 100 || value.invitations.length > 100
    || typeof value.canCreate !== "boolean") fail();
  const companies = value.companies.map(company);
  const invitations = value.invitations.map(invitation11);
  if (new Set(companies.map(item => item.id)).size !== companies.length
    || new Set(invitations.map(item => item.id)).size !== invitations.length) fail();
  return { schemaVersion: 2 as const, companies, invitations, canCreate: value.canCreate };
}

function snapshot11(value: unknown, expectedCompany: string | undefined) {
  if (!object(value) || !exact(value, ["schemaVersion", "company", "members", "projects", "defaultChannelId"])
    || value.schemaVersion !== 2 || !Array.isArray(value.members) || !Array.isArray(value.projects)
    || value.members.length < 1 || value.members.length > 100 || value.projects.length > 100
    || !nullable(value.defaultChannelId, uuid)) fail();
  const current = company(value.company);
  if (expectedCompany !== undefined && current.id !== expectedCompany) fail();
  const members = value.members.map(member11);
  const projects = value.projects.map(project11);
  if (new Set(members.map(item => item.memberRef)).size !== members.length
    || new Set(projects.map(item => item.id)).size !== projects.length) fail();
  if (current.role === "member" && members.some(item => item.state !== "active")) fail();
  const active = new Set(members.filter(item => item.state === "active").map(item => item.memberRef));
  if (projects.some(item => item.memberRefs.some(ref => !active.has(ref)))) fail();
  return { schemaVersion: 2 as const, company: current, members, projects,
    defaultChannelId: value.defaultChannelId as string | null };
}

function removal11(value: unknown, companyId: string, expectedRef: string) {
  if (!object(value) || !exact(value, ["schemaVersion", "companyId", "memberRef", "state", "authorityGeneration"])
    || value.schemaVersion !== 2 || value.companyId !== companyId || value.memberRef !== expectedRef
    || !["revoking", "removed"].includes(String(value.state))
    || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1) fail();
  return { schemaVersion: 2 as const, companyId, memberRef: expectedRef,
    state: value.state as "revoking" | "removed", authorityGeneration: value.authorityGeneration };
}

function leave11(value: unknown, companyId: string) {
  if (!object(value) || !exact(value, ["schemaVersion", "companyId", "state", "retired", "authorityGeneration"])
    || value.schemaVersion !== 2 || value.companyId !== companyId
    || !["revoking", "removed"].includes(String(value.state)) || typeof value.retired !== "boolean"
    || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1) fail();
  return { schemaVersion: 2 as const, companyId, state: value.state as "revoking" | "removed",
    retired: value.retired, authorityGeneration: value.authorityGeneration };
}

function sentinel(value: unknown): "invite_target_unavailable" | null {
  return object(value) && exact(value, ["schemaVersion", "error"]) && value.schemaVersion === 2
    && value.error === "invite_target_unavailable" ? "invite_target_unavailable" : null;
}

function mutationInput11(action: MatrixCompanyAction, value: ObjectValue): ObjectValue {
  if (!uuid(value.requestId)) fail(400);
  if (action === "invite") {
    if (!exact(value, ["requestId", "memberHandle", "role"]) || typeof value.memberHandle !== "string"
      || !/^@?[A-Za-z][A-Za-z0-9_]{2,31}$/.test(value.memberHandle)
      || Buffer.byteLength(value.memberHandle, "utf8") > 33 || !COMPANY_ROLES.has(value.role as string)) fail(400);
  } else if (action === "remove-member") {
    if (!exact(value, ["requestId", "memberRef"]) || !memberRef(value.memberRef)) fail(400);
  } else if (action === "leave") {
    if (!exact(value, ["requestId"])) fail(400);
  } else if (action === "project-member") {
    if (!exact(value, ["requestId", "projectId", "memberRef", "included"])
      || !uuid(value.projectId) || !memberRef(value.memberRef) || typeof value.included !== "boolean") fail(400);
  } else if (action === "create" || action === "create-project") {
    if (!exact(value, ["requestId", "displayName"]) || !printableTrimmed(value.displayName)) fail(400);
  } else if (action === "accept") {
    if (!exact(value, ["requestId", "invitationId"]) || !uuid(value.invitationId)) fail(400);
  } else fail(400);
  return value;
}

interface CompanyChannel {
  id: string;
  companyId: string;
  displayName: string;
  visibility: "company";
  state: "provisioning" | "active" | "archived";
  projectId: string | null;
  authorityGeneration: number;
  channelGeneration: number;
}

interface CompanyChannelSnapshot {
  schemaVersion: 1;
  channel: CompanyChannel;
  memberPrincipals: string[];
  room: { state: "not_provisioned" | "provisioning" | "reconciling" | "failed"; roomId: null }
    | { state: "ready"; roomId: string };
}

interface CompanyChannel11 extends CompanyChannel {
  systemKey?: "default";
}

interface CompanyChannelSnapshot11 {
  schemaVersion: 2;
  channel: CompanyChannel11;
  memberCount: number;
  room: { state: "not_provisioned" | "provisioning" | "reconciling" | "failed"; roomId: null }
    | { state: "ready"; roomId: string };
}

function channel11(value: unknown, companyId: string, channelId?: string): CompanyChannel11 {
  if (!object(value) || !["id", "companyId", "displayName", "visibility", "state", "projectId",
    "authorityGeneration", "channelGeneration"].every(key => key in value)
    || Object.keys(value).some(key => !["id", "companyId", "displayName", "visibility", "state", "projectId",
      "authorityGeneration", "channelGeneration", "systemKey"].includes(key))
    || !uuid(value.id) || value.companyId !== companyId || !channelDisplayName(value.displayName)
    || value.visibility !== "company" || !["provisioning", "active", "archived"].includes(String(value.state))
    || value.projectId !== null && !uuid(value.projectId)
    || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1
    || !safeInteger(value.channelGeneration) || value.channelGeneration < 1) fail();
  if (value.systemKey !== undefined && value.systemKey !== "default") fail();
  const base = value as unknown as CompanyChannel;
  if (channelId !== undefined && base.id !== channelId) fail();
  return value.systemKey === "default" ? { ...base, systemKey: "default" } : base;
}

function channelSnapshot11(value: unknown, companyId: string, channelId?: string): CompanyChannelSnapshot11 {
  if (!object(value) || !exact(value, ["schemaVersion", "channel", "memberCount", "room"])
    || value.schemaVersion !== 2 || !safeInteger(value.memberCount)
    || value.memberCount < 1 || value.memberCount > 100
    || !object(value.room) || !exact(value.room, ["state", "roomId"])) fail();
  const current = channel11(value.channel, companyId, channelId);
  if (value.room.state === "ready") {
    if (typeof value.room.roomId !== "string" || !/^![!-9;-~]{1,255}:[!-~]{1,255}$/.test(value.room.roomId)) fail();
  } else if (!["not_provisioned", "provisioning", "reconciling", "failed"].includes(String(value.room.state))
    || value.room.roomId !== null) fail();
  return { schemaVersion: 2 as const, channel: current, memberCount: value.memberCount,
    room: value.room as CompanyChannelSnapshot11["room"] };
}

function channel(value: unknown, companyId: string): CompanyChannel {
  if (!object(value) || !exact(value, ["id", "companyId", "displayName", "visibility", "state", "projectId",
    "authorityGeneration", "channelGeneration"]) || !uuid(value.id) || value.companyId !== companyId
    || !channelDisplayName(value.displayName) || value.visibility !== "company"
    || !["provisioning", "active", "archived"].includes(String(value.state))
    || value.projectId !== null && !uuid(value.projectId)
    || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1
    || !safeInteger(value.channelGeneration) || value.channelGeneration < 1) fail();
  return value as unknown as CompanyChannel;
}

function channelSnapshot(value: unknown, companyId: string, channelId?: string): CompanyChannelSnapshot {
  if (!object(value) || !exact(value, ["schemaVersion", "channel", "memberPrincipals", "room"])
    || value.schemaVersion !== 1 || !Array.isArray(value.memberPrincipals) || value.memberPrincipals.length < 1
    || value.memberPrincipals.length > 100
    || !value.memberPrincipals.every(uuid) || new Set(value.memberPrincipals).size !== value.memberPrincipals.length
    || !object(value.room) || !exact(value.room, ["state", "roomId"])) fail();
  const current = channel(value.channel, companyId);
  if (channelId !== undefined && current.id !== channelId) fail();
  if (value.room.state === "ready") {
    if (typeof value.room.roomId !== "string" || !/^![!-9;-~]{1,255}:[!-~]{1,255}$/.test(value.room.roomId)) fail();
  } else if (!["not_provisioned", "provisioning", "reconciling", "failed"].includes(String(value.room.state))
    || value.room.roomId !== null) fail();
  return value as unknown as CompanyChannelSnapshot;
}

async function channelCommand(owner: DomainIdentity, request: Request, resource: MatrixCompanyResource, rpc: Rpc,
  v11 = false) {
  if (!uuid(resource.id) || resource.channelId !== undefined && !uuid(resource.channelId)) fail(400);
  const args = { p_actor: owner.principal, p_company: resource.id, p_channel: resource.channelId ?? null };
  if (resource.action === "list-channels" || resource.action === "read-channel") {
    if (request.method !== "GET" || resource.action === "list-channels" && resource.channelId !== undefined
      || resource.action === "read-channel" && resource.channelId === undefined) fail(400);
    await emptyBody(request);
    const result = await rpc(v11 ? "company_channel_command_v11" : "company_channel_command", { ...args,
      p_operation: resource.action === "list-channels" ? "list" : "read", p_input: {} });
    if (v11) {
      if (resource.action === "read-channel") return reply(channelSnapshot11(result, resource.id, resource.channelId), 200, true);
      if (!object(result) || !exact(result, ["schemaVersion", "channels"]) || result.schemaVersion !== 2
        || !Array.isArray(result.channels) || result.channels.length > 100) fail();
      const channels = result.channels.map(value => channelSnapshot11(value, resource.id!));
      if (new Set(channels.map(value => value.channel.id)).size !== channels.length) fail();
      return reply({ schemaVersion: 2, channels }, 200, true);
    }
    if (resource.action === "read-channel") return reply(channelSnapshot(result, resource.id, resource.channelId));
    if (!object(result) || !exact(result, ["schemaVersion", "channels"]) || result.schemaVersion !== 1
      || !Array.isArray(result.channels) || result.channels.length > 100) fail();
    const channels = result.channels.map(value => channelSnapshot(value, resource.id!));
    if (new Set(channels.map(value => value.channel.id)).size !== channels.length) fail();
    return reply({ schemaVersion: 1, channels });
  }
  if (request.method !== "POST") fail(400);
  const value = await inputBody(request);
  if (!uuid(value.requestId)) fail(400);
  if (resource.action === "create-channel") {
    if (resource.channelId !== undefined || !exact(value, value.projectId === undefined
      ? ["requestId", "displayName"] : ["requestId", "displayName", "projectId"])
      || !channelDisplayName(value.displayName)
      || value.projectId !== undefined && !uuid(value.projectId)) fail(400);
  } else if (!["archive-channel", "restore-channel"].includes(resource.action)
    || resource.channelId === undefined || !exact(value, ["requestId"])) fail(400);
  const operation = resource.action === "create-channel" ? "create"
    : resource.action === "archive-channel" ? "archive" : "restore";
  const result = await rpc(v11 ? "company_channel_command_v11" : "company_channel_command",
    { ...args, p_operation: operation, p_input: value });
  return v11 ? reply(channelSnapshot11(result, resource.id, resource.channelId), 200, true)
    : reply(channelSnapshot(result, resource.id, resource.channelId));
}

function positiveGeneration(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

async function channelV14Command(owner: DomainIdentity, request: Request, resource: MatrixCompanyResource, rpc: Rpc) {
  if (!uuid(resource.id) || resource.channelId !== undefined && !uuid(resource.channelId)) fail(400);
  const args = { p_actor: owner.principal, p_company: resource.id, p_channel: resource.channelId ?? null };
  if (request.headers.get(COMPANY_WIRE_HEADER) === "1.8") {
    if (request.method !== "GET") {
      // Mutations keep their frozen 1.4 request/response bodies below.
    } else if (resource.action === "browse-channels" && resource.channelId === undefined) {
      await emptyBody(request);
      return companyCollectionPage18(owner, request, rpc, resource.id, null, "public_channels",
        CompanyPublicChannelPage18ResponseSchema);
    } else if (resource.action === "list-channels" && resource.channelId === undefined) {
      await emptyBody(request);
      return companyCollectionPage18(owner, request, rpc, resource.id, null, "admitted_channels",
        CompanyAdmittedChannelPage18ResponseSchema);
    } else if (resource.action === "channel-members" && resource.channelId !== undefined) {
      await emptyBody(request);
      return companyCollectionPage18(owner, request, rpc, resource.id, resource.channelId, "channel_members",
        CompanyChannelMemberPage18ResponseSchema);
    }
  }
  if (resource.action === "browse-channels" && request.headers.get(COMPANY_WIRE_HEADER) === "1.6") {
    if (request.method !== "GET" || resource.channelId !== undefined) fail(400);
    await emptyBody(request);
    return teamSpaceReply(protocol(CompanyChannelBrowse16ResponseSchema,
      await rpc("company_channel_read_v16", { ...args, p_operation: "browse" })));
  }
  if (resource.action === "set-channel-visibility") {
    if (request.method !== "POST" || resource.channelId === undefined
      || request.headers.has(COMPANY_CHANNEL_COMMAND_PROFILE_HEADER)) fail(400);
    const input = await inputBody(request);
    if (!exact(input, ["requestId", "visibility", "expectedChannelGeneration"])
      || !uuid(input.requestId) || (input.visibility !== "public" && input.visibility !== "private")
      || !positiveGeneration(input.expectedChannelGeneration)) fail(400);
    const result: unknown = await rpc("company_channel_set_visibility", { ...args, p_input: input });
    if (!object(result) || !exact(result, ["schemaVersion", "channelId", "visibility",
      "channelGeneration", "metadataRevision", "replayed"])
      || result.schemaVersion !== 1 || result.channelId !== resource.channelId
      || result.visibility !== input.visibility || !positiveGeneration(result.channelGeneration)
      || !positiveGeneration(result.metadataRevision) || typeof result.replayed !== "boolean") fail();
    return teamSpaceReply(result);
  }
  const commandProfile = request.headers.get(COMPANY_CHANNEL_COMMAND_PROFILE_HEADER);
  if (commandProfile !== null) {
    if (commandProfile !== COMPANY_CHANNEL_COMMAND_PROFILE_VALUE || request.method !== "POST"
      || !["create-channel", "channel-members"].includes(resource.action)) fail(400);
    const input = protocolInput(CompanyChannelCommand15RequestSchema, await inputBody(request));
    if (resource.action === "create-channel" ? input.operation !== "create" || resource.channelId !== undefined
      : input.operation !== "add" || resource.channelId === undefined) fail(400);
    const result = protocol(CompanyChannelCommand15ResponseSchema,
      await rpc("company_channel_command_v15", { ...args, p_input: input }));
    return teamSpaceReply(result);
  }
  const reads = {
    "browse-channels": ["browse", CompanyChannelBrowse14ResponseSchema],
    "list-channels": ["directory", CompanyChannelAdmittedDirectory14ResponseSchema],
    "read-channel": ["read", CompanyChannelAdmittedSnapshot14Schema],
    "channel-members": ["members", CompanyChannelMembers14ResponseSchema],
  } as const;
  const read = reads[resource.action as keyof typeof reads];
  if (read !== undefined) {
    if (request.method !== "GET"
      || ["browse-channels", "list-channels"].includes(resource.action) && resource.channelId !== undefined
      || ["read-channel", "channel-members"].includes(resource.action) && resource.channelId === undefined) fail(400);
    await emptyBody(request);
    const response = teamSpaceReply(protocol(read[1] as { safeParse(value: unknown): { success: true; data: unknown } | { success: false } },
      await rpc("company_channel_read_v14", {
      ...args, p_operation: read[0],
    })));
    if (resource.action === "read-channel") {
      response.headers.set("Atum-Channel-Publish-Exposes-Prior-History", "true");
    }
    return response;
  }
  if (request.method !== "POST") fail(400);
  const input = protocol(CompanyChannelCommand14RequestSchema, await inputBody(request));
  const operations: Partial<Record<MatrixCompanyChannelAction, string>> = {
    "create-channel": "create", "join-channel": "join", "leave-channel": "leave",
    "invite-channel": "invite", "accept-channel": "accept", "decline-channel": "decline",
    "cancel-channel": "cancel", "remove-channel-member": "remove",
    "update-channel-metadata": "update_metadata", "archive-channel": "archive", "restore-channel": "restore",
  };
  const operation = operations[resource.action as MatrixCompanyChannelAction];
  if (operation === undefined || input.operation !== operation
    || (operation === "create") !== (resource.channelId === undefined)) fail(400);
  const result = await rpc("company_channel_command_v14", { ...args, p_input: input });
  const responseSchema = (["invite", "decline", "cancel"].includes(operation)
    ? CompanyChannelInvitation14ResponseSchema : CompanyChannelCommand14ResponseSchema) as {
      safeParse(value: unknown): { success: true; data: unknown } | { success: false };
    };
  return teamSpaceReply(protocol(responseSchema, result));
}

async function conversationV15Command(owner: DomainIdentity, request: Request, resource: MatrixCompanyResource, rpc: Rpc) {
  if (!uuid(resource.id) || resource.conversationId !== undefined && !uuid(resource.conversationId)
    || !["1.5", "1.6", "1.8"].includes(String(request.headers.get(COMPANY_WIRE_HEADER))))
    return reply({ error: "matrix_404" }, 404, true);
  if (resource.action === "conversation-directory" || resource.action === "conversation-read") {
    if (request.method !== "GET" || (resource.action === "conversation-read") !== (resource.conversationId !== undefined)) fail(400);
    await emptyBody(request);
    if (resource.action === "conversation-directory" && request.headers.get(COMPANY_WIRE_HEADER) === "1.8")
      return companyCollectionPage18(owner, request, rpc, resource.id, null, "conversations",
        CompanyConversationPage18ResponseSchema);
    const result = await rpc("company_conversation_read_v15", { p_actor: owner.principal,
      p_operation: resource.action === "conversation-directory" ? "directory" : "read",
      p_company: resource.id, p_conversation: resource.conversationId ?? null });
    const responseSchema = (resource.action === "conversation-directory"
      ? CompanyConversationDirectory15ResponseSchema : CompanyConversationOpen15ResponseSchema) as {
      safeParse(value: unknown): { success: true; data: unknown } | { success: false };
    };
    return teamSpaceReply(protocol(responseSchema, result));
  }
  if (request.method !== "POST") fail(400);
  const body = await inputBody(request);
  if (resource.action === "conversation-convert") {
    if (!resource.conversationId || process.env.ATUM_TEAM_SPACE_GROUP_DM_CONVERSION !== "true") fail();
    if (!exact(body, ["requestId", "expectedConversationGeneration", "displayName", "memberRef"])
      || !uuid(body.requestId) || !positiveGeneration(body.expectedConversationGeneration)
      || typeof body.displayName !== "string" || body.displayName !== body.displayName.trim()
      || [...body.displayName].length < 1 || [...body.displayName].length > 80
      || /[\u0000-\u001F\u007F]/.test(body.displayName)
      || typeof body.memberRef !== "string" || !/^[A-Za-z0-9_-]{43}$/.test(body.memberRef)) fail(400);
    const result = await rpc("company_group_dm_convert", { p_actor: owner.principal,
      p_company: resource.id, p_conversation: resource.conversationId, p_input: body });
    if (!object(result) || !exact(result, ["schemaVersion", "channelId", "roomId", "channelGeneration", "replayed"])
      || result.schemaVersion !== 1 || result.channelId !== resource.conversationId
      || typeof result.roomId !== "string" || !/^![!-9;-~]{1,255}:[!-~]{1,255}$/.test(result.roomId)
      || !positiveGeneration(result.channelGeneration)
      || typeof result.replayed !== "boolean") fail();
    return teamSpaceReply(result);
  }
  let operation: "open" | "expand" | "hidden";
  let input: ObjectValue;
  let schema: { safeParse(value: unknown): { success: true; data: unknown } | { success: false } };
  if (resource.action === "conversation-open") {
    operation = "open"; input = protocol(CompanyConversationOpen15RequestSchema, body);
    schema = CompanyConversationOpen15ResponseSchema;
  } else if (resource.action === "conversation-expand") {
    operation = "expand"; input = protocol(CompanyConversationExpand15RequestSchema, body);
    schema = CompanyConversationOpen15ResponseSchema;
  } else if (resource.action === "conversation-hidden") {
    operation = "hidden"; input = protocol(CompanyConversationHidden15RequestSchema, body);
    schema = CompanyConversationHidden15ResponseSchema;
  } else return fail(400);
  return teamSpaceReply(protocol(schema, await rpc("company_conversation_command_v15", {
    p_actor: owner.principal, p_operation: operation, p_company: resource.id,
    p_conversation: resource.conversationId ?? null, p_input: input,
  })));
}

interface CompanyFileRef {
  v: 1;
  company_id: string;
  channel_id: string;
  file_id: string;
  revision: 1;
  name: string;
  content_type: string;
  size: number;
  sha256: string;
}

interface CompanyFilesConfiguration {
  enabled(): boolean;
  driveServerUrl?(): string | undefined;
}

const FILE_STATES = new Set(["reserved", "writing", "unknown", "ready", "published", "cancelled"]);
const CONTENT_TYPE = /^[A-Za-z0-9!#$&^_.+-]{1,64}\/[A-Za-z0-9!#$&^_.+-]{1,63}$/;
const SHA256 = /^[a-f0-9]{64}$/;
const EVENT_ID = /^\$[!-~]+$/;
const TRANSACTION_ID = /^atum-cf-[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;

function fileName(value: unknown): value is string {
  return typeof value === "string" && [...value].length >= 1 && [...value].length <= 255
    && value.trim().length > 0 && !/[\u0000-\u001F\u007F]/.test(value)
    && Buffer.from(value, "utf8").toString("utf8") === value;
}

function companyFileRef(value: unknown, companyId: string, channelId: string, fileId?: string): CompanyFileRef {
  if (!object(value) || !exact(value, ["v", "company_id", "channel_id", "file_id", "revision", "name", "content_type", "size", "sha256"])
    || value.v !== 1 || value.company_id !== companyId || value.channel_id !== channelId || !uuid(value.file_id)
    || fileId !== undefined && value.file_id !== fileId || value.revision !== 1 || !fileName(value.name)
    || typeof value.content_type !== "string" || !CONTENT_TYPE.test(value.content_type)
    || !safeInteger(value.size) || value.size < 0 || value.size > 20 * 1024 * 1024
    || typeof value.sha256 !== "string" || !SHA256.test(value.sha256)) fail();
  return value as unknown as CompanyFileRef;
}

function companyFileGrant(value: unknown): { expiresAtMs: number } {
  if (!object(value) || !exact(value, ["expiresAtMs"]) || !safeInteger(value.expiresAtMs) || value.expiresAtMs < 1) fail();
  return { expiresAtMs: value.expiresAtMs };
}

function companyDriveServer(value: string | undefined): string {
  if (!value) fail();
  let server: URL;
  try { server = new URL(value); } catch { return fail(); }
  if (server.protocol !== "https:" || server.username || server.password || server.pathname !== "/" || server.search || server.hash)
    fail();
  return server.origin;
}

function companyFileStatus(value: unknown, companyId: string, channelId: string, requestId?: string, fileId?: string) {
  if (!object(value) || value.schemaVersion !== 1 || typeof value.state !== "string" || !FILE_STATES.has(value.state)
    || !uuid(value.requestId) || requestId !== undefined && value.requestId !== requestId) fail();
  const allowed = ["schemaVersion", "state", "requestId", "file", "resource", "etag", "roomId", "eventId", "matrixTransactionId"];
  if (Object.keys(value).some(key => !allowed.includes(key))) fail();
  const file = companyFileRef(value.file, companyId, channelId, fileId);
  if (value.resource !== undefined) {
    if (!object(value.resource) || !exact(value.resource, ["storage", "space", "opaque"])
      || Object.values(value.resource).some(part => typeof part !== "string" || !/^[!-~]{1,255}$/.test(part))) fail();
    if (typeof value.etag !== "string" || !/^[!-~]{1,512}$/.test(value.etag)) fail();
  } else if (value.etag !== undefined) fail();
  if (value.state === "published") {
    if (typeof value.roomId !== "string" || !/^![!-9;-~]{1,255}:[!-~]{1,255}$/.test(value.roomId)
      || typeof value.eventId !== "string" || value.eventId.length > 512 || !EVENT_ID.test(value.eventId)
      || typeof value.matrixTransactionId !== "string" || !TRANSACTION_ID.test(value.matrixTransactionId)) fail();
  } else if (value.roomId !== undefined || value.eventId !== undefined || value.matrixTransactionId !== undefined) fail();
  return { ...value, file };
}

function companyFilePublish(value: unknown, companyId: string, channelId: string, fileId: string) {
  if (!object(value) || !exact(value, ["schemaVersion", "state", "file", "roomId", "eventId", "matrixTransactionId"])
    || value.schemaVersion !== 1 || value.state !== "published"
    || typeof value.roomId !== "string" || !/^![!-9;-~]{1,255}:[!-~]{1,255}$/.test(value.roomId)
    || typeof value.eventId !== "string" || value.eventId.length > 512 || !EVENT_ID.test(value.eventId)
    || typeof value.matrixTransactionId !== "string" || !TRANSACTION_ID.test(value.matrixTransactionId)) fail();
  return { schemaVersion: 1 as const, state: "published" as const,
    file: companyFileRef(value.file, companyId, channelId, fileId), roomId: value.roomId,
    eventId: value.eventId, matrixTransactionId: value.matrixTransactionId };
}

async function companyFileCommand(owner: DomainIdentity, request: Request, resource: MatrixCompanyResource,
  rpc: Rpc, configuration: CompanyFilesConfiguration) {
  if (!configuration.enabled() || !uuid(resource.id) || !uuid(resource.channelId)) fail();
  const serverUrl = companyDriveServer(configuration.driveServerUrl?.());
  const args = { p_actor: owner.principal, p_company: resource.id, p_channel: resource.channelId };

  if (resource.action === "status-file") {
    if (request.method !== "GET" || !uuid(resource.requestId) || resource.fileId !== undefined) fail(400);
    await emptyBody(request);
    return reply(companyFileStatus(await rpc("company_drive_file_status", { ...args, p_request: resource.requestId }),
      resource.id, resource.channelId, resource.requestId));
  }

  if (request.method !== "POST") fail(400);
  const value = await inputBody(request);
  if (resource.action === "reserve-file") {
    if (resource.fileId !== undefined || resource.requestId !== undefined
      || !exact(value, ["requestId", "name", "contentType", "size", "sha256"])
      || !uuid(value.requestId) || !fileName(value.name) || typeof value.contentType !== "string"
      || !CONTENT_TYPE.test(value.contentType) || !safeInteger(value.size) || value.size < 0
      || value.size > 20 * 1024 * 1024 || typeof value.sha256 !== "string" || !SHA256.test(value.sha256)) fail(400);
    const token = randomBytes(32).toString("base64url");
    const result = await rpc("company_drive_file_reserve", { ...args, p_input: value, p_token_digest: digest(token) });
    if (object(result) && exact(result, ["schemaVersion", "state"])
      && result.schemaVersion === 1 && result.state === "space_preparing") {
      return companyFileFailure(503, "space_preparing", 10);
    }
    if (object(result) && result.state === "reserved"
      && exact(result, ["schemaVersion", "state", "requestId", "file", "uploadGrant"])
      && result.schemaVersion === 1 && result.requestId === value.requestId) {
      return reply({ schemaVersion: 1, state: "reserved", requestId: value.requestId,
        file: companyFileRef(result.file, resource.id, resource.channelId), serverUrl,
        uploadGrant: { token, ...companyFileGrant(result.uploadGrant) } });
    }
    return reply(companyFileStatus(result, resource.id, resource.channelId, String(value.requestId)));
  }

  if (!uuid(resource.fileId)) fail(400);
  if (resource.action === "publish-file") {
    if (!exact(value, ["requestId", "fileId", "revision", "roomId", "eventId", "matrixTransactionId"])
      || !uuid(value.requestId) || value.fileId !== resource.fileId || value.revision !== 1
      || typeof value.roomId !== "string" || !/^![!-9;-~]{1,255}:[!-~]{1,255}$/.test(value.roomId)
      || typeof value.eventId !== "string" || value.eventId.length > 512 || !EVENT_ID.test(value.eventId)
      || typeof value.matrixTransactionId !== "string" || !TRANSACTION_ID.test(value.matrixTransactionId)) fail(400);
    return reply(companyFilePublish(await rpc("company_drive_file_publish", { ...args,
      p_file: resource.fileId, p_input: value }), resource.id, resource.channelId, resource.fileId));
  }
  if (resource.action === "download-file") {
    if (!exact(value, ["revision"]) || value.revision !== 1) fail(400);
    const token = randomBytes(32).toString("base64url");
    const result = await rpc("company_drive_file_download_grant", { ...args, p_file: resource.fileId,
      p_revision: 1, p_token_digest: digest(token) });
    if (!object(result) || !exact(result, ["schemaVersion", "state", "file", "downloadGrant"])
      || result.schemaVersion !== 1 || result.state !== "ready") fail();
    return reply({ schemaVersion: 1, state: "ready",
      file: companyFileRef(result.file, resource.id, resource.channelId, resource.fileId), serverUrl,
      downloadGrant: { token, ...companyFileGrant(result.downloadGrant) } });
  }
  return fail(400);
}

type CompanyFileAudienceV12 = { kind: "channel"; channel_id: string; visibility: "public" | "private" }
  | { kind: "conversation"; conversation_id: string };
interface CompanyFileRefV12 {
  v: 2;
  company_id: string;
  audience: CompanyFileAudienceV12;
  file_id: string;
  revision: 1;
  name: string;
  content_type: string;
  size: number;
  sha256: string;
}

const FILE_V12_WIRES = new Set(["1.2", "1.3", "1.4", "1.5", "1.6"]);
const FILE_V12_REASONS = new Set<MatrixRefusalReason>([
  "audience_revoked", "target_mismatch", "admission_epoch_stale", "audience_generation_stale",
  "preview_scope_mismatch", "preview_unavailable", "provider_unavailable",
]);

function companyFileAudienceV12(value: unknown): CompanyFileAudienceV12 {
  if (!object(value) || value.kind === "channel"
    && (!exact(value, ["kind", "channel_id", "visibility"]) || !uuid(value.channel_id)
      || !["public", "private"].includes(String(value.visibility)))
    || value.kind === "conversation"
    && (!exact(value, ["kind", "conversation_id"]) || !uuid(value.conversation_id))
    || !["channel", "conversation"].includes(String(value.kind))) fail(400);
  return value as CompanyFileAudienceV12;
}

function companyFileRefV12(value: unknown, companyId: string, fileId?: string): CompanyFileRefV12 {
  if (!object(value)
    || !exact(value, ["v", "company_id", "audience", "file_id", "revision", "name", "content_type", "size", "sha256"])
    || value.v !== 2 || value.company_id !== companyId || !uuid(value.file_id)
    || fileId !== undefined && value.file_id !== fileId || value.revision !== 1
    || !fileName(value.name) || typeof value.content_type !== "string" || !CONTENT_TYPE.test(value.content_type)
    || !safeInteger(value.size) || value.size < 0 || value.size > 20 * 1024 * 1024
    || typeof value.sha256 !== "string" || !SHA256.test(value.sha256)) fail(400);
  companyFileAudienceV12(value.audience);
  return value as unknown as CompanyFileRefV12;
}

function companyFileV12Input(action: MatrixCompanyFileV12Action, value: ObjectValue,
  companyId: string, fileId?: string): ObjectValue {
  if (action === "reserve-file-v12") {
    if (!exact(value, ["requestId", "companyId", "audience", "viewerAdmissionEpoch", "audienceGeneration",
      "name", "contentType", "size", "sha256"])
      || !uuid(value.requestId) || value.companyId !== companyId || !safeInteger(value.viewerAdmissionEpoch)
      || value.viewerAdmissionEpoch < 1 || !safeInteger(value.audienceGeneration) || value.audienceGeneration < 1
      || !fileName(value.name) || typeof value.contentType !== "string" || !CONTENT_TYPE.test(value.contentType)
      || !safeInteger(value.size) || value.size < 0 || value.size > 20 * 1024 * 1024
      || typeof value.sha256 !== "string" || !SHA256.test(value.sha256)) fail(400);
    companyFileAudienceV12(value.audience);
    return value;
  }
  const base = action === "status-file-v12"
    ? ["file", "viewerAdmissionEpoch", "audienceGeneration"]
    : action === "preview-file-v12"
      ? ["requestId", "file", "viewerAdmissionEpoch", "audienceGeneration", "transformVersion"]
      : ["requestId", "file", "viewerAdmissionEpoch", "audienceGeneration"];
  if (!exact(value, base) || action !== "status-file-v12" && !uuid(value.requestId)
    || !safeInteger(value.viewerAdmissionEpoch) || value.viewerAdmissionEpoch < 1
    || !safeInteger(value.audienceGeneration) || value.audienceGeneration < 1
    || action === "preview-file-v12" && (!safeInteger(value.transformVersion) || value.transformVersion < 1)) fail(400);
  companyFileRefV12(value.file, companyId, fileId);
  return value;
}

function companyFileV12Response(action: MatrixCompanyFileV12Action, value: unknown,
  companyId: string, fileId?: string): ObjectValue {
  if (!object(value) || value.schemaVersion !== 2) fail();
  if (action === "reserve-file-v12") {
    if (!exact(value, ["schemaVersion", "file", "uploadSessionId", "audienceGeneration", "replayed"])
      || !uuid(value.uploadSessionId) || !safeInteger(value.audienceGeneration) || value.audienceGeneration < 1
      || typeof value.replayed !== "boolean") fail();
    return { ...value, file: companyFileRefV12(value.file, companyId) };
  }
  if (action === "publish-file-v12") {
    if (!exact(value, ["schemaVersion", "file", "status", "audienceGeneration", "replayed"])
      || value.status !== "ready" || !safeInteger(value.audienceGeneration) || value.audienceGeneration < 1
      || typeof value.replayed !== "boolean") fail();
    return { ...value, file: companyFileRefV12(value.file, companyId, fileId) };
  }
  if (action === "status-file-v12") {
    if (!exact(value, ["schemaVersion", "fileId", "status", "audienceGeneration", "viewerAdmissionEpoch"])
      || value.fileId !== fileId || !["reserved", "uploading", "ready", "failed"].includes(String(value.status))
      || !safeInteger(value.audienceGeneration) || value.audienceGeneration < 1
      || !safeInteger(value.viewerAdmissionEpoch) || value.viewerAdmissionEpoch < 1) fail();
    return value;
  }
  if (action === "download-grant-file-v12") {
    if (!exact(value, ["schemaVersion", "fileId", "downloadGrantId", "expiresAt", "audienceGeneration",
      "viewerAdmissionEpoch", "replayed"])
      || value.fileId !== fileId || !uuid(value.downloadGrantId) || !safeInteger(value.expiresAt) || value.expiresAt < 1
      || !safeInteger(value.audienceGeneration) || value.audienceGeneration < 1
      || !safeInteger(value.viewerAdmissionEpoch) || value.viewerAdmissionEpoch < 1
      || typeof value.replayed !== "boolean") fail();
    return value;
  }
  if (!exact(value, ["schemaVersion", "fileId", "previewId", "contentType", "size", "scopeDigest",
    "audienceGeneration", "viewerAdmissionEpoch"])
    || value.fileId !== fileId || !uuid(value.previewId) || typeof value.contentType !== "string"
    || !CONTENT_TYPE.test(value.contentType) || !safeInteger(value.size) || value.size < 0
    || value.size > 20 * 1024 * 1024 || typeof value.scopeDigest !== "string" || !SHA256.test(value.scopeDigest)
    || !safeInteger(value.audienceGeneration) || value.audienceGeneration < 1
    || !safeInteger(value.viewerAdmissionEpoch) || value.viewerAdmissionEpoch < 1) fail();
  return value;
}

function companyFileV12Failure(error: unknown): Response {
  const status = error instanceof MatrixAuthorityError && [400, 403, 404, 409, 429, 503].includes(error.status)
    ? error.status as 400 | 403 | 404 | 409 | 429 | 503 : 503;
  const reason = error instanceof MatrixAuthorityError && error.reason !== undefined && FILE_V12_REASONS.has(error.reason)
    ? error.reason : status === 403 ? "audience_revoked" : status === 409 ? "target_mismatch" : "provider_unavailable";
  const errcode = ({ 400: "matrix_invalid", 403: "matrix_denied", 404: "matrix_not_found",
    409: "matrix_conflict", 429: "matrix_limit", 503: "matrix_unavailable" } as const)[status];
  return reply({ schemaVersion: 2, status, headers: { cacheControl: "no-store" }, body: { errcode, reason } }, status, true);
}

async function companyFileV12Command(owner: DomainIdentity, request: Request, resource: MatrixCompanyResource,
  rpc: Rpc, files: CompanyFilesConfiguration, teamSpace: TeamSpaceAuthorityConfiguration): Promise<Response> {
  if (!files.enabled() || !uuid(resource.id) || request.method !== "POST"
    || !FILE_V12_WIRES.has(String(request.headers.get(COMPANY_WIRE_HEADER))))
    return reply({ error: "matrix_404" }, 404, true);
  const action = resource.action as MatrixCompanyFileV12Action;
  const input = companyFileV12Input(action, await inputBody(request), resource.id, resource.fileId);
  const audience = companyFileAudienceV12(action === "reserve-file-v12" ? input.audience
    : (input.file as ObjectValue).audience);
  if (audience.kind === "channel" && !teamSpace.channelAdmissionEnabled()
    || audience.kind === "conversation" && !teamSpace.companyConversationsEnabled()) fail();
  const rpcName = ({
    "reserve-file-v12": "company_drive_file_reserve_v12",
    "publish-file-v12": "company_drive_file_publish_v12",
    "status-file-v12": "company_drive_file_status_v12",
    "download-grant-file-v12": "company_drive_file_download_grant_v12",
    "preview-file-v12": "company_drive_file_preview_v12",
  } as const)[action];
  const result = await rpc(rpcName, { p_actor: owner.principal, p_input: input });
  if (action === "preview-file-v12" && object(result) && exact(result, ["_error"])
    && result._error === "preview_unavailable")
    return companyFileV12Failure(new MatrixAuthorityError(503, undefined, undefined, undefined, "preview_unavailable"));
  return reply(companyFileV12Response(action, result, resource.id, resource.fileId), 200, true);
}

interface CompanyProjectSourcesConfiguration {
  enabled(): boolean;
}

interface CompanyProjectReaderConfiguration {
  enabled(): boolean;
}

interface CompanyProjectBriefConfiguration {
  enabled(): boolean;
}

const SOURCE_KINDS = new Set(["channel", "company_file"]);
const SOURCE_STATES = new Set(["active", "withdrawn"]);
const TIMESTAMP = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/;

function timestamp(value: unknown): value is string {
  return typeof value === "string" && value.length <= 64 && TIMESTAMP.test(value)
    && Number.isFinite(Date.parse(value));
}

function companyProjectSourcesDocument(value: unknown, companyId: string, projectId: string) {
  if (!object(value) || !exact(value, ["schemaVersion", "companyId", "projectId", "authorityGeneration",
    "sourceGeneration", "eligibleChannels", "eligibleFiles", "sources", "coverage"])
    || value.schemaVersion !== 1 || value.companyId !== companyId || value.projectId !== projectId
    || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1
    || !safeInteger(value.sourceGeneration) || value.sourceGeneration < 0
    || !Array.isArray(value.eligibleChannels) || value.eligibleChannels.length > 100
    || !Array.isArray(value.eligibleFiles) || value.eligibleFiles.length > 100
    || !Array.isArray(value.sources) || value.sources.length > 100
    || !object(value.coverage) || !exact(value.coverage, ["state"])
    || !["empty", "pending"].includes(String(value.coverage.state))) fail();

  const eligibleChannels = value.eligibleChannels.map(item => {
    if (!object(item) || !exact(item, ["channelId", "displayName", "state"])
      || !uuid(item.channelId) || !channelDisplayName(item.displayName) || item.state !== "ready") fail();
    return item as { channelId: string; displayName: string; state: "ready" };
  });
  const eligibleFiles = value.eligibleFiles.map(item => {
    if (!object(item) || !exact(item, ["file", "channelId", "eventId", "publishedAt"])
      || !uuid(item.channelId) || typeof item.eventId !== "string" || item.eventId.length > 512
      || !EVENT_ID.test(item.eventId) || !timestamp(item.publishedAt)) fail();
    return { ...item, file: companyFileRef(item.file, companyId, item.channelId) };
  });
  const sources = value.sources.map(item => {
    if (!object(item) || typeof item.kind !== "string" || !SOURCE_KINDS.has(item.kind)
      || typeof item.state !== "string" || !SOURCE_STATES.has(item.state)
      || !uuid(item.id) || !uuid(item.channelId) || !timestamp(item.enrolledAt)
      || item.withdrawnAt !== null && !timestamp(item.withdrawnAt)
      || (item.state === "active") !== (item.withdrawnAt === null)) fail();
    if (item.kind === "channel") {
      if (!exact(item, ["id", "kind", "state", "channelId", "enrolledAt", "withdrawnAt"])) fail();
      return item;
    }
    if (!exact(item, ["id", "kind", "state", "channelId", "file", "enrolledAt", "withdrawnAt"])) fail();
    return { ...item, file: companyFileRef(item.file, companyId, item.channelId) };
  });
  const active = sources.filter(item => item.state === "active");
  if (new Set(eligibleChannels.map(item => item.channelId)).size !== eligibleChannels.length
    || new Set(eligibleFiles.map(item => item.file.file_id)).size !== eligibleFiles.length
    || new Set(sources.map(item => item.id)).size !== sources.length
    || active.filter(item => item.kind === "channel").length > 1
    || active.filter(item => item.kind === "company_file").length > 1
    || (value.sourceGeneration === 0) !== (sources.length === 0)
    || (value.coverage.state === "empty") !== (active.length === 0)) fail();
  return { schemaVersion: 1 as const, companyId, projectId,
    authorityGeneration: value.authorityGeneration, sourceGeneration: value.sourceGeneration,
    eligibleChannels, eligibleFiles, sources, coverage: value.coverage };
}

function projectSourceMutation(value: ObjectValue): ObjectValue {
  if (!uuid(value.requestId) || !safeInteger(value.expectedSourceGeneration)
    || value.expectedSourceGeneration < 0 || typeof value.operation !== "string") fail(400);
  if (value.operation === "include_channel") {
    if (!exact(value, ["requestId", "operation", "channelId", "expectedSourceGeneration"])
      || !uuid(value.channelId)) fail(400);
  } else if (value.operation === "include_file") {
    if (!exact(value, ["requestId", "operation", "fileId", "revision", "expectedSourceGeneration"])
      || !uuid(value.fileId) || value.revision !== 1) fail(400);
  } else if (value.operation === "withdraw") {
    if (!exact(value, ["requestId", "operation", "sourceId", "expectedSourceGeneration"])
      || !uuid(value.sourceId)) fail(400);
  } else fail(400);
  return value;
}

async function companyProjectSourcesCommand(owner: DomainIdentity, request: Request,
  resource: MatrixCompanyResource, rpc: Rpc, configuration: CompanyProjectSourcesConfiguration) {
  if (!configuration.enabled() || !uuid(resource.id) || !uuid(resource.projectId)
    || resource.channelId !== undefined || resource.fileId !== undefined || resource.requestId !== undefined) fail();
  const args = { p_actor: owner.principal, p_company: resource.id, p_project: resource.projectId };
  if (request.method === "GET") {
    await emptyBody(request);
    return reply(companyProjectSourcesDocument(await rpc("company_project_sources_read", args),
      resource.id, resource.projectId));
  }
  if (request.method !== "POST") fail(400);
  const input = projectSourceMutation(await inputBody(request));
  return reply(companyProjectSourcesDocument(await rpc("company_project_sources_command", { ...args, p_input: input }),
    resource.id, resource.projectId));
}

const READER_COVERAGE = new Set(["empty", "pending", "live", "paused", "attention"]);
const READER_RECEIPT = new Set(["none", "live", "paused", "attention", "stale"]);
const READER_GAPS = new Set(["assignment_unavailable", "lease_contention", "roster_unresolved",
  "backfill_pending", "history_gap", "join_changed", "file_unavailable", "receipt_pending",
  "reader_unavailable"]);

function companyProjectReaderDocument(value: unknown, companyId: string, projectId: string) {
  if (!object(value) || !exact(value, ["schemaVersion", "companyId", "projectId", "authorityGeneration",
    "sourceGeneration", "coverage", "sources"]) || value.schemaVersion !== 2 || value.companyId !== companyId
    || value.projectId !== projectId || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1
    || !safeInteger(value.sourceGeneration) || value.sourceGeneration < 0 || !object(value.coverage)
    || typeof value.coverage.state !== "string" || !READER_COVERAGE.has(value.coverage.state)
    || !Array.isArray(value.sources) || value.sources.length > 100) fail();
  const coverage = value.coverage;
  if (coverage.state === "empty" || coverage.state === "pending") {
    if (!exact(coverage, ["state"])) fail();
  } else if (coverage.state === "live") {
    if (!exact(coverage, ["state", "lastIngestedAt"]) || !timestamp(coverage.lastIngestedAt)) fail();
  } else {
    if (!Object.keys(coverage).every(key => ["state", "gapCode", "lastIngestedAt"].includes(key))
      || !exact({ state: coverage.state, gapCode: coverage.gapCode }, ["state", "gapCode"])
      || typeof coverage.gapCode !== "string" || !READER_GAPS.has(coverage.gapCode)
      || coverage.lastIngestedAt !== undefined && !timestamp(coverage.lastIngestedAt)) fail();
  }
  const sources = value.sources.map(item => {
    if (!object(item) || !uuid(item.sourceId) || typeof item.kind !== "string" || !SOURCE_KINDS.has(item.kind)
      || typeof item.state !== "string" || !SOURCE_STATES.has(item.state) || !uuid(item.channelId)
      || typeof item.receiptState !== "string" || !READER_RECEIPT.has(item.receiptState)
      || !Object.keys(item).every(key => ["sourceId", "kind", "state", "channelId", "file",
        "receiptState", "lastIngestedAt", "gapCode"].includes(key))
      || item.lastIngestedAt !== undefined && !timestamp(item.lastIngestedAt)
      || item.gapCode !== undefined && (typeof item.gapCode !== "string" || !READER_GAPS.has(item.gapCode))) fail();
    if (item.kind === "channel") {
      if (item.file !== undefined) fail();
      return item;
    }
    if (item.file === undefined) fail();
    return { ...item, file: companyFileRef(item.file, companyId, item.channelId) };
  });
  if (new Set(sources.map(item => item.sourceId)).size !== sources.length
    || (value.sourceGeneration === 0) !== (sources.length === 0)
    || (coverage.state === "empty") !== !sources.some(item => item.state === "active")) fail();
  return { schemaVersion: 2 as const, companyId, projectId,
    authorityGeneration: value.authorityGeneration, sourceGeneration: value.sourceGeneration, coverage, sources };
}

async function companyProjectReaderCommand(owner: DomainIdentity, request: Request,
  resource: MatrixCompanyResource, rpc: Rpc, configuration: CompanyProjectReaderConfiguration) {
  if (!configuration.enabled() || !uuid(resource.id) || !uuid(resource.projectId)
    || resource.channelId !== undefined || resource.fileId !== undefined || resource.requestId !== undefined) fail();
  if (request.method !== "GET") fail(400);
  await emptyBody(request);
  return reply(companyProjectReaderDocument(await rpc("company_project_reader_status_read", {
    p_actor: owner.principal, p_company: resource.id, p_project: resource.projectId,
  }), resource.id, resource.projectId));
}

const BRIEF_COVERAGE = new Set(["empty", "pending", "stale", "paused", "attention", "live"]);
const BRIEF_GAPS = new Set([...READER_GAPS, "file_content_not_extractable"]);
const BRIEF_SECTIONS = ["recentUpdates", "decisions", "commitments", "blockers", "fileNotes"] as const;
const BRIEF_SECTION_NAMES = ["recent_update", "decision", "commitment", "blocker", "file_note"] as const;
const BRIEF_SECTION_LIMITS = [10, 10, 10, 9, 1] as const;

function briefItem(value: unknown, companyId: string, section: string) {
  if (!object(value) || !exact(value, ["itemId", "section", "excerpt", "citation"])
    || typeof value.itemId !== "string" || !SHA256.test(value.itemId) || value.section !== section
    || typeof value.excerpt !== "string" || [...value.excerpt].length < 1 || [...value.excerpt].length > 500
    || !object(value.citation) || !uuid(value.citation.sourceId) || !uuid(value.citation.channelId)) fail();
  const citation = value.citation;
  if (citation.kind === "channel") {
    if (!exact(citation, citation.revisionEventId === undefined
      ? ["kind", "sourceId", "channelId", "eventId", "at"]
      : ["kind", "sourceId", "channelId", "eventId", "revisionEventId", "at"])
      || section === "file_note" || typeof citation.eventId !== "string" || citation.eventId.length > 512
      || !EVENT_ID.test(citation.eventId) || citation.revisionEventId !== undefined
        && (typeof citation.revisionEventId !== "string" || citation.revisionEventId.length > 512
          || !EVENT_ID.test(citation.revisionEventId)) || !timestamp(citation.at)) fail();
  } else if (citation.kind === "company_file") {
    if (!exact(citation, ["kind", "sourceId", "channelId", "file"]) || section !== "file_note") fail();
    companyFileRef(citation.file, companyId, String(citation.channelId));
  } else fail();
  return value;
}

function companyProjectBriefDocument(value: unknown, companyId: string, projectId: string) {
  if (!object(value) || value.schemaVersion !== 3 || value.companyId !== companyId || value.projectId !== projectId
    || !safeInteger(value.authorityGeneration) || value.authorityGeneration < 1
    || !safeInteger(value.sourceGeneration) || value.sourceGeneration < 0
    || typeof value.coverage !== "string" || !BRIEF_COVERAGE.has(value.coverage)
    || !object(value.goal) || !exact(value.goal, ["displayName"]) || !printableTrimmed(value.goal.displayName)
    || !object(value.owners) || !exact(value.owners, ["activeCount"]) || !safeInteger(value.owners.activeCount)
    || value.owners.activeCount < 0 || value.owners.activeCount > 100
    || !Array.isArray(value.gaps) || value.gaps.length > 10) fail();
  const gaps = value.gaps.map(gap => {
    if (!object(gap) || !exact(gap, ["code"]) || typeof gap.code !== "string" || !BRIEF_GAPS.has(gap.code)) fail();
    return gap as { code: string };
  });
  if (new Set(gaps.map(gap => gap.code)).size !== gaps.length) fail();
  const common = ["schemaVersion", "companyId", "projectId", "authorityGeneration", "sourceGeneration",
    "coverage", "goal", "owners", "gaps"];
  if (value.coverage !== "live") {
    if (!exact(value, common)) fail();
    return value;
  }
  if (!exact(value, [...common, "briefVersion", "asOf", "sections", "corrections"])
    || value.sourceGeneration < 1 || !safeInteger(value.briefVersion) || value.briefVersion < 1
    || !timestamp(value.asOf) || !object(value.sections) || !exact(value.sections, BRIEF_SECTIONS)
    || !Array.isArray(value.corrections) || value.corrections.length > 100) fail();
  const sections = value.sections as Record<(typeof BRIEF_SECTIONS)[number], unknown>;
  const itemIds = new Set<string>();
  BRIEF_SECTIONS.forEach((name, index) => {
    const items = sections[name];
    if (!Array.isArray(items) || items.length > BRIEF_SECTION_LIMITS[index]!) fail();
    for (const item of items) {
      const parsed = briefItem(item, companyId, BRIEF_SECTION_NAMES[index]!) as { itemId: string };
      itemIds.add(parsed.itemId);
    }
  });
  const itemCount = BRIEF_SECTIONS.reduce((count, name) => count + (sections[name] as unknown[]).length, 0);
  if (itemIds.size !== itemCount || itemCount > 40) fail();
  const correctionIds = new Set<string>();
  for (const correction of value.corrections) {
    if (!object(correction) || !exact(correction, ["correctionId", "createdVersion", "targetItemId", "text",
      "createdAt", "carried", "authoredByMe"]) || !uuid(correction.correctionId)
      || !safeInteger(correction.createdVersion) || correction.createdVersion < 1
      || correction.createdVersion > value.briefVersion || typeof correction.targetItemId !== "string"
      || !SHA256.test(correction.targetItemId) || !itemIds.has(correction.targetItemId)
      || typeof correction.text !== "string" || [...correction.text].length < 1 || [...correction.text].length > 500
      || !timestamp(correction.createdAt) || typeof correction.carried !== "boolean"
      || typeof correction.authoredByMe !== "boolean") fail();
    correctionIds.add(correction.correctionId);
  }
  if (correctionIds.size !== value.corrections.length || Buffer.byteLength(JSON.stringify(value), "utf8") > 32768) fail();
  return value;
}

async function companyProjectBriefCommand(owner: DomainIdentity, request: Request,
  resource: MatrixCompanyResource, rpc: Rpc, configuration: CompanyProjectBriefConfiguration) {
  if (!configuration.enabled() || !uuid(resource.id) || !uuid(resource.projectId)
    || resource.channelId !== undefined || resource.fileId !== undefined || resource.requestId !== undefined) fail();
  const args = { p_actor: owner.principal, p_company: resource.id, p_project: resource.projectId };
  if (resource.action === "project-brief") {
    if (request.method !== "GET") fail(400);
    await emptyBody(request);
    return reply(companyProjectBriefDocument(await rpc("company_project_brief_read", args), resource.id, resource.projectId));
  }
  if (resource.action !== "project-brief-correction" || request.method !== "POST") fail(400);
  const input = await inputBody(request);
  if (!exact(input, ["requestId", "expectedBriefVersion", "expectedSourceGeneration", "targetItemId", "text"])
    || !uuid(input.requestId) || !safeInteger(input.expectedBriefVersion) || input.expectedBriefVersion < 1
    || !safeInteger(input.expectedSourceGeneration) || input.expectedSourceGeneration < 1
    || typeof input.targetItemId !== "string" || !SHA256.test(input.targetItemId)
    || typeof input.text !== "string" || [...input.text].length < 1 || [...input.text].length > 500) fail(400);
  return reply(companyProjectBriefDocument(await rpc("company_project_brief_correct", { ...args, p_input: input }),
    resource.id, resource.projectId));
}

const boardCardNotFound = () => reply({ schemaVersion: 1, error: { code: "not_found" } }, 404);

/**
 * Project Brain task-open is a thin alias over Board's authoritative card read.
 * The Board RPC applies viewer visibility first; this boundary additionally
 * requires the returned card's project tag to match the requested Project Hub.
 */
async function companyProjectBrainTaskCommand(owner: DomainIdentity, request: Request,
  resource: MatrixCompanyResource, rpc: Rpc, configuration: CompanyProjectBriefConfiguration) {
  if (!configuration.enabled() || !uuid(resource.id) || !uuid(resource.projectId) || !uuid(resource.cardId)
    || resource.channelId !== undefined || resource.fileId !== undefined || resource.requestId !== undefined) fail();
  if (request.method !== "GET") fail(400);
  await emptyBody(request);
  let card;
  try {
    card = protocol(CompanyBoardCardSchema, await rpc("company_board_card_read", {
      p_actor: owner.principal, p_company: resource.id, p_card: resource.cardId,
    }));
  } catch (error) {
    if (error instanceof MatrixAuthorityError && error.status === 404) return boardCardNotFound();
    throw error;
  }
  if (card.companyId !== resource.id || card.cardId !== resource.cardId) fail();
  if (card.projectId !== resource.projectId) return boardCardNotFound();
  return reply(card);
}

async function emptyBody(request: Request): Promise<void> {
  try {
    await readBoundedEmpty(request);
  } catch {
    fail(400);
  }
}

async function inputBody(request: Request): Promise<ObjectValue> {
  if (request.headers.get("content-type") !== "application/json") fail(400);
  try {
    const parsed = await readBoundedJson(request, 4096);
    if (!object(parsed)) fail(400);
    return parsed;
  } catch (error) {
    if (error instanceof MatrixAuthorityError) throw error;
    fail(400);
  }
  return fail(400);
}

interface TeamSpaceAuthorityConfiguration {
  adminEnabled(): boolean;
  channelAdmissionSupported(): boolean;
  companyConversationsSupported(): boolean;
  channelAdmissionEnabled(): boolean;
  companyConversationsEnabled(): boolean;
  roomControllerReady(): boolean;
  inviteLinkPepper(): string | undefined;
  inviteLinkOrigin(): string;
  emailInvitations?: CompanyEmailInvitationService;
}

const teamSpaceOff: TeamSpaceAuthorityConfiguration = {
  adminEnabled: () => false,
  channelAdmissionSupported: () => false,
  companyConversationsSupported: () => false,
  channelAdmissionEnabled: () => false,
  companyConversationsEnabled: () => false,
  roomControllerReady: () => false,
  inviteLinkPepper: () => undefined,
  inviteLinkOrigin: () => "https://atumplatform.com",
};

function protocol<T>(schema: { safeParse(value: unknown): { success: true; data: T } | { success: false } }, value: unknown): T {
  const parsed = schema.safeParse(value);
  if (!parsed.success) fail();
  return parsed.data;
}

function protocolInput<T>(schema: { safeParse(value: unknown): { success: true; data: T } | { success: false } }, value: unknown): T {
  const parsed = schema.safeParse(value);
  if (!parsed.success) fail(400);
  return parsed.data;
}

function inviteLinkDigest(token: string, pepper: string | undefined): string {
  const digest = inviteLinkTokenDigest(token, pepper);
  if (digest === null) fail();
  return digest;
}

function teamSpaceReply(value: unknown): Response {
  const response = reply(value, 200, true);
  response.headers.set("Pragma", "no-cache");
  return response;
}

async function teamSpaceAuthorityCommand(owner: DomainIdentity, request: Request, resource: MatrixCompanyResource,
  rpc: Rpc, configuration: TeamSpaceAuthorityConfiguration): Promise<Response> {
  const policyProfile = request.headers.get(COMPANY_POLICY_PROFILE_HEADER);
  if (policyProfile !== null && (!["1.1", "1.2", "1.3"].includes(policyProfile)
    || !["admin-read", "policy-update"].includes(resource.action)
    || request.headers.get(COMPANY_WIRE_HEADER) !== "1.3")) fail(400);
  if (resource.action === "company-capabilities") {
    if (request.method !== "GET" || resource.id !== undefined || resource.invitationId !== undefined
      || resource.linkId !== undefined) fail(400);
    await emptyBody(request);
    const inviteProfile = request.headers.get(COMPANY_INVITES_PROFILE_HEADER);
    const companyWorkProfile = request.headers.get(COMPANY_WORK_CAPABILITY_HEADER);
    if (companyWorkProfile !== null) {
      const wireHeader = request.headers.get(COMPANY_WIRE_HEADER);
      const flagEnabled = companyWorkRolloutEnabled(process.env);
      if (inviteProfile !== null || companyWorkProfile !== "1" || !flagEnabled) {
        const evaluated = evaluateCompanyCapabilitiesProfile({
          companyWorkHeader: companyWorkProfile,
          companyInvitesHeader: inviteProfile,
          wireHeader,
          flagEnabled,
          memberships: {},
        });
        if (evaluated.kind === "conflict_400") {
          const response = reply({ error: evaluated.error }, 400, true);
          response.headers.set("Pragma", "no-cache");
          return response;
        }
        if (evaluated.kind === "company_work") {
          return teamSpaceReply(protocol(CompanyWorkCapabilitiesResponseSchema, evaluated.body));
        }
      }
      let memberships: Record<string, { entitled: boolean; enabled: boolean; lookupFailed?: boolean } | null> = {};
      try {
        const targetAudience = companyWorkTargetAudience(process.env);
        let fastCapabilities: unknown;
        let useLegacyCapabilities = false;
        try {
          fastCapabilities = await rpc("company_work_capabilities_list", {
            p_actor: owner.principal,
          });
        } catch (error) {
          const code = object(error) ? error.code : undefined;
          if (code === "42883" || code === "PGRST202") {
            useLegacyCapabilities = true;
          } else {
            throw error;
          }
        }
        if (!useLegacyCapabilities) {
          if (
            !object(fastCapabilities)
            || (fastCapabilities.audience !== "internal" && fastCapabilities.audience !== "public")
            || !Array.isArray(fastCapabilities.companies)
            || fastCapabilities.companies.length > 100
          ) {
            fail();
          }
          const entitled = fastCapabilities.audience === "internal" || targetAudience === "public";
          const seen = new Set<string>();
          const entries: Array<readonly [string, { entitled: boolean; enabled: boolean; lookupFailed?: boolean }]> = [];
          for (const item of fastCapabilities.companies) {
            if (!object(item) || !uuid(item.companyId) || seen.has(item.companyId)) {
              fail();
            }
            seen.add(item.companyId);
            if (item.lookupFailed === true || typeof item.workEnabled !== "boolean") {
              entries.push([item.companyId, { entitled: false, enabled: false, lookupFailed: true }] as const);
            } else {
              entries.push([item.companyId, { entitled, enabled: item.workEnabled }] as const);
            }
          }
          memberships = Object.fromEntries(entries);
        } else {
          const entitled = await isCompanyWorkCallerEntitled(rpc, owner.principal, targetAudience);
          const listedRaw = await rpc("company_workspace_command", {
            p_actor: owner.principal,
            p_operation: "list",
            p_company: null,
            p_input: {},
          });
          const listed = listResult(listedRaw);
          const entries = await Promise.all(
            listed.companies.map(async (item) => {
              try {
                const readRaw = await rpc("company_work_read", {
                  p_actor: owner.principal,
                  p_company: item.id,
                });
                if (object(readRaw) && readRaw.ok === true && typeof readRaw.workEnabled === "boolean") {
                  return [item.id, { entitled, enabled: readRaw.workEnabled }] as const;
                }
                return [item.id, { entitled: false, enabled: false, lookupFailed: true }] as const;
              } catch {
                return [item.id, { entitled: false, enabled: false, lookupFailed: true }] as const;
              }
            }),
          );
          memberships = Object.fromEntries(entries);
        }
      } catch {
        // Failed entitlement or roster lookup omits companies rather than failing the response (§10.4).
        memberships = {};
      }
      const evaluated = evaluateCompanyCapabilitiesProfile({
        companyWorkHeader: companyWorkProfile,
        companyInvitesHeader: null,
        wireHeader,
        flagEnabled: true,
        memberships,
      });
      if (evaluated.kind === "company_work") {
        return teamSpaceReply(protocol(CompanyWorkCapabilitiesResponseSchema, evaluated.body));
      }
      fail();
    }
    if (inviteProfile !== null) {
      if (inviteProfile !== "1" && inviteProfile !== "2" && inviteProfile !== "3") fail(400);
      const active = configuration.adminEnabled();
      const email = configuration.emailInvitations;
      let linkReady = false;
      try {
        inviteLinkDigest("configuration-probe", configuration.inviteLinkPepper());
        const origin = new URL(configuration.inviteLinkOrigin());
        linkReady = origin.protocol === "https:" && origin.username === "" && origin.password === "";
      } catch { /* Missing or malformed configuration is reported per operation. */ }
      if (inviteProfile === "2" || inviteProfile === "3") {
        const creation = !active ? "inactive" : email?.enabled() === true ? "ready" : "not_configured";
        const delivery = email?.deliveryConfigured() === true ? "ready" : "not_configured";
        const autoClaim = active && email?.enabled() === true ? email.autoClaimState() : "verification_required";
        const profile2 = {
          schemaVersion: 2,
          directoryInvite: active ? "ready" : "inactive",
          // One field to gate the email method: every prerequisite, in the order a fix would be needed.
          emailInvite: creation !== "ready" ? creation : delivery !== "ready" ? "delivery_unavailable"
            : autoClaim !== "active" ? "verification_required" : "ready",
          emailCreation: creation,
          emailDelivery: delivery,
          inviteLink: !active ? "inactive" : linkReady ? "ready" : "not_configured",
          emailAutoClaim: autoClaim,
        };
        // Profile 3 is profile 2 plus the install-level direct-add signal (spec/company-invites/v3).
        if (inviteProfile === "3") return teamSpaceReply(protocol(CompanyInviteCapabilities3Schema,
          { ...profile2, schemaVersion: 3, directAdd: active ? "ready" : "inactive" }));
        return teamSpaceReply(protocol(CompanyInviteCapabilities2Schema, profile2));
      }
      return teamSpaceReply(protocol(CompanyInviteCapabilitiesSchema, {
        schemaVersion: 1,
        directoryInvite: active ? "ready" : "inactive",
        emailInvite: !active ? "inactive" : email?.enabled() === true ? "delivery_unavailable" : "not_configured",
        emailCreation: !active ? "inactive" : email?.enabled() === true ? "ready" : "not_configured",
        emailDelivery: "not_implemented",
        inviteLink: !active ? "inactive" : linkReady ? "ready" : "not_configured",
        emailAutoClaim: active && email?.enabled() === true ? email.autoClaimState() : "verification_required",
      }));
    }
    if (request.headers.get(COMPANY_WIRE_HEADER) === "1.10") {
      return teamSpaceReply(protocol(CompanyCapabilities110ResponseSchema, {
        schemaVersion: 11,
        wireVersion: "1.10",
        supportedWireVersions: ["1", "1.1", "1.2", "1.3", "1.4", "1.5", "1.6", "1.7", "1.8",
          ...(configuration.emailInvitations?.enabled() === true ? ["1.9"] : []), "1.10"],
        features: { directoryInvitations: true },
      }));
    }
    if (request.headers.get(COMPANY_WIRE_HEADER) === "1.9") {
      const email = configuration.emailInvitations;
      const enabled = email?.enabled() === true;
      return teamSpaceReply({
        schemaVersion: 10,
        wireVersion: "1.9",
        supportedWireVersions: enabled
          ? ["1", "1.1", "1.2", "1.3", "1.4", "1.5", "1.6", "1.7", "1.8", "1.9"]
          : ["1", "1.1", "1.2", "1.3", "1.4", "1.5", "1.6", "1.7", "1.8"],
        features: { emailInvitations: enabled,
          emailAutoClaim: enabled ? email!.autoClaimState() : "verification_required" },
      });
    }
    const supported = ["1", "1.1", "1.2", "1.3"];
    if (configuration.channelAdmissionSupported()) supported.push("1.4");
    if (configuration.companyConversationsSupported()) {
      if (!configuration.channelAdmissionSupported()) fail();
      supported.push("1.5");
    }
    return teamSpaceReply(protocol(CompanyCapabilities13ResponseSchema, {
      schemaVersion: 4,
      wireVersion: "1.3",
      supportedWireVersions: supported,
      features: {
        ownership: true,
        invitationLifecycle: true,
        capabilityDiscovery: true,
        channelAdmission: configuration.channelAdmissionSupported(),
        companyConversations: configuration.companyConversationsSupported(),
      },
      activation: {
        teamAdmin: configuration.adminEnabled() ? "active" : "inactive",
        channelAdmission: configuration.channelAdmissionEnabled() ? "active" : "inactive",
        companyConversations: configuration.companyConversationsEnabled() ? "active" : "inactive",
      },
      controller: { roomReconciliation: configuration.roomControllerReady() ? "ready" : "not_ready" },
    }));
  }

  if (resource.action === "email-invitation-status") {
    if (request.headers.get(COMPANY_WIRE_HEADER) !== "1.9" || request.headers.get(COMPANY_INVITES_PROFILE_HEADER) !== "2")
      return reply({ error: "matrix_404" }, 404, true);
    const email = configuration.emailInvitations;
    if (!configuration.adminEnabled() || email?.enabled() !== true || request.method !== "GET"
      || !uuid(resource.id) || !uuid(resource.invitationId) || resource.linkId !== undefined) fail(400);
    await emptyBody(request);
    return teamSpaceReply(protocol(CompanyEmailInvitationStatus19ResponseSchema,
      await email.mailStatus(owner, resource.id, resource.invitationId)));
  }

  if (resource.action === "email-invitation-create" || resource.action === "email-invitation-claim") {
    if (request.headers.get(COMPANY_WIRE_HEADER) !== "1.9")
      return reply({ error: "matrix_404" }, 404, true);
    const email = configuration.emailInvitations;
    if (!configuration.adminEnabled() || email?.enabled() !== true || request.method !== "POST") fail();
    const input = await inputBody(request);
    if (resource.action === "email-invitation-create") {
      if (!uuid(resource.id) || resource.invitationId !== undefined || resource.linkId !== undefined) fail(400);
      return teamSpaceReply(await email.create(owner, resource.id, input));
    }
    if (resource.id !== undefined || resource.invitationId !== undefined || resource.linkId !== undefined) fail(400);
    return teamSpaceReply(await email.claim(owner, input));
  }

  if (resource.action === "invitation-self-directory") {
    if (!["1.6", "1.8"].includes(String(request.headers.get(COMPANY_WIRE_HEADER))))
      return reply({ error: "matrix_404" }, 404, true);
    if (!configuration.adminEnabled()) fail();
    if (request.method !== "GET" || resource.id !== undefined
      || resource.invitationId !== undefined || resource.linkId !== undefined) fail(400);
    await emptyBody(request);
    return teamSpaceReply(protocol(CompanyInvitationSelfDirectory16ResponseSchema,
      await rpc("company_invitation_self_read_v16", { p_actor: owner.principal })));
  }

  if (resource.action === "set-avatar") {
    if (!["1.7", "1.8"].includes(String(request.headers.get(COMPANY_WIRE_HEADER))))
      return reply({ error: "matrix_404" }, 404, true);
    if (!configuration.adminEnabled()) fail();
    if (request.method !== "POST" || !uuid(resource.id) || resource.invitationId !== undefined
      || resource.linkId !== undefined) fail(400);
    const input = protocolInput(CompanyAvatarSet17RequestSchema, await inputBody(request));
    return teamSpaceReply(protocol(CompanyAvatarSet17ResponseSchema,
      await rpc("company_set_avatar", { p_actor: owner.principal, p_company: resource.id, p_input: input })));
  }

  if (resource.action === "member-add" || resource.action === "member-add-readiness") {
    // Direct add (company-workspace/1.12, SQL 0409). Opt-in by wire; any other wire sees no such route.
    if (request.headers.get(COMPANY_WIRE_HEADER) !== "1.12") return reply({ error: "matrix_404" }, 404, true);
    if (!configuration.adminEnabled()) fail();
    if (!uuid(resource.id) || resource.invitationId !== undefined || resource.linkId !== undefined) fail(400);
    if (resource.action === "member-add-readiness") {
      if (request.method !== "GET") fail(400);
      await emptyBody(request);
      return teamSpaceReply(protocol(CompanyMemberAddReadiness112ResponseSchema,
        await rpc("company_member_add_readiness_v112", { p_actor: owner.principal, p_company: resource.id })));
    }
    if (request.method !== "POST") fail(400);
    const add = protocolInput(CompanyMemberAdd112RequestSchema, await inputBody(request));
    if (add.target.kind === "email") {
      // An address never adds directly (its ownership is unproven and an add that worked only for accounts
      // would reveal which addresses have one). It is an address-bound invitation under the member-add receipt,
      // created without any account lookup, and answered alike for every address.
      const email = configuration.emailInvitations;
      if (email?.enabled() !== true) fail();
      return teamSpaceReply(protocol(CompanyMemberAdd112ResponseSchema, await email.memberAdd(owner, resource.id,
        { requestId: add.requestId, email: add.target.email, locale: add.target.locale, role: add.role })));
    }
    return teamSpaceReply(protocol(CompanyMemberAdd112ResponseSchema, await rpc("company_member_add_v112", {
      p_actor: owner.principal, p_company: resource.id,
      p_input: { requestId: add.requestId, target: { kind: "matrixUser", memberMatrixUser: add.target.memberMatrixUser },
        role: add.role },
    })));
  }

  const linkAction = resource.action.startsWith("invite-link-");
  const wire = request.headers.get(COMPANY_WIRE_HEADER);
  if (!(linkAction ? ["1.2", "1.3", "1.4", "1.5", "1.6", "1.8"].includes(String(wire)) : ["1.3", "1.4", "1.5", "1.6", "1.8"].includes(String(wire))
    || wire === "1.10" && INVITATION_110_ACTIONS.has(resource.action)))
    return reply({ error: "matrix_404" }, 404, true);
  if (!configuration.adminEnabled()) fail();

  if (linkAction) {
    if (resource.action === "invite-link-list") {
      if (request.method !== "GET" || !uuid(resource.id) || resource.linkId !== undefined) fail(400);
      await emptyBody(request);
      if (wire === "1.8") return companyCollectionPage18(owner, request, rpc, resource.id, null, "invite_links",
        CompanyInviteLinkPage18ResponseSchema);
      return teamSpaceReply(protocol(CompanyInviteLinkListResponseSchema,
        await rpc("company_invite_link_command", { p_actor: owner.principal, p_operation: "list",
          p_company: resource.id, p_link: null, p_request: null, p_input: {}, p_token_digest: null })));
    }
    if (request.method !== "POST") fail(400);
    const body = await inputBody(request);
    if (resource.action === "invite-link-create") {
      if (!uuid(resource.id) || resource.linkId !== undefined) fail(400);
      const input = protocol(CompanyInviteLinkCreateRequestSchema, body);
      const token = randomBytes(32).toString("base64url");
      const result = await rpc("company_invite_link_command", { p_actor: owner.principal, p_operation: "create",
        p_company: resource.id, p_link: randomUUID(), p_request: input.requestId, p_input: input,
        p_token_digest: inviteLinkDigest(token, configuration.inviteLinkPepper()) });
      const answer = object(result) && result.replayed === false && object(result.link)
        ? { ...result, link: { ...result.link, url: `${configuration.inviteLinkOrigin()}/j#${token}` } } : result;
      return teamSpaceReply(protocol(CompanyInviteLinkCreateResponseSchema, answer));
    }
    if (resource.action === "invite-link-revoke") {
      if (!uuid(resource.id) || !uuid(resource.linkId)) fail(400);
      const input = protocol(CompanyInviteLinkRevokeRequestSchema, body);
      return teamSpaceReply(protocol(CompanyInviteLinkRevokeResponseSchema,
        await rpc("company_invite_link_command", { p_actor: owner.principal, p_operation: "revoke",
          p_company: resource.id, p_link: resource.linkId, p_request: input.requestId,
          p_input: input, p_token_digest: null })));
    }
    if (resource.action === "invite-link-preview") {
      if (resource.id !== undefined || resource.linkId !== undefined) fail(400);
      const input = protocol(CompanyInviteLinkPreviewRequestSchema, body);
      return teamSpaceReply(protocol(CompanyInviteLinkPreviewResponseSchema,
        await rpc("company_invite_link_command", { p_actor: owner.principal, p_operation: "preview",
          p_company: null, p_link: null, p_request: null, p_input: {},
          p_token_digest: inviteLinkDigest(input.token, configuration.inviteLinkPepper()) })));
    }
    if (resource.action === "invite-link-redeem") {
      if (resource.id !== undefined || resource.linkId !== undefined) fail(400);
      const input = protocol(CompanyInviteLinkRedeemRequestSchema, body);
      return teamSpaceReply(protocol(CompanyInviteLinkRedeemResponseSchema,
        await rpc("company_invite_link_command", { p_actor: owner.principal, p_operation: "redeem",
          p_company: null, p_link: null, p_request: input.requestId, p_input: { requestId: input.requestId },
          p_token_digest: inviteLinkDigest(input.token, configuration.inviteLinkPepper()) })));
    }
    return fail(400);
  }

  if (!uuid(resource.id)) fail(400);
  if (resource.action === "admin-read") {
    if (request.method !== "GET" || resource.invitationId !== undefined) fail(400);
    await emptyBody(request);
    if (policyProfile === "1.3") return teamSpaceReply(protocol(CompanyAdminSnapshotPolicy3ResponseSchema,
      await rpc("company_admin_command_policy_v13", { p_actor: owner.principal, p_operation: "read",
        p_company: resource.id, p_subject: null, p_input: {} })));
    if (policyProfile === "1.2") return teamSpaceReply(protocol(CompanyAdminSnapshotPolicy12ResponseSchema,
      await rpc("company_admin_command_policy_v12", { p_actor: owner.principal, p_operation: "read",
        p_company: resource.id, p_subject: null, p_input: {} })));
    if (policyProfile === "1.1") return teamSpaceReply(protocol(CompanyAdminSnapshotPolicy11ResponseSchema,
      await rpc("company_admin_command_policy_v11", { p_actor: owner.principal, p_operation: "read",
        p_company: resource.id, p_subject: null, p_input: {} })));
    if (wire === "1.8") {
      const collection = new URL(request.url).searchParams.get("collection");
      if (collection === "members") return companyCollectionPage18(owner, request, rpc, resource.id, null, "members",
        CompanyMemberPage18ResponseSchema, true);
      if (collection === "invitations") return companyCollectionPage18(owner, request, rpc, resource.id, null, "invitations",
        CompanyInvitationPage18ResponseSchema, true);
      fail(400);
    }
    if (wire === "1.10") return teamSpaceReply(protocol(CompanyAdminSnapshot110ResponseSchema,
      await rpc("company_admin_command_wire", { p_actor: owner.principal, p_wire: "1.10", p_operation: "read",
        p_company: resource.id, p_subject: null, p_input: {} })));
    return teamSpaceReply(protocol(CompanyAdminSnapshot13ResponseSchema,
      await rpc("company_admin_command", { p_actor: owner.principal, p_operation: "read",
        p_company: resource.id, p_subject: null, p_input: {} })));
  }
  if (request.method !== "POST") fail(400);
  const body = await inputBody(request);
  let operation: string;
  let input: ObjectValue;
  let subject: string | null = null;
  let responseSchema: { safeParse(value: unknown): { success: true; data: unknown } | { success: false } };
  if (resource.action === "role-change") {
    operation = "role-change";
    input = protocol(CompanyRoleChange13RequestSchema, body);
    responseSchema = CompanyRoleChange13ResponseSchema;
  } else if (resource.action === "ownership-transfer") {
    operation = "transfer-owner";
    input = protocol(CompanyOwnershipTransfer13RequestSchema, body);
    responseSchema = CompanyOwnershipTransfer13ResponseSchema;
  } else if (resource.action === "policy-update") {
    operation = "policy-update";
    input = policyProfile === "1.3" ? protocolInput(CompanyPolicyUpdate3RequestSchema, body) : policyProfile === "1.2" ? protocolInput(CompanyPolicyUpdate12RequestSchema, body) : policyProfile === "1.1" ? protocolInput(CompanyPolicyUpdate11RequestSchema, body)
      : protocol(CompanyPolicyUpdate13RequestSchema, body);
    responseSchema = policyProfile === "1.3" ? CompanyPolicyUpdate3ResponseSchema : policyProfile === "1.2" ? CompanyPolicyUpdate12ResponseSchema : policyProfile === "1.1" ? CompanyPolicyUpdate11ResponseSchema : CompanyPolicyUpdate13ResponseSchema;
  } else if (resource.action === "invitation-create") {
    operation = "invitation-create";
    input = wire === "1.10" ? protocolInput(CompanyInvitationCreate110RequestSchema, body)
      : protocol(CompanyInvitationCreate13RequestSchema, body);
    responseSchema = wire === "1.10" ? CompanyInvitationCreate110ResponseSchema : CompanyInvitationCreate13ResponseSchema;
  } else if (resource.action === "invitation-accept" || resource.action === "invitation-decline") {
    if (!uuid(resource.invitationId)) fail(400);
    input = protocol(CompanyInvitationSelfAction13RequestSchema, body);
    const expected = resource.action === "invitation-accept" ? "accept" : "decline";
    if (input.action !== expected) fail(400);
    operation = `invitation-${expected}`;
    subject = resource.invitationId;
    responseSchema = wire === "1.10" ? CompanyInvitationMutation110ResponseSchema : CompanyInvitationMutation13ResponseSchema;
  } else if (resource.action === "invitation-cancel") {
    if (!uuid(resource.invitationId)) fail(400);
    operation = "invitation-cancel";
    input = protocol(CompanyInvitationAdminAction13RequestSchema, body);
    subject = resource.invitationId;
    responseSchema = wire === "1.10" ? CompanyInvitationMutation110ResponseSchema : CompanyInvitationMutation13ResponseSchema;
  } else if (resource.action === "invitation-resend") {
    if (!uuid(resource.invitationId)) fail(400);
    operation = "invitation-resend";
    input = protocol(CompanyInvitationResend13RequestSchema, body);
    subject = resource.invitationId;
    responseSchema = wire === "1.10" ? CompanyInvitationResend110ResponseSchema : CompanyInvitationResend13ResponseSchema;
  } else return fail(400);
  // The invitation family goes through the wire-keyed entry: 1.10 projects a nullable
  // handle, and 1.3-shaped wires refuse a handle-less invitation before any change.
  if (INVITATION_110_ACTIONS.has(resource.action)) {
    return teamSpaceReply(protocol(responseSchema, await rpc("company_admin_command_wire", {
      p_actor: owner.principal, p_wire: wire === "1.10" ? "1.10" : "1.3", p_operation: operation,
      p_company: resource.id, p_subject: subject, p_input: input,
    })));
  }
  return teamSpaceReply(protocol(responseSchema, await rpc(policyProfile === "1.3" ? "company_admin_command_policy_v13" : policyProfile === "1.2" ? "company_admin_command_policy_v12" : policyProfile === "1.1" ? "company_admin_command_policy_v11" : "company_admin_command", {
    p_actor: owner.principal, p_operation: operation, p_company: resource.id, p_subject: subject, p_input: input,
  })));
}

function mutationInput(action: Exclude<MatrixCompanyAction, "list" | "read">, value: ObjectValue): ObjectValue {
  const validRequest = uuid(value.requestId);
  if (!validRequest) fail(400);
  if (action === "create") {
    if (!exact(value, ["requestId", "displayName"]) || !printableTrimmed(value.displayName)) fail(400);
  } else if (action === "invite") {
    if (!exact(value, ["requestId", "memberPrincipal", "role"]) || !uuid(value.memberPrincipal) || !COMPANY_ROLES.has(value.role as string)) fail(400);
  } else if (action === "accept") {
    if (!exact(value, ["requestId", "invitationId"]) || !uuid(value.invitationId)) fail(400);
  } else if (action === "remove-member") {
    if (!exact(value, ["requestId", "memberPrincipal"]) || !uuid(value.memberPrincipal)) fail(400);
  } else if (action === "create-project") {
    if (!exact(value, ["requestId", "displayName"]) || !printableTrimmed(value.displayName)) fail(400);
  } else if (action === "project-member") {
    if (!exact(value, ["requestId", "projectId", "memberPrincipal", "included"])
      || !uuid(value.projectId) || !uuid(value.memberPrincipal) || typeof value.included !== "boolean") fail(400);
  } else fail(400);
  return value;
}

function fundingView(value: unknown, companyId: string) {
  if (!object(value) || !exact(value, ["schemaVersion", "companyId", "unit", "balances", "checkoutOpen", "funding", ...(Object.hasOwn(value, "lowBalanceNotice") ? ["lowBalanceNotice"] : [])])
    || value.schemaVersion !== 1 || value.companyId !== companyId || value.unit !== "micro_proton"
    || value.checkoutOpen !== false || !object(value.balances) || !object(value.funding)) fail();
  if (value.lowBalanceNotice !== undefined && value.lowBalanceNotice !== null && typeof value.lowBalanceNotice !== "string") fail();
  const b = value.balances;
  if (!exact(b, ["paid", "earned", "promo", "held", "available"])
    || !Object.values(b).every(v => safeInteger(v) && v >= 0)
    || b.available !== (b.paid as number) + (b.earned as number) + (b.promo as number)) fail();
  const policy = value.funding;
  if (!exact(policy, ["enabled", "taskLimit", "revision"]) || typeof policy.enabled !== "boolean"
    || !safeInteger(policy.revision) || policy.revision < 0
    || (policy.revision === 0
      ? policy.enabled || policy.taskLimit !== null
      : !safeInteger(policy.taskLimit) || policy.taskLimit < 1)) fail();
  return value;
}

async function fundingCommand(owner: DomainIdentity, request: Request, resource: MatrixCompanyResource, rpc: Rpc) {
  if (!uuid(resource.id)) fail(400);
  if (resource.action === "wallet") {
    if (request.method !== "GET") fail(400);
    await emptyBody(request);
    return reply(fundingView(await rpc("company_wallet", { p_actor: owner.principal, p_company: resource.id }), resource.id));
  }
  if (request.method !== "POST") fail(400);
  const value = await inputBody(request);
  if (!exact(value, ["requestId", "enabled", "taskLimit"]) || !uuid(value.requestId)
    || typeof value.enabled !== "boolean" || !safeInteger(value.taskLimit) || value.taskLimit < 1) fail(400);
  return reply(fundingView(await rpc("company_funding_configure", {
    p_actor: owner.principal, p_company: resource.id, p_request: value.requestId,
    p_enabled: value.enabled, p_task_limit: value.taskLimit,
  }), resource.id));
}

function reply(value: unknown, status = 200, vary = false): Response {
  const headers = vary ? { ...companyHeaders, Vary: COMPANY_WIRE_HEADER } : companyHeaders;
  return new Response(JSON.stringify(value), { status, headers });
}

function failure(error: unknown, vary = false,
  reasons: ReadonlySet<MatrixRefusalReason> = LEGACY_COMPANY_REFUSALS): Response {
  const status = error instanceof MatrixAuthorityError ? error.status : 503;
  const reason = error instanceof MatrixAuthorityError ? error.reason : undefined;
  const emailReason = reason?.startsWith("email_invite_") === true;
  const body = vary && reason !== undefined && reasons.has(reason)
    ? { error: `matrix_${status}`, details: { reason, ...(emailReason ? {
      retryable: !["email_invite_denied", "email_invite_claim_required"].includes(reason),
    } : {}) } } : { error: `matrix_${status}` };
  const response = reply(body, status, vary);
  if (error instanceof MatrixAuthorityError && status === 429 && error.retryAfterSeconds !== undefined)
    response.headers.set("Retry-After", String(error.retryAfterSeconds));
  return response;
}

function refusal(status: 404, reason: "invite_target_unavailable"): Response {
  return reply({ error: `matrix_${status}`, details: { reason } }, status, true);
}

function checkedTheme(result: unknown, id: string) {
  if (!object(result) || !exact(result, ["companyId", "theme"]) || result.companyId !== id) fail();
  return { companyId: id, theme: protocol(themeSummary, result.theme) };
}

async function readTheme(rpc: Rpc, owner: DomainIdentity, id: string) {
  return checkedTheme(await rpc("company_workspace_theme_read", { p_actor: owner.principal, p_company: id }), id);
}

async function companyDetail(request: Request, rpc: Rpc, owner: DomainIdentity, id: string,
  detail: ReturnType<typeof snapshot> | ReturnType<typeof snapshot11>, vary: boolean) {
  // Frozen clients validate exact keys. Only upgraded detail reads opt into this addition.
  if (request.headers.get("Atum-Company-Theme") !== "1") return reply(detail, 200, vary);
  const { theme } = await readTheme(rpc, owner, id);
  const response = reply({ ...detail, company: { ...detail.company, theme } }, 200, vary);
  response.headers.append("Vary", "Atum-Company-Theme");
  return response;
}

async function companyV112Create(owner: DomainIdentity, request: Request, rpc: Rpc) {
  if (request.method !== "POST") fail(400);
  const parsed = CompanyWorkspaceCreate112RequestSchema.safeParse(await inputBody(request));
  if (!parsed.success) fail(400);
  const raw = await rpc("company_workspace_create_v12", {
    p_actor: owner.principal,
    p_input: parsed.data,
  });
  if (!object(raw)) fail();
  const { bot, ...rest } = raw;
  const snap = snapshot11(rest, undefined);
  const parsedBot = CompanyWorkspaceCreateBotResultSchema.safeParse(bot);
  if (!parsedBot.success) fail();
  return reply({ ...snap, bot: parsedBot.data }, 200, true);
}

async function companyV11(owner: DomainIdentity, request: Request, resource: MatrixCompanyResource, rpc: Rpc) {
  const mutation = !["list", "read"].includes(resource.action);
  if (mutation) {
    if (request.method !== "POST") fail(400);
    if (resource.action === "create" ? resource.id !== undefined : !uuid(resource.id)) fail(400);
    const value = await inputBody(request);
    const input = mutationInput11(resource.action as MatrixCompanyAction, value);
    const result = await rpc("company_workspace_command_v11", {
      p_actor: owner.principal,
      p_operation: resource.action,
      p_company: resource.action === "create" ? null : resource.id,
      p_input: input,
    });
    if (sentinel(result) !== null) return refusal(404, "invite_target_unavailable");
    if (resource.action === "remove-member")
      return reply(removal11(result, resource.id!, input.memberRef as string), 200, true);
    if (resource.action === "leave") return reply(leave11(result, resource.id!), 200, true);
    return reply(snapshot11(result, resource.action === "create" ? undefined : resource.id), 200, true);
  }
  if (request.method !== "GET" || (resource.action === "read" && !uuid(resource.id))
    || (resource.action === "list" && resource.id !== undefined)) fail(400);
  await emptyBody(request);
  const result = await rpc("company_workspace_command_v11", {
    p_actor: owner.principal,
    p_operation: resource.action,
    p_company: resource.action === "read" ? resource.id : null,
    p_input: {},
  });
  return resource.action === "list" ? reply(list11(result), 200, true)
    : companyDetail(request, rpc, owner, resource.id!, snapshot11(result, resource.id), true);
}

type CompanyFileFailureReason = "invalid" | "denied" | "not_found" | "space_preparing"
  | "upload_incomplete" | "upload_unknown" | "version_conflict" | "limit" | "provider_unavailable";

function companyFileFailure(status: 400 | 403 | 404 | 409 | 429 | 503,
  reason: CompanyFileFailureReason, retryAfterSeconds?: number): Response {
  const errcode = ({
    400: "matrix_invalid", 403: "matrix_denied", 404: "matrix_not_found",
    409: "matrix_conflict", 429: "matrix_limit", 503: "matrix_unavailable",
  } as const)[status];
  const retry = Number.isSafeInteger(retryAfterSeconds) && retryAfterSeconds! >= 1 && retryAfterSeconds! <= 86400
    ? retryAfterSeconds : undefined;
  const response = reply({
    schemaVersion: 1,
    status,
    headers: { cacheControl: "no-store", ...(retry === undefined ? {} : { retryAfterSeconds: retry }) },
    body: { errcode, reason },
  }, status);
  if (retry !== undefined) response.headers.set("Retry-After", String(retry));
  return response;
}

function companyFileFailureFrom(error: unknown): Response {
  const status = error instanceof MatrixAuthorityError && [400, 403, 404, 409, 429].includes(error.status)
    ? error.status as 400 | 403 | 404 | 409 | 429 : 503;
  const reason = ({
    400: "invalid", 403: "denied", 404: "not_found", 409: "version_conflict",
    429: "limit", 503: "provider_unavailable",
  } as const)[status];
  return companyFileFailure(status, reason,
    error instanceof MatrixAuthorityError ? error.retryAfterSeconds : undefined);
}

/** A disabled company surface is indistinguishable from any unavailable dependency. */
export function matrixCompanyWorkspace(
  rpc: Rpc,
  enabled: boolean | (() => boolean),
  fundingEnabled: boolean | (() => boolean) = false,
  files: CompanyFilesConfiguration = { enabled: () => false },
  projectSources: CompanyProjectSourcesConfiguration = { enabled: () => false },
  projectReader: CompanyProjectReaderConfiguration = { enabled: () => false },
  projectBrief: CompanyProjectBriefConfiguration = { enabled: () => false },
  teamSpace: TeamSpaceAuthorityConfiguration = teamSpaceOff,
  companyFundingV2?: CompanyFundingV2Configuration,
  companyBoard: CompanyBoardConfiguration = { enabled: () => false },
  companyAI: CompanyAIConfiguration = { enabled: () => false },
  companyPrivateCos: CompanyPrivateCosConfiguration = { enabled: () => false },
  storeMas?: Pick<MasAuthority, "agentUser">,
): MatrixCompanyWorkspace {
  const available = () => typeof enabled === "function" ? enabled() : enabled;
  return async (owner, request, resource) => {
    let wireV11 = false;
    let wireV111 = false;
    try {
      // Every branch below, including the wallet-v2 family, is inside the company
      // surface's own switch: a disabled workspace serves nothing.
      if (!available()) throw new MatrixAuthorityError(503);
      if (resource.action.startsWith("team-space-")) {
        return await teamSpaceWave2(rpc, process.env)(owner, request, resource.action as TeamSpaceWave2Action,
          resource.id, resource.channelId ?? resource.scheduledPostId);
      }
      if (resource.action.startsWith("store-")) return companyStore(rpc, undefined, undefined, undefined, storeMas)(owner, request, { ...resource, action: resource.action as CompanyStoreAction });
      if (resource.action === "company-ai-profile" || resource.action === "private-cos-profile") {
        const { companyCosProfileNative } = await import("./company-cos-profile.ts");
        return companyCosProfileNative(rpc, resource.action === "company-ai-profile"
          ? companyAI.enabled : companyPrivateCos.enabled)(owner, request, resource.id ?? "",
          resource.action === "private-cos-profile");
      }
      if (resource.action === "company-bot-profile"
        || resource.action === "company-bot-handle"
        || resource.action === "company-bot-handle-check") {
        const {
          companyBotProfileNative,
          companyBotHandleNative,
          companyBotHandleCheckNative,
        } = await import("./company-bot-profile.ts");
        if (resource.action === "company-bot-profile") {
          const homeserver = () => {
            const raw = process.env.ATUM_MATRIX_SERVER_NAME?.trim();
            return raw ? raw : undefined;
          };
          return companyBotProfileNative(rpc, companyAI.enabled, { homeserver })(owner, request, resource.id ?? "");
        }
        if (resource.action === "company-bot-handle") {
          return companyBotHandleNative(rpc, companyAI.enabled)(owner, request, resource.id ?? "");
        }
        return companyBotHandleCheckNative(rpc, companyAI.enabled)(owner, request, resource.id ?? "");
      }
      if (resource.action === "company-ai-view" || resource.action === "company-ai-configure") {
        if (!uuid(resource.id)) throw new MatrixAuthorityError(400);
        const { companyAIIdentityNative } = await import("./company-ai-identity.ts");
        return companyAIIdentityNative(rpc, companyAI.enabled)(owner, request, resource.id);
      }
      if (resource.action === "company-ai-stop") {
        if (!uuid(resource.id) || !uuid(resource.taskId)) throw new MatrixAuthorityError(400);
        const { companyAIStopNative } = await import("./company-ai-execution.ts");
        return companyAIStopNative(rpc, companyAI.enabled)(owner, request, resource.id, resource.taskId);
      }
      if (resource.action === "onboarding-status" || resource.action === "onboarding-retry") {
        if (!uuid(resource.id)) throw new MatrixAuthorityError(400);
        const { companyOwnerDmOnboardingNative } = await import("./company-onboarding-s4.ts");
        return companyOwnerDmOnboardingNative(rpc, companyAI.enabled)(
          owner,
          request,
          resource.id,
          resource.action,
        );
      }
      if (resource.action.startsWith("private-cos-")) {
        if (!uuid(resource.id)) throw new MatrixAuthorityError(400);
        const { companyPrivateCosNative } = await import("./company-private-cos.ts");
        return companyPrivateCosNative(rpc, companyPrivateCos.enabled)(owner, request, {
          action: resource.action as MatrixCompanyPrivateCosAction,
          companyId: resource.id,
          ...(resource.taskId === undefined ? {} : { runId: resource.taskId }),
        });
      }
      if (resource.action.startsWith("board-")) {
        if (!companyBoard.enabled()) throw new MatrixAuthorityError(503);
        if (!uuid(resource.id)) throw new MatrixAuthorityError(400);
        const { companyBoardNativeRoute } = await import("./company-board-native.ts");
        const boardAction = resource.action as MatrixCompanyBoardAction;
        const paths: Record<MatrixCompanyBoardAction, readonly string[]> = {
          "board-list": [],
          "board-revision": ["revision"],
          "board-card": ["cards", resource.cardId ?? ""],
          "board-activity": ["cards", resource.cardId ?? "", "activity"],
          "board-search": ["search"],
          "board-command": ["commands"],
          "board-execution-capability": ["execution-capability"],
          "board-executions": ["cards", resource.cardId ?? "", "executions"],
        };
        return companyBoardNativeRoute(owner, rpc, companyBoard.executionEnabled?.() === true)(request, resource.id, paths[boardAction]);
      }
      const url = new URL(request.url);
      const pageV18 = request.headers.get(COMPANY_WIRE_HEADER) === "1.8"
        && ["admin-read", "invite-link-list", "browse-channels", "list-channels",
          "channel-members", "conversation-directory"].includes(resource.action);
      if (url.search && !pageV18) throw new MatrixAuthorityError(400);
      if (resource.action === "workspace-theme") {
        if (!uuid(resource.id)) fail(400);
        if (request.method === "GET") {
          await emptyBody(request);
          return reply(await readTheme(rpc, owner, resource.id));
        }
        if (request.method !== "PUT") fail(400);
        if (!teamSpace.adminEnabled()) fail();
        const input = protocolInput(themeInput, await inputBody(request));
        const result = await rpc("company_workspace_theme_write", { p_actor: owner.principal,
          p_company: resource.id, p_input: input, p_rgb: themeRgb(input) });
        const conflict = themeConflict.safeParse(result);
        if (conflict.success) return reply(conflict.data, 409);
        const response = checkedTheme(result, resource.id);
        if (response.theme.avatarRevision !== input.expectedAvatarRevision
          || response.theme.themeRevision !== input.expectedThemeRevision + 1) fail();
        return reply(response);
      }
      if (["wallet-v2", "wallet-packs-v2", "wallet-order-create-v2", "wallet-order-v2", "wallet-fund-v2"]
        .includes(resource.action)) {
        const { companyAIFundingHandlers, companyAIFundingRoute } = await import("./company-ai-funding.ts");
        const route = ({
          "wallet-v2": "wallet",
          "wallet-packs-v2": "packs",
          "wallet-order-create-v2": "create-order",
          "wallet-order-v2": "order",
          "wallet-fund-v2": "fund",
        } as const)[resource.action as MatrixCompanyFundingV2Action];
        const target: CompanyAIFundingRouteResource = route === "order"
          ? { action: route, companyId: resource.id ?? "", orderId: resource.orderId ?? "" }
          : { action: route, companyId: resource.id ?? "" };
        return companyAIFundingRoute(request, target, () => {
          if (!companyFundingV2?.enabled()) throw new MatrixAuthorityError(503);
          return companyAIFundingHandlers(companyFundingV2.options(owner));
        });
      }
      if (TEAM_SPACE_ACTIONS.has(resource.action)) {
        try { return await teamSpaceAuthorityCommand(owner, request, resource, rpc, teamSpace); }
        catch (error) { return failure(error, true, TEAM_SPACE_REFUSALS); }
      }
      if (resource.action.startsWith("conversation-")) {
        try {
          if (!teamSpace.companyConversationsEnabled()) fail();
          const response = await conversationV15Command(owner, request, resource, rpc);
          if (response.ok && process.env.ATUM_TEAM_SPACE_GROUP_DM_CONVERSION === "true")
            response.headers.set("Atum-Group-DM-Conversion", "true");
          return response;
        } catch (error) { return failure(error, true, TEAM_SPACE_REFUSALS); }
      }
      if (["reserve-file-v12", "publish-file-v12", "status-file-v12", "download-grant-file-v12",
        "preview-file-v12"].includes(resource.action)) {
        try { return await companyFileV12Command(owner, request, resource, rpc, files, teamSpace); }
        catch (error) { return companyFileV12Failure(error); }
      }
      if (["reserve-file", "status-file", "publish-file", "download-file"].includes(resource.action)) {
        try { return await companyFileCommand(owner, request, resource, rpc, files); }
        catch (error) { return companyFileFailureFrom(error); }
      }
      if (resource.action === "project-sources")
        return await companyProjectSourcesCommand(owner, request, resource, rpc, projectSources);
      if (resource.action === "project-reader")
        return await companyProjectReaderCommand(owner, request, resource, rpc, projectReader);
      if (resource.action === "project-brief" || resource.action === "project-brief-correction")
        return await companyProjectBriefCommand(owner, request, resource, rpc, projectBrief);
      if (resource.action === "project-brain-task")
        return await companyProjectBrainTaskCommand(owner, request, resource, rpc, projectBrief);
      const versioned = COMPANY_VERSIONED_SET.has(resource.action);
      const wire = versioned ? request.headers.get(COMPANY_WIRE_HEADER) : null;
      if (versioned && wire !== null && wire !== COMPANY_WIRE_V11 && wire !== COMPANY_WIRE_V111
        && wire !== COMPANY_WIRE_V112
        && wire !== "1.4" && wire !== "1.5"
        && wire !== "1.6" && wire !== "1.8")
        return reply({ error: "matrix_400" }, 400, true);
      wireV11 = versioned && wire === COMPANY_WIRE_V11;
      wireV111 = resource.action === "leave" && wire === COMPANY_WIRE_V111;
      const wireV112 = resource.action === "create" && wire === COMPANY_WIRE_V112;
      if (wire === COMPANY_WIRE_V111 && !wireV111) return reply({ error: "matrix_400" }, 400, true);
      if (wire === COMPANY_WIRE_V112 && !wireV112) return reply({ error: "matrix_400" }, 400, true);
      if (wireV112) return await companyV112Create(owner, request, rpc);
      if (resource.action === "leave" && !wireV11 && !wireV111) return reply({ error: "matrix_404" }, 404);
      if (COMPANY_CHANNEL_ACTIONS.includes(resource.action)) {
        if (wire === "1.4" || wire === "1.5" || wire === "1.6" || wire === "1.8") {
          try {
            if (!teamSpace.channelAdmissionEnabled()) fail();
            return await channelV14Command(owner, request, resource, rpc);
          } catch (error) { return failure(error, true, TEAM_SPACE_REFUSALS); }
        }
        if (!["list-channels", "read-channel", "create-channel", "archive-channel", "restore-channel"]
          .includes(resource.action)) return reply({ error: "matrix_404" }, 404, wireV11);
        return await channelCommand(owner, request, resource, rpc, wireV11);
      }
      if (resource.action === "wallet" || resource.action === "funding") {
        if (!(typeof fundingEnabled === "function" ? fundingEnabled() : fundingEnabled)) throw new MatrixAuthorityError(503);
        return await fundingCommand(owner, request, resource, rpc);
      }
      if (wireV11 || wireV111) return await companyV11(owner, request, resource, rpc);
      const mutation = !["list", "read"].includes(resource.action);
      if (mutation) {
        if (request.method !== "POST") throw new MatrixAuthorityError(400);
        if (resource.action === "create" ? resource.id !== undefined : !uuid(resource.id)) throw new MatrixAuthorityError(400);
        const input = mutationInput(resource.action as Exclude<MatrixCompanyAction, "list" | "read">, await inputBody(request));
        const result = await rpc("company_workspace_command", {
          p_actor: owner.principal,
          p_operation: resource.action,
          p_company: resource.action === "create" ? null : resource.id,
          p_input: input,
        });
        if (resource.action === "remove-member") return reply(removalAcknowledgement(result, resource.id!, input.memberPrincipal as string));
        return reply(snapshot(result, resource.action === "create" ? undefined : resource.id));
      }
      if (request.method !== "GET" || (resource.action === "read" && !uuid(resource.id))
        || (resource.action === "list" && resource.id !== undefined)) throw new MatrixAuthorityError(400);
      await emptyBody(request);
      const result = await rpc("company_workspace_command", {
        p_actor: owner.principal,
        p_operation: resource.action,
        p_company: resource.action === "read" ? resource.id : null,
        p_input: {},
      });
      return resource.action === "list" ? reply(listResult(result))
        : await companyDetail(request, rpc, owner, resource.id!, snapshot(result, resource.id), false);
    } catch (error) {
      return failure(error, wireV11 || wireV111,
        wireV111 ? COMPANY_LEAVE_111_REFUSALS : LEGACY_COMPANY_REFUSALS);
    }
  };
}

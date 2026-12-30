import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

/**
 * Humans-only Team Space, `atum.company-workspace/1.1` (`spec/company-workspace/v1.1`).
 * The 1.1 wire is selected by the request header and never carries a principal. v1 stays
 * byte compatible and is not modeled here; clients that probe with `schemaVersion` keep
 * their v1 parser. SQL authority: 0248.
 */
export const COMPANY_WORKSPACE_PROFILE = "atum.company-workspace/1.1" as const;
export const COMPANY_WORKSPACE_WIRE_HEADER = "Atum-Company-Wire" as const;
export const COMPANY_WORKSPACE_WIRE_VALUE = "1.1" as const;

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const generation = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const companyName = z.string().min(1).check(utf16Max(120));
const channelName = z.string().min(1).check(utf16Max(80));
const profileName = z.string().min(1).check(utf16Max(120));

/** A stored handle: lowercase ASCII, a letter first, 3 to 32 characters. */
export const CompanyHandleSchema = z.string().regex(/^[a-z][a-z0-9_]{2,31}$/u);
/** What a person typed: at most 33 bytes, a leading @ allowed, folded by the server. */
export const CompanyHandleInputSchema = z.string()
  .regex(/^@?[A-Za-z][A-Za-z0-9_]{2,31}$/u)
  .refine(value => new TextEncoder().encode(value).length <= 33, "a handle input is at most 33 bytes");

/** 32 random bytes, base64url: opaque, company scoped, stable across readmission. */
export const CompanyMemberRefSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
/** Only an mxc URI: the platform never projects an HTTP profile avatar onto this wire. */
export const CompanyAvatarUriSchema = z.string().regex(/^mxc:\/\/[A-Za-z0-9._-]{1,255}\/[A-Za-z0-9_-]{1,255}$/u);
export const CompanyRoleSchema = z.enum(["admin", "member"]);
export const CompanyMemberStateSchema = z.enum(["invited", "active", "revoking", "removed"]);
export const CompanyRevocationStateSchema = z.enum(["revoking", "removed"]);

export const CompanySchema = z.strictObject({
  id: uuid, displayName: companyName, role: CompanyRoleSchema, authorityGeneration: generation,
});

const visibleMember = {
  memberRef: CompanyMemberRefSchema, role: CompanyRoleSchema,
  state: z.enum(["invited", "active", "revoking"]), self: z.boolean(),
  handle: CompanyHandleSchema.nullable(), displayName: profileName.nullable(),
  avatarUri: CompanyAvatarUriSchema.optional(),
};
/** A live row. Removed rows keep the ref, role and state and no profile. */
export const CompanyMemberVisibleSchema = z.strictObject(visibleMember);
export const CompanyMemberWithheldSchema = z.strictObject({
  memberRef: CompanyMemberRefSchema, role: CompanyRoleSchema,
  state: z.literal("removed"), self: z.literal(false),
  handle: z.literal(null), displayName: z.literal(null),
});
export const CompanyMemberSchema = z.union([CompanyMemberVisibleSchema, CompanyMemberWithheldSchema]);

export const CompanyInviterSchema = z.strictObject({
  handle: CompanyHandleSchema.nullable(), displayName: profileName.nullable(),
});
export const CompanyInvitationSchema = z.strictObject({
  id: uuid, companyId: uuid, displayName: companyName, role: CompanyRoleSchema, inviter: CompanyInviterSchema,
});
export const CompanyProjectSchema = z.strictObject({
  id: uuid, displayName: companyName, memberRefs: z.array(CompanyMemberRefSchema).max(100),
  collaboration: z.literal("not_provisioned"),
});

export const CompanyListResponseSchema = z.strictObject({
  schemaVersion: z.literal(2),
  companies: z.array(CompanySchema).max(100),
  invitations: z.array(CompanyInvitationSchema).max(100),
  canCreate: z.boolean(),
}).refine(list => new Set(list.companies.map(item => item.id)).size === list.companies.length
  && new Set(list.invitations.map(item => item.id)).size === list.invitations.length,
"company and invitation ids are unique");

export const CompanySnapshotResponseSchema = z.strictObject({
  schemaVersion: z.literal(2),
  company: CompanySchema,
  members: z.array(CompanyMemberSchema).min(1).max(100),
  projects: z.array(CompanyProjectSchema).max(100),
  defaultChannelId: uuid.nullable(),
}).superRefine((snapshot, context) => {
  const refs = snapshot.members.map(item => item.memberRef);
  if (new Set(refs).size !== refs.length) context.addIssue({ code: "custom", path: ["members"], message: "memberRefs are unique" });
  if (new Set(snapshot.projects.map(item => item.id)).size !== snapshot.projects.length)
    context.addIssue({ code: "custom", path: ["projects"], message: "project ids are unique" });
  if (snapshot.company.role === "member" && snapshot.members.some(item => item.state !== "active"))
    context.addIssue({ code: "custom", path: ["members"], message: "a member sees active rows only" });
  const active = new Set(snapshot.members.filter(item => item.state === "active").map(item => item.memberRef));
  for (const project of snapshot.projects)
    if (project.memberRefs.some(ref => !active.has(ref)))
      context.addIssue({ code: "custom", path: ["projects"], message: "a project names only active members" });
});

export const CompanyRemovalResponseSchema = z.strictObject({
  schemaVersion: z.literal(2), companyId: uuid, memberRef: CompanyMemberRefSchema,
  state: CompanyRevocationStateSchema, authorityGeneration: generation,
});
export const CompanyLeaveResponseSchema = z.strictObject({
  schemaVersion: z.literal(2), companyId: uuid, state: CompanyRevocationStateSchema,
  retired: z.boolean(), authorityGeneration: generation,
});

export const CompanyChannelSchema = z.strictObject({
  id: uuid, companyId: uuid, displayName: channelName, visibility: z.literal("company"),
  state: z.enum(["provisioning", "active", "archived"]), projectId: uuid.nullable(),
  authorityGeneration: generation, channelGeneration: generation, systemKey: z.literal("default").optional(),
});
export const CompanyRoomSchema = z.union([
  z.strictObject({ state: z.enum(["not_provisioned", "provisioning", "reconciling", "failed"]), roomId: z.literal(null) }),
  z.strictObject({ state: z.literal("ready"), roomId: z.string().regex(/^![!-9;-~]{1,255}:[!-~]{1,255}$/u) }),
]);
export const CompanyChannelSnapshotSchema = z.strictObject({
  schemaVersion: z.literal(2), channel: CompanyChannelSchema,
  memberCount: z.number().int().min(1).max(100), room: CompanyRoomSchema,
});
export const CompanyChannelDirectorySchema = z.strictObject({
  schemaVersion: z.literal(2), channels: z.array(CompanyChannelSnapshotSchema).max(100),
}).refine(directory => new Set(directory.channels.map(item => item.channel.id)).size === directory.channels.length,
  "channel ids are unique");

export const CompanyInviteRequestSchema = z.strictObject({
  requestId: uuid, memberHandle: CompanyHandleInputSchema, role: CompanyRoleSchema,
});
export const CompanyRemoveMemberRequestSchema = z.strictObject({
  requestId: uuid, memberRef: CompanyMemberRefSchema,
});
export const CompanyLeaveRequestSchema = z.strictObject({ requestId: uuid });
export const CompanyProjectMemberRequestSchema = z.strictObject({
  requestId: uuid, projectId: uuid, memberRef: CompanyMemberRefSchema, included: z.boolean(),
});

export const CompanyRefusalReasonSchema = z.enum([
  "invite_target_unavailable", "invite_lookup_limited", "company_creation_closed", "last_admin",
]);
export const CompanyErrorSchema = z.union([
  z.strictObject({ error: z.enum(["matrix_400", "matrix_401", "matrix_403", "matrix_404", "matrix_409", "matrix_429", "matrix_503"]) }),
  z.strictObject({ error: z.literal("matrix_404"), details: z.strictObject({ reason: z.literal("invite_target_unavailable") }) }),
  z.strictObject({ error: z.literal("matrix_429"), details: z.strictObject({ reason: z.literal("invite_lookup_limited") }) }),
  z.strictObject({ error: z.literal("matrix_403"), details: z.strictObject({ reason: z.literal("company_creation_closed") }) }),
  z.strictObject({ error: z.literal("matrix_409"), details: z.strictObject({ reason: z.literal("last_admin") }) }),
]);

export type Company = z.infer<typeof CompanySchema>;
export type CompanyMember = z.infer<typeof CompanyMemberSchema>;
export type CompanyInvitation = z.infer<typeof CompanyInvitationSchema>;
export type CompanyListResponse = z.infer<typeof CompanyListResponseSchema>;
export type CompanySnapshotResponse = z.infer<typeof CompanySnapshotResponseSchema>;
export type CompanyRemovalResponse = z.infer<typeof CompanyRemovalResponseSchema>;
export type CompanyLeaveResponse = z.infer<typeof CompanyLeaveResponseSchema>;
export type CompanyChannel = z.infer<typeof CompanyChannelSchema>;
export type CompanyChannelSnapshot = z.infer<typeof CompanyChannelSnapshotSchema>;
export type CompanyChannelDirectory = z.infer<typeof CompanyChannelDirectorySchema>;
export type CompanyInviteRequest = z.infer<typeof CompanyInviteRequestSchema>;
export type CompanyRemoveMemberRequest = z.infer<typeof CompanyRemoveMemberRequestSchema>;
export type CompanyLeaveRequest = z.infer<typeof CompanyLeaveRequestSchema>;
export type CompanyProjectMemberRequest = z.infer<typeof CompanyProjectMemberRequestSchema>;
export type CompanyRefusalReason = z.infer<typeof CompanyRefusalReasonSchema>;
export type CompanyError = z.infer<typeof CompanyErrorSchema>;

/**
 * `atum.company-workspace/1.2` (`spec/company-workspace/v1.2`, B19 S5): admin-created invite
 * links. Additive over 1.1 — every 1.1 message is unchanged and keeps `schemaVersion: 2`;
 * only the invite-link messages are new and carry `schemaVersion: 3`. A token is a bearer
 * capability: only the first create answer projects it, and only inside `link.url`.
 */
export const COMPANY_INVITE_LINK_PROFILE = "atum.company-workspace/1.2" as const;
export const COMPANY_INVITE_LINK_WIRE_VALUE = "1.2" as const;
export const COMPANY_INVITE_LINK_SCHEMA_VERSION = 3 as const;

/** 32 random bytes or more, base64url: 43 to 128 characters. */
export const CompanyInviteLinkTokenSchema = z.string().regex(/^[A-Za-z0-9_-]{43,128}$/u);
/**
 * The projection of a token. New links are `https://<host>/j#<token>`: the token is in the URL
 * fragment, which a browser never sends, so it cannot reach a hosting access log. The legacy path
 * form `https://<host>/j/<token>` stays valid (already-issued links, older clients); the join page
 * rewrites it to the fragment form on load. Clients copy the string verbatim and never build one.
 */
export const CompanyInviteLinkUrlSchema = z.string()
  .regex(/^https:\/\/[a-z0-9][a-z0-9.-]{0,252}\/j(?:\/|#)[A-Za-z0-9_-]{43,128}$/u);
export const CompanyInviteLinkStateSchema = z.enum(["active", "exhausted", "expired", "revoked"]);
export const CompanyInviteLinkRoleSchema = z.literal("member");

const epochSeconds = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const maxUses = z.number().int().min(1).max(100);
const uses = z.number().int().min(0).max(100);
const remaining = z.number().int().min(0).max(100);

export const CompanyInviteLinkSummarySchema = z.strictObject({
  id: uuid, role: CompanyInviteLinkRoleSchema, state: CompanyInviteLinkStateSchema,
  createdAt: epochSeconds, expiresAt: epochSeconds, maxUses, uses,
}).superRefine((link, context) => {
  if (link.uses > link.maxUses) context.addIssue({ code: "custom", path: ["uses"], message: "uses is at most maxUses" });
  if (link.createdAt > link.expiresAt) context.addIssue({ code: "custom", path: ["expiresAt"], message: "expiresAt is not before createdAt" });
});

/** The first create answer: the only wire shape that carries a url. A replay uses the summary and carries none. */
export const CompanyInviteLinkSchema = z.strictObject({
  id: uuid, companyId: uuid, role: CompanyInviteLinkRoleSchema, state: CompanyInviteLinkStateSchema,
  createdAt: epochSeconds, expiresAt: epochSeconds, maxUses, uses, url: CompanyInviteLinkUrlSchema,
}).superRefine((link, context) => {
  if (link.uses > link.maxUses) context.addIssue({ code: "custom", path: ["uses"], message: "uses is at most maxUses" });
  if (link.createdAt > link.expiresAt) context.addIssue({ code: "custom", path: ["expiresAt"], message: "expiresAt is not before createdAt" });
});

export const CompanyInviteLinkCreateRequestSchema = z.strictObject({
  requestId: uuid, role: CompanyInviteLinkRoleSchema,
  expiresInSeconds: z.number().int().min(3_600).max(2_592_000).optional(),
  maxUses: maxUses.optional(),
});
/** The first answer, the only shape that carries the bearer url. */
export const CompanyInviteLinkCreateFirstResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_INVITE_LINK_SCHEMA_VERSION), replayed: z.literal(false), link: CompanyInviteLinkSchema,
});
/** A replay answers metadata only: the server keeps a token hash, never the raw token. */
export const CompanyInviteLinkCreateReplayResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_INVITE_LINK_SCHEMA_VERSION), replayed: z.literal(true), link: CompanyInviteLinkSummarySchema,
});
export const CompanyInviteLinkCreateResponseSchema = z.discriminatedUnion("replayed", [
  CompanyInviteLinkCreateFirstResponseSchema, CompanyInviteLinkCreateReplayResponseSchema,
]);
export const CompanyInviteLinkListResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_INVITE_LINK_SCHEMA_VERSION),
  links: z.array(CompanyInviteLinkSummarySchema).max(100),
}).refine(list => new Set(list.links.map(link => link.id)).size === list.links.length, "link ids are unique");

export const CompanyInviteLinkRevokeRequestSchema = z.strictObject({ requestId: uuid });
export const CompanyInviteLinkRevokeResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_INVITE_LINK_SCHEMA_VERSION), linkId: uuid,
  state: z.literal("revoked"), revokedAt: epochSeconds, replayed: z.boolean(),
});

export const CompanyInviteLinkPreviewRequestSchema = z.strictObject({ token: CompanyInviteLinkTokenSchema });
export const CompanyInviteLinkPreviewResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_INVITE_LINK_SCHEMA_VERSION),
  company: z.strictObject({ id: uuid, displayName: companyName }),
  role: CompanyInviteLinkRoleSchema,
  inviter: z.strictObject({ handle: CompanyHandleSchema.nullable(), displayName: profileName.nullable() }),
  expiresAt: epochSeconds, maxUses, usesRemaining: remaining,
}).refine(preview => preview.usesRemaining <= preview.maxUses, "usesRemaining is at most maxUses");

export const CompanyInviteLinkRedeemRequestSchema = z.strictObject({ requestId: uuid, token: CompanyInviteLinkTokenSchema });
export const CompanyInviteLinkRedeemSchema = z.strictObject({
  id: uuid, maxUses, usesRemaining: remaining, consumedNow: z.boolean(), replayed: z.boolean(),
}).superRefine((link, context) => {
  if (link.usesRemaining > link.maxUses) context.addIssue({ code: "custom", path: ["usesRemaining"], message: "usesRemaining is at most maxUses" });
  if (link.replayed && link.consumedNow) context.addIssue({ code: "custom", path: ["consumedNow"], message: "a replay never consumes a use" });
});
export const CompanyInviteLinkRedeemResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_INVITE_LINK_SCHEMA_VERSION), companyId: uuid,
  memberRef: CompanyMemberRefSchema, role: CompanyInviteLinkRoleSchema, state: z.literal("active"),
  link: CompanyInviteLinkRedeemSchema,
});

export const CompanyInviteLinkErrorSchema = z.union([
  z.strictObject({ error: z.enum(["matrix_400", "matrix_401", "matrix_403", "matrix_404", "matrix_409", "matrix_429", "matrix_503"]) }),
  z.strictObject({ error: z.literal("matrix_404"), details: z.strictObject({ reason: z.literal("invite_link_unavailable") }) }),
  z.strictObject({ error: z.literal("matrix_409"), details: z.strictObject({ reason: z.literal("invite_link_limit_reached") }) }),
  z.strictObject({ error: z.literal("matrix_429"), details: z.strictObject({ reason: z.literal("invite_link_rate_limited") }) }),
]);

export type CompanyInviteLink = z.infer<typeof CompanyInviteLinkSchema>;
export type CompanyInviteLinkSummary = z.infer<typeof CompanyInviteLinkSummarySchema>;
export type CompanyInviteLinkState = z.infer<typeof CompanyInviteLinkStateSchema>;
export type CompanyInviteLinkCreateRequest = z.infer<typeof CompanyInviteLinkCreateRequestSchema>;
export type CompanyInviteLinkCreateFirstResponse = z.infer<typeof CompanyInviteLinkCreateFirstResponseSchema>;
export type CompanyInviteLinkCreateReplayResponse = z.infer<typeof CompanyInviteLinkCreateReplayResponseSchema>;
export type CompanyInviteLinkCreateResponse = z.infer<typeof CompanyInviteLinkCreateResponseSchema>;
export type CompanyInviteLinkListResponse = z.infer<typeof CompanyInviteLinkListResponseSchema>;
export type CompanyInviteLinkRevokeRequest = z.infer<typeof CompanyInviteLinkRevokeRequestSchema>;
export type CompanyInviteLinkRevokeResponse = z.infer<typeof CompanyInviteLinkRevokeResponseSchema>;
export type CompanyInviteLinkPreviewRequest = z.infer<typeof CompanyInviteLinkPreviewRequestSchema>;
export type CompanyInviteLinkPreviewResponse = z.infer<typeof CompanyInviteLinkPreviewResponseSchema>;
export type CompanyInviteLinkRedeemRequest = z.infer<typeof CompanyInviteLinkRedeemRequestSchema>;
export type CompanyInviteLinkRedeemResponse = z.infer<typeof CompanyInviteLinkRedeemResponseSchema>;
export type CompanyInviteLinkError = z.infer<typeof CompanyInviteLinkErrorSchema>;

/**
 * `atum.company-workspace/1.3`: C1 Team administration. These are new, closed
 * schemaVersion 4 messages. Existing 1.1 and 1.2 schemas above remain unchanged.
 */
export const COMPANY_WORKSPACE_13_PROFILE = "atum.company-workspace/1.3" as const;
export const COMPANY_WORKSPACE_13_WIRE_VALUE = "1.3" as const;
export const COMPANY_WORKSPACE_13_SCHEMA_VERSION = 4 as const;

export const CompanyRole13Schema = z.enum(["owner", "admin", "member"]);
export const CompanyAssignableRole13Schema = z.enum(["admin", "member"]);
export const CompanyInvitationState13Schema = z.enum([
  "pending", "accepted", "declined", "cancelled", "expired", "superseded",
]);
export const CompanyChannelCreationPolicy13Schema = z.enum(["members", "admins_only"]);
export const CompanyPolicy13Schema = z.strictObject({
  channelCreation: CompanyChannelCreationPolicy13Schema,
});

export const CompanyCapabilities13ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_13_SCHEMA_VERSION),
  wireVersion: z.literal(COMPANY_WORKSPACE_13_WIRE_VALUE),
  supportedWireVersions: z.array(z.enum(["1", "1.1", "1.2", "1.3", "1.4", "1.5", "1.6"])).min(4).max(7),
  features: z.strictObject({
    ownership: z.literal(true),
    invitationLifecycle: z.literal(true),
    capabilityDiscovery: z.literal(true),
    channelAdmission: z.boolean(),
    companyConversations: z.boolean(),
  }),
  activation: z.strictObject({
    teamAdmin: z.enum(["inactive", "active"]),
    channelAdmission: z.enum(["inactive", "active"]),
    companyConversations: z.enum(["inactive", "active"]),
  }),
  controller: z.strictObject({ roomReconciliation: z.enum(["not_ready", "ready"]) }),
}).superRefine((response, context) => {
  const order = ["1", "1.1", "1.2", "1.3", "1.4", "1.5", "1.6"];
  if (response.supportedWireVersions.some((version, index) => version !== order[index]))
    context.addIssue({ code: "custom", path: ["supportedWireVersions"], message: "wire versions are one ordered supported prefix" });
});

export const CompanyMember13Schema = z.strictObject({
  memberRef: CompanyMemberRefSchema,
  role: CompanyRole13Schema,
  state: z.enum(["active", "revoking", "removed"]),
  admissionEpoch: generation,
});

export const CompanyInvitation13Schema = z.strictObject({
  id: uuid,
  companyId: uuid,
  targetHandle: CompanyHandleSchema,
  role: CompanyAssignableRole13Schema,
  state: CompanyInvitationState13Schema,
  createdAt: epochSeconds,
  expiresAt: epochSeconds,
  inviter: CompanyInviterSchema,
  supersededByInvitationId: uuid.optional(),
}).superRefine((invitation, context) => {
  if (invitation.createdAt >= invitation.expiresAt)
    context.addIssue({ code: "custom", path: ["expiresAt"], message: "expiresAt is after createdAt" });
  if ((invitation.state === "superseded") !== (invitation.supersededByInvitationId !== undefined))
    context.addIssue({ code: "custom", path: ["supersededByInvitationId"], message: "only superseded invitations name a replacement" });
  if (invitation.supersededByInvitationId === invitation.id)
    context.addIssue({ code: "custom", path: ["supersededByInvitationId"], message: "replacement id differs" });
});

export const CompanyAdminSnapshot13ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_13_SCHEMA_VERSION),
  company: z.strictObject({
    id: uuid,
    displayName: companyName,
    role: CompanyRole13Schema,
    ownerMemberRef: CompanyMemberRefSchema,
    authorityGeneration: generation,
    policy: CompanyPolicy13Schema,
  }),
  members: z.array(CompanyMember13Schema).min(1).max(100),
  invitations: z.array(CompanyInvitation13Schema).max(100),
}).superRefine((snapshot, context) => {
  const owners = snapshot.members.filter(member => member.role === "owner" && member.state === "active");
  if (owners.length !== 1 || owners[0]?.memberRef !== snapshot.company.ownerMemberRef)
    context.addIssue({ code: "custom", path: ["members"], message: "one active owner matches ownerMemberRef" });
  if (new Set(snapshot.members.map(member => member.memberRef)).size !== snapshot.members.length)
    context.addIssue({ code: "custom", path: ["members"], message: "member refs are unique" });
  if (new Set(snapshot.invitations.map(invitation => invitation.id)).size !== snapshot.invitations.length)
    context.addIssue({ code: "custom", path: ["invitations"], message: "invitation ids are unique" });
});

export const CompanyRoleChange13RequestSchema = z.strictObject({
  requestId: uuid,
  memberRef: CompanyMemberRefSchema,
  role: CompanyAssignableRole13Schema,
  expectedAuthorityGeneration: generation,
});
export const CompanyRoleChange13ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_13_SCHEMA_VERSION),
  companyId: uuid,
  memberRef: CompanyMemberRefSchema,
  role: CompanyAssignableRole13Schema,
  ownerMemberRef: CompanyMemberRefSchema,
  authorityGeneration: generation,
  replayed: z.boolean(),
});

export const CompanyOwnershipTransfer13RequestSchema = z.strictObject({
  requestId: uuid,
  targetMemberRef: CompanyMemberRefSchema,
  expectedAuthorityGeneration: generation,
});
export const CompanyOwnershipTransfer13ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_13_SCHEMA_VERSION),
  companyId: uuid,
  previousOwnerMemberRef: CompanyMemberRefSchema,
  ownerMemberRef: CompanyMemberRefSchema,
  previousOwnerRole: z.literal("admin"),
  authorityGeneration: generation,
  replayed: z.boolean(),
}).refine(result => result.previousOwnerMemberRef !== result.ownerMemberRef,
  "ownership moves to a different active human member");

export const CompanyPolicyUpdate13RequestSchema = z.strictObject({
  requestId: uuid,
  policy: CompanyPolicy13Schema,
  expectedAuthorityGeneration: generation,
});
export const CompanyPolicyUpdate13ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_13_SCHEMA_VERSION),
  companyId: uuid,
  policy: CompanyPolicy13Schema,
  authorityGeneration: generation,
  replayed: z.boolean(),
});

export const CompanyInvitationCreate13RequestSchema = z.strictObject({
  requestId: uuid,
  memberHandle: CompanyHandleInputSchema,
  role: CompanyAssignableRole13Schema,
});
export const CompanyInvitationCreate13ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_13_SCHEMA_VERSION),
  invitation: CompanyInvitation13Schema,
  authorityGeneration: generation,
  replayed: z.boolean(),
});
export const CompanyInvitationSelfAction13RequestSchema = z.strictObject({
  requestId: uuid,
  action: z.enum(["accept", "decline"]),
});
export const CompanyInvitationAdminAction13RequestSchema = z.strictObject({
  requestId: uuid,
  action: z.literal("cancel"),
});
export const CompanyInvitationMutation13ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_13_SCHEMA_VERSION),
  invitation: CompanyInvitation13Schema,
  replayed: z.boolean(),
});
export const CompanyInvitationResend13RequestSchema = z.strictObject({ requestId: uuid });
export const CompanyInvitationResend13ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_13_SCHEMA_VERSION),
  superseded: CompanyInvitation13Schema,
  replacement: CompanyInvitation13Schema,
  authorityGeneration: generation,
  replayed: z.boolean(),
}).superRefine((result, context) => {
  if (result.superseded.state !== "superseded"
    || result.superseded.supersededByInvitationId !== result.replacement.id
    || result.replacement.state !== "pending"
    || result.superseded.id === result.replacement.id)
    context.addIssue({ code: "custom", path: ["replacement"], message: "resend supersedes with one fresh pending attempt" });
});

export const CompanyAdminError13Schema = z.union([
  z.strictObject({ error: z.enum(["matrix_400", "matrix_401", "matrix_403", "matrix_404", "matrix_409", "matrix_429", "matrix_503"]) }),
  z.strictObject({ error: z.literal("matrix_409"), details: z.strictObject({ reason: z.enum([
    "owner_transfer_required", "owner_generation_conflict", "role_change_forbidden",
    "invitation_terminal", "invitation_expired", "invitation_changed_input",
  ]) }) }),
  z.strictObject({ error: z.literal("matrix_404"), details: z.strictObject({ reason: z.enum([
    "owner_target_unavailable", "invitation_unavailable",
  ]) }) }),
]);
export const CompanyLegacyAdminError13Schema = z.union([
  z.strictObject({ error: z.enum(["matrix_400", "matrix_401", "matrix_403", "matrix_404", "matrix_409", "matrix_429", "matrix_503"]) }),
  z.strictObject({ error: z.literal("matrix_409"), details: z.strictObject({ reason: z.literal("last_admin") }) }),
]);

export type CompanyRole13 = z.infer<typeof CompanyRole13Schema>;
export type CompanyPolicy13 = z.infer<typeof CompanyPolicy13Schema>;
export type CompanyCapabilities13Response = z.infer<typeof CompanyCapabilities13ResponseSchema>;
export type CompanyMember13 = z.infer<typeof CompanyMember13Schema>;
export type CompanyInvitation13 = z.infer<typeof CompanyInvitation13Schema>;
export type CompanyAdminSnapshot13Response = z.infer<typeof CompanyAdminSnapshot13ResponseSchema>;
export type CompanyRoleChange13Request = z.infer<typeof CompanyRoleChange13RequestSchema>;
export type CompanyRoleChange13Response = z.infer<typeof CompanyRoleChange13ResponseSchema>;
export type CompanyOwnershipTransfer13Request = z.infer<typeof CompanyOwnershipTransfer13RequestSchema>;
export type CompanyOwnershipTransfer13Response = z.infer<typeof CompanyOwnershipTransfer13ResponseSchema>;
export type CompanyPolicyUpdate13Request = z.infer<typeof CompanyPolicyUpdate13RequestSchema>;
export type CompanyPolicyUpdate13Response = z.infer<typeof CompanyPolicyUpdate13ResponseSchema>;
export type CompanyInvitationCreate13Request = z.infer<typeof CompanyInvitationCreate13RequestSchema>;
export type CompanyInvitationCreate13Response = z.infer<typeof CompanyInvitationCreate13ResponseSchema>;
export type CompanyInvitationSelfAction13Request = z.infer<typeof CompanyInvitationSelfAction13RequestSchema>;
export type CompanyInvitationAdminAction13Request = z.infer<typeof CompanyInvitationAdminAction13RequestSchema>;
export type CompanyInvitationMutation13Response = z.infer<typeof CompanyInvitationMutation13ResponseSchema>;
export type CompanyInvitationResend13Request = z.infer<typeof CompanyInvitationResend13RequestSchema>;
export type CompanyInvitationResend13Response = z.infer<typeof CompanyInvitationResend13ResponseSchema>;
export type CompanyAdminError13 = z.infer<typeof CompanyAdminError13Schema>;
export type CompanyLegacyAdminError13 = z.infer<typeof CompanyLegacyAdminError13Schema>;

/**
 * `atum.company-workspace/1.4`: C2 channel admission. New messages use closed
 * schemaVersion 5 shapes. Earlier channel directory schemas remain untouched.
 */
export const COMPANY_WORKSPACE_14_PROFILE = "atum.company-workspace/1.4" as const;
export const COMPANY_WORKSPACE_14_WIRE_VALUE = "1.4" as const;
export const COMPANY_WORKSPACE_14_SCHEMA_VERSION = 5 as const;

export const CompanyChannelVisibility14Schema = z.enum(["public", "private"]);
export const CompanyChannelState14Schema = z.enum(["provisioning", "active", "archived"]);
export const CompanyChannelAdmissionState14Schema = z.enum(["invited", "active", "revoking", "left", "removed"]);
export const CompanyChannelAction14Schema = z.enum([
  "join", "leave", "invite", "accept", "decline", "cancel", "remove", "update_metadata", "archive", "restore",
]);
const channelTopic14 = z.string().check(utf16Max(250));
const channelPurpose14 = z.string().check(utf16Max(500));

export const CompanyChannelPublicSummary14Schema = z.strictObject({
  id: uuid,
  companyId: uuid,
  displayName: channelName,
  visibility: z.literal("public"),
  topic: channelTopic14,
  purpose: channelPurpose14,
  state: CompanyChannelState14Schema,
  memberCount: z.number().int().min(1).max(100),
  joined: z.boolean(),
  systemKey: z.literal("default").optional(),
});
export const CompanyChannelBrowse14ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_14_SCHEMA_VERSION),
  channels: z.array(CompanyChannelPublicSummary14Schema).max(100),
}).refine(response => new Set(response.channels.map(channel => channel.id)).size === response.channels.length,
  "public browse ids are unique");

export const CompanyChannelAdmission14Schema = z.strictObject({
  memberRef: CompanyMemberRefSchema,
  state: CompanyChannelAdmissionState14Schema,
  admissionEpoch: generation,
  admissionGeneration: generation,
});
export const CompanyChannel14Schema = z.strictObject({
  id: uuid,
  companyId: uuid,
  displayName: channelName,
  visibility: CompanyChannelVisibility14Schema,
  topic: channelTopic14,
  purpose: channelPurpose14,
  state: CompanyChannelState14Schema,
  ownerMemberRef: CompanyMemberRefSchema,
  systemKey: z.literal("default").optional(),
  authorityGeneration: generation,
  channelGeneration: generation,
  metadataRevision: generation,
});
export const CompanyChannelAdmittedSnapshot14Schema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_14_SCHEMA_VERSION),
  channel: CompanyChannel14Schema,
  selfAdmission: CompanyChannelAdmission14Schema,
  memberCount: z.number().int().min(1).max(100),
  room: CompanyRoomSchema,
  actions: z.array(CompanyChannelAction14Schema).max(10),
}).superRefine((snapshot, context) => {
  if (snapshot.selfAdmission.state !== "active" && snapshot.room.state === "ready")
    context.addIssue({ code: "custom", path: ["room"], message: "only an active admission receives a ready room binding" });
  if (new Set(snapshot.actions).size !== snapshot.actions.length)
    context.addIssue({ code: "custom", path: ["actions"], message: "actions are unique" });
  if (snapshot.channel.systemKey === "default" && snapshot.channel.visibility !== "public")
    context.addIssue({ code: "custom", path: ["channel", "visibility"], message: "the default channel is public" });
});
export const CompanyChannelAdmittedDirectory14ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_14_SCHEMA_VERSION),
  channels: z.array(CompanyChannelAdmittedSnapshot14Schema).max(100),
}).refine(response => new Set(response.channels.map(item => item.channel.id)).size === response.channels.length,
  "admitted channel ids are unique");

const channelCommandBase14 = { requestId: uuid };
export const CompanyChannelCreate14RequestSchema = z.strictObject({
  ...channelCommandBase14,
  operation: z.literal("create"),
  displayName: channelName,
  visibility: CompanyChannelVisibility14Schema,
  topic: channelTopic14.optional(),
  purpose: channelPurpose14.optional(),
});

export const CompanyChannelMembers14ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_14_SCHEMA_VERSION),
  channelId: uuid,
  channelGeneration: generation,
  members: z.array(CompanyChannelAdmission14Schema).max(100),
});
export const CompanyChannelInvitationState14Schema = z.enum(["pending", "accepted", "declined", "cancelled", "expired"]);
export const CompanyChannelInvitation14Schema = z.strictObject({
  id: uuid,
  channelId: uuid,
  memberRef: CompanyMemberRefSchema,
  state: CompanyChannelInvitationState14Schema,
  createdAt: epochSeconds,
  expiresAt: epochSeconds,
}).refine(invitation => invitation.createdAt < invitation.expiresAt, "channel invitation expires after creation");
export const CompanyChannelInvitation14ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_14_SCHEMA_VERSION),
  invitation: CompanyChannelInvitation14Schema,
  channelGeneration: generation,
  replayed: z.boolean(),
});
export const CompanyChannelJoin14RequestSchema = z.strictObject({ ...channelCommandBase14, operation: z.literal("join"), expectedChannelGeneration: generation });
export const CompanyChannelLeave14RequestSchema = z.strictObject({ ...channelCommandBase14, operation: z.literal("leave"), expectedChannelGeneration: generation, expectedAdmissionGeneration: generation });
export const CompanyChannelInvite14RequestSchema = z.strictObject({
  ...channelCommandBase14, operation: z.literal("invite"), memberRef: CompanyMemberRefSchema, expectedChannelGeneration: generation,
});
export const CompanyChannelAccept14RequestSchema = z.strictObject({ ...channelCommandBase14, operation: z.literal("accept"), expectedChannelGeneration: generation, expectedAdmissionGeneration: generation });
export const CompanyChannelDecline14RequestSchema = z.strictObject({ ...channelCommandBase14, operation: z.literal("decline"), invitationId: uuid, expectedChannelGeneration: generation });
export const CompanyChannelCancel14RequestSchema = z.strictObject({ ...channelCommandBase14, operation: z.literal("cancel"), invitationId: uuid, expectedChannelGeneration: generation });
export const CompanyChannelRemove14RequestSchema = z.strictObject({
  ...channelCommandBase14, operation: z.literal("remove"), memberRef: CompanyMemberRefSchema, expectedChannelGeneration: generation, expectedAdmissionGeneration: generation,
});
export const CompanyChannelMetadata14RequestSchema = z.strictObject({
  ...channelCommandBase14,
  operation: z.literal("update_metadata"),
  expectedChannelGeneration: generation,
  displayName: channelName.optional(),
  topic: channelTopic14.optional(),
  purpose: channelPurpose14.optional(),
  visibility: CompanyChannelVisibility14Schema.optional(),
}).refine(request => request.displayName !== undefined || request.topic !== undefined || request.purpose !== undefined || request.visibility !== undefined,
  "a metadata update changes at least one field");
export const CompanyChannelLifecycle14RequestSchema = z.strictObject({
  ...channelCommandBase14, operation: z.enum(["archive", "restore"]), expectedChannelGeneration: generation,
});
export const CompanyChannelCommand14RequestSchema = z.union([
  CompanyChannelCreate14RequestSchema,
  CompanyChannelJoin14RequestSchema,
  CompanyChannelLeave14RequestSchema,
  CompanyChannelInvite14RequestSchema,
  CompanyChannelAccept14RequestSchema,
  CompanyChannelDecline14RequestSchema,
  CompanyChannelCancel14RequestSchema,
  CompanyChannelRemove14RequestSchema,
  CompanyChannelMetadata14RequestSchema,
  CompanyChannelLifecycle14RequestSchema,
]);
export const CompanyChannelCommand14ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_14_SCHEMA_VERSION),
  operation: z.enum(["create", "join", "leave", "invite", "accept", "decline", "cancel", "remove", "update_metadata", "archive", "restore"]),
  channelId: uuid,
  authorityGeneration: generation,
  channelGeneration: generation,
  admission: CompanyChannelAdmission14Schema.nullable(),
  replayed: z.boolean(),
});

export const CompanyChannelError14Schema = z.union([
  z.strictObject({ error: z.enum(["matrix_400", "matrix_401", "matrix_403", "matrix_404", "matrix_409", "matrix_429", "matrix_503"]) }),
  z.strictObject({ error: z.literal("matrix_404"), details: z.strictObject({ reason: z.enum([
    "channel_unavailable", "channel_invitation_unavailable",
  ]) }) }),
  z.strictObject({ error: z.literal("matrix_403"), details: z.strictObject({ reason: z.enum([
    "channel_not_admitted", "channel_creation_restricted",
  ]) }) }),
  z.strictObject({ error: z.literal("matrix_409"), details: z.strictObject({ reason: z.enum([
    "channel_visibility_immutable", "default_channel_protected", "channel_archived",
    "channel_name_conflict", "admission_generation_conflict",
  ]) }) }),
]);

export type CompanyChannelVisibility14 = z.infer<typeof CompanyChannelVisibility14Schema>;
export type CompanyChannelAdmissionState14 = z.infer<typeof CompanyChannelAdmissionState14Schema>;
export type CompanyChannelPublicSummary14 = z.infer<typeof CompanyChannelPublicSummary14Schema>;
export type CompanyChannelBrowse14Response = z.infer<typeof CompanyChannelBrowse14ResponseSchema>;
export type CompanyChannelAdmission14 = z.infer<typeof CompanyChannelAdmission14Schema>;
export type CompanyChannel14 = z.infer<typeof CompanyChannel14Schema>;
export type CompanyChannelAdmittedSnapshot14 = z.infer<typeof CompanyChannelAdmittedSnapshot14Schema>;
export type CompanyChannelAdmittedDirectory14Response = z.infer<typeof CompanyChannelAdmittedDirectory14ResponseSchema>;
export type CompanyChannelMembers14Response = z.infer<typeof CompanyChannelMembers14ResponseSchema>;
export type CompanyChannelInvitation14 = z.infer<typeof CompanyChannelInvitation14Schema>;
export type CompanyChannelInvitation14Response = z.infer<typeof CompanyChannelInvitation14ResponseSchema>;
export type CompanyChannelCommand14Request = z.infer<typeof CompanyChannelCommand14RequestSchema>;
export type CompanyChannelCommand14Response = z.infer<typeof CompanyChannelCommand14ResponseSchema>;
export type CompanyChannelError14 = z.infer<typeof CompanyChannelError14Schema>;

/**
 * `atum.company-workspace/1.5`: C3 company DMs and group DMs. New messages use
 * closed schemaVersion 6 shapes. They are never parsed as Personal rooms.
 */
export const COMPANY_WORKSPACE_15_PROFILE = "atum.company-workspace/1.5" as const;
export const COMPANY_WORKSPACE_15_WIRE_VALUE = "1.5" as const;
export const COMPANY_WORKSPACE_15_SCHEMA_VERSION = 6 as const;

export const CompanyConversationKind15Schema = z.enum(["dm", "group_dm"]);
export const CompanyConversationState15Schema = z.enum(["provisioning", "active", "read_only"]);
export const CompanyConversationParticipant15Schema = z.strictObject({
  memberRef: CompanyMemberRefSchema,
  admissionEpoch: generation,
  handle: CompanyHandleSchema.nullable(),
  displayName: profileName.nullable(),
});
const participantSet15 = z.array(CompanyConversationParticipant15Schema).min(2).max(9)
  .superRefine((participants, context) => {
    const refs = participants.map(participant => participant.memberRef);
    if (new Set(refs).size !== refs.length)
      context.addIssue({ code: "custom", path: [], message: "participant refs are unique" });
    if (refs.some((ref, index) => index > 0 && refs[index - 1]! > ref))
      context.addIssue({ code: "custom", path: [], message: "participants use canonical memberRef order" });
  });
export const CompanyConversation15Schema = z.strictObject({
  id: uuid,
  companyId: uuid,
  kind: CompanyConversationKind15Schema,
  state: CompanyConversationState15Schema,
  participants: participantSet15,
  participantSetDigest: z.string().regex(/^[0-9a-f]{64}$/u),
  authorityGeneration: generation,
  conversationGeneration: generation,
  room: CompanyRoomSchema,
  hidden: z.boolean(),
}).superRefine((conversation, context) => {
  if ((conversation.kind === "dm" && conversation.participants.length !== 2)
    || (conversation.kind === "group_dm" && (conversation.participants.length < 3 || conversation.participants.length > 9)))
    context.addIssue({ code: "custom", path: ["participants"], message: "DM has two and group DM has three to nine participants" });
});
export const CompanyConversationDirectory15ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_15_SCHEMA_VERSION),
  conversations: z.array(CompanyConversation15Schema).max(100),
}).refine(response => new Set(response.conversations.map(conversation => conversation.id)).size === response.conversations.length,
  "conversation ids are unique");

const participantRefs15 = z.array(CompanyMemberRefSchema).min(2).max(9)
  .superRefine((refs, context) => {
    if (new Set(refs).size !== refs.length)
      context.addIssue({ code: "custom", path: [], message: "participant refs are unique" });
  });
export const CompanyConversationOpen15RequestSchema = z.strictObject({
  requestId: uuid,
  participantMemberRefs: participantRefs15,
});
export const CompanyConversationExpand15RequestSchema = z.strictObject({
  requestId: uuid,
  sourceConversationId: uuid,
  participantMemberRefs: participantRefs15.refine(refs => refs.length >= 3,
    "an expanded conversation has at least three participants"),
});
export const CompanyConversationOpen15ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_15_SCHEMA_VERSION),
  conversation: CompanyConversation15Schema,
  replayed: z.boolean(),
});
export const CompanyConversationHidden15RequestSchema = z.strictObject({
  requestId: uuid,
  hidden: z.boolean(),
});
export const CompanyConversationHidden15ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_15_SCHEMA_VERSION),
  conversationId: uuid,
  hidden: z.boolean(),
  replayed: z.boolean(),
});
export const CompanyConversationError15Schema = z.union([
  z.strictObject({ error: z.enum(["matrix_400", "matrix_401", "matrix_403", "matrix_404", "matrix_409", "matrix_429", "matrix_503"]) }),
  z.strictObject({ error: z.literal("matrix_404"), details: z.strictObject({ reason: z.enum([
    "conversation_unavailable", "participant_unavailable",
  ]) }) }),
  z.strictObject({ error: z.literal("matrix_409"), details: z.strictObject({ reason: z.enum([
    "participant_limit", "participant_set_conflict", "admission_epoch_conflict", "conversation_read_only",
  ]) }) }),
]);

export type CompanyConversationKind15 = z.infer<typeof CompanyConversationKind15Schema>;
export type CompanyConversationParticipant15 = z.infer<typeof CompanyConversationParticipant15Schema>;
export type CompanyConversation15 = z.infer<typeof CompanyConversation15Schema>;
export type CompanyConversationDirectory15Response = z.infer<typeof CompanyConversationDirectory15ResponseSchema>;
export type CompanyConversationOpen15Request = z.infer<typeof CompanyConversationOpen15RequestSchema>;
export type CompanyConversationExpand15Request = z.infer<typeof CompanyConversationExpand15RequestSchema>;
export type CompanyConversationOpen15Response = z.infer<typeof CompanyConversationOpen15ResponseSchema>;
export type CompanyConversationHidden15Request = z.infer<typeof CompanyConversationHidden15RequestSchema>;
export type CompanyConversationHidden15Response = z.infer<typeof CompanyConversationHidden15ResponseSchema>;
export type CompanyConversationError15 = z.infer<typeof CompanyConversationError15Schema>;

/**
 * `atum.company-workspace/1.6`: the A1/A2 read follow-up. Existing schemas stay
 * closed; only these browse and caller-invitation messages use schemaVersion 7.
 */
export const COMPANY_WORKSPACE_16_PROFILE = "atum.company-workspace/1.6" as const;
export const COMPANY_WORKSPACE_16_WIRE_VALUE = "1.6" as const;
export const COMPANY_WORKSPACE_16_SCHEMA_VERSION = 7 as const;

export const CompanyChannelPublicSummary16Schema = z.strictObject({
  id: uuid,
  companyId: uuid,
  displayName: channelName,
  visibility: z.literal("public"),
  topic: channelTopic14,
  purpose: channelPurpose14,
  state: CompanyChannelState14Schema,
  memberCount: z.number().int().min(0).max(100),
  joined: z.boolean(),
  channelGeneration: generation,
  systemKey: z.literal("default").optional(),
});
export const CompanyChannelBrowse16ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_16_SCHEMA_VERSION),
  channels: z.array(CompanyChannelPublicSummary16Schema).max(100),
}).refine(response => new Set(response.channels.map(channel => channel.id)).size === response.channels.length,
  "public browse ids are unique");

export const CompanyInvitationSelfSummary16Schema = z.strictObject({
  id: uuid,
  companyId: uuid,
  companyDisplayName: companyName,
  role: CompanyAssignableRole13Schema,
  expiresAt: epochSeconds,
});
export const CompanyInvitationSelfDirectory16ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_16_SCHEMA_VERSION),
  invitations: z.array(CompanyInvitationSelfSummary16Schema).max(100),
}).refine(response => new Set(response.invitations.map(invitation => invitation.id)).size === response.invitations.length,
  "invitation ids are unique");

export type CompanyChannelPublicSummary16 = z.infer<typeof CompanyChannelPublicSummary16Schema>;
export type CompanyChannelBrowse16Response = z.infer<typeof CompanyChannelBrowse16ResponseSchema>;
export type CompanyInvitationSelfSummary16 = z.infer<typeof CompanyInvitationSelfSummary16Schema>;
export type CompanyInvitationSelfDirectory16Response = z.infer<typeof CompanyInvitationSelfDirectory16ResponseSchema>;

/**
 * `atum.company-workspace/1.7`: one owner/admin company identity mutation.
 * The native Matrix session uploads the bounded photo; this wire carries only
 * its opaque MXC URI. Existing read and mutation schemas remain closed.
 */
export const COMPANY_WORKSPACE_17_PROFILE = "atum.company-workspace/1.7" as const;
export const COMPANY_WORKSPACE_17_WIRE_VALUE = "1.7" as const;
export const COMPANY_WORKSPACE_17_SCHEMA_VERSION = 8 as const;

export const CompanyAvatarSet17RequestSchema = z.strictObject({
  requestId: uuid,
  operation: z.literal("set_avatar"),
  avatarUri: CompanyAvatarUriSchema,
});
export const CompanyAvatarSet17ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_17_SCHEMA_VERSION),
  operation: z.literal("set_avatar"),
  companyId: uuid,
  avatarUri: CompanyAvatarUriSchema,
  avatarRevision: generation,
  replayed: z.boolean(),
});

export type CompanyAvatarSet17Request = z.infer<typeof CompanyAvatarSet17RequestSchema>;
export type CompanyAvatarSet17Response = z.infer<typeof CompanyAvatarSet17ResponseSchema>;

/**
 * `atum.company-workspace/1.8`: bounded collection pages plus exact-attempt
 * channel create recovery. Frozen predecessor messages remain closed and keep
 * their existing schema versions; only these new messages use schemaVersion 9.
 */
export const COMPANY_WORKSPACE_18_PROFILE = "atum.company-workspace/1.8" as const;
export const COMPANY_WORKSPACE_18_WIRE_VALUE = "1.8" as const;
export const COMPANY_WORKSPACE_18_SCHEMA_VERSION = 9 as const;

export const CompanyCollectionCursor18Schema = z.string().regex(/^[A-Za-z0-9_-]{1,512}$/u);
export const CompanyCollectionPageSize18Schema = z.number().int().min(1).max(100);
const nextCursor18 = CompanyCollectionCursor18Schema.nullable();

function page18<T extends z.ZodType>(collection: string, item: T) {
  return z.strictObject({
    schemaVersion: z.literal(COMPANY_WORKSPACE_18_SCHEMA_VERSION),
    collection: z.literal(collection),
    items: z.array(item).max(100),
    nextCursor: nextCursor18,
  });
}

export const CompanyMemberPage18ResponseSchema = page18("members", CompanyMember13Schema)
  .refine(page => new Set(page.items.map(item => item.memberRef)).size === page.items.length,
    "member refs are unique within a page");
export const CompanyInvitationPage18ResponseSchema = page18("invitations", CompanyInvitation13Schema)
  .refine(page => new Set(page.items.map(item => item.id)).size === page.items.length,
    "invitation ids are unique within a page");
export const CompanyInviteLinkPage18ResponseSchema = page18("invite_links", CompanyInviteLinkSummarySchema)
  .refine(page => new Set(page.items.map(item => item.id)).size === page.items.length,
    "invite-link ids are unique within a page");
export const CompanyPublicChannelPage18ResponseSchema = page18("public_channels", CompanyChannelPublicSummary16Schema)
  .refine(page => new Set(page.items.map(item => item.id)).size === page.items.length,
    "public channel ids are unique within a page");
export const CompanyAdmittedChannelPage18ResponseSchema = page18("admitted_channels", CompanyChannelAdmittedSnapshot14Schema)
  .refine(page => new Set(page.items.map(item => item.channel.id)).size === page.items.length,
    "admitted channel ids are unique within a page");
export const CompanyChannelMemberPage18ResponseSchema = page18("channel_members", CompanyChannelAdmission14Schema)
  .refine(page => new Set(page.items.map(item => item.memberRef)).size === page.items.length,
    "channel member refs are unique within a page");
export const CompanyConversationPage18ResponseSchema = page18("conversations", CompanyConversation15Schema)
  .refine(page => new Set(page.items.map(item => item.id)).size === page.items.length,
    "conversation ids are unique within a page");

export const CompanyCollectionPage18ResponseSchema = z.union([
  CompanyMemberPage18ResponseSchema,
  CompanyInvitationPage18ResponseSchema,
  CompanyInviteLinkPage18ResponseSchema,
  CompanyPublicChannelPage18ResponseSchema,
  CompanyAdmittedChannelPage18ResponseSchema,
  CompanyChannelMemberPage18ResponseSchema,
  CompanyConversationPage18ResponseSchema,
]);

export const CompanyChannelCreateRecovery18RequestSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_18_SCHEMA_VERSION),
  companyId: uuid,
  channelId: uuid,
  attemptId: uuid,
  providerAbsent: z.literal(true),
});
export const CompanyChannelCreateRecovery18ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_18_SCHEMA_VERSION),
  companyId: uuid,
  channelId: uuid,
  abandonedAttemptId: uuid,
  attemptId: uuid,
  state: z.literal("new"),
}).refine(result => result.abandonedAttemptId !== result.attemptId,
  "a recovery creates a fresh exact attempt");

export type CompanyMemberPage18Response = z.infer<typeof CompanyMemberPage18ResponseSchema>;
export type CompanyInvitationPage18Response = z.infer<typeof CompanyInvitationPage18ResponseSchema>;
export type CompanyInviteLinkPage18Response = z.infer<typeof CompanyInviteLinkPage18ResponseSchema>;
export type CompanyPublicChannelPage18Response = z.infer<typeof CompanyPublicChannelPage18ResponseSchema>;
export type CompanyAdmittedChannelPage18Response = z.infer<typeof CompanyAdmittedChannelPage18ResponseSchema>;
export type CompanyChannelMemberPage18Response = z.infer<typeof CompanyChannelMemberPage18ResponseSchema>;
export type CompanyConversationPage18Response = z.infer<typeof CompanyConversationPage18ResponseSchema>;
export type CompanyCollectionPage18Response = z.infer<typeof CompanyCollectionPage18ResponseSchema>;
export type CompanyChannelCreateRecovery18Request = z.infer<typeof CompanyChannelCreateRecovery18RequestSchema>;
export type CompanyChannelCreateRecovery18Response = z.infer<typeof CompanyChannelCreateRecovery18ResponseSchema>;

/**
 * `atum.company-workspace/1.9`: email-bound company invitations.
 *
 * The client submits an address only to the authenticated create route. Identity
 * resolution and claim facts below are server-to-server shapes: they deliberately
 * distinguish directory privacy from authoritative absence and make an unproven MAS
 * email ineligible for automatic claim.
 */
export const COMPANY_WORKSPACE_19_PROFILE = "atum.company-workspace/1.9" as const;
export const COMPANY_WORKSPACE_19_WIRE_VALUE = "1.9" as const;
export const COMPANY_WORKSPACE_19_SCHEMA_VERSION = 10 as const;
export const COMPANY_EMAIL_INVITATIONS_CAPABILITY = "company.email-invitations" as const;

const email19 = z.string().check(utf16Min(3)).check(utf16Max(254))
  .refine(value => value === value.trim(), "email must be trimmed")
  .refine(value => /^[^\s@]+@[^\s@]+\.[^\s@]+$/u.test(value), "complete email required");
const fingerprint19 = z.string().regex(/^\\x[0-9a-f]{64}$/u);

export const CompanyEmailInvitationLocale19Schema = z.enum(["vi", "en"]);
export const CompanyEmailInvitationCreate19RequestSchema = z.strictObject({
  requestId: uuid,
  email: email19,
  locale: CompanyEmailInvitationLocale19Schema,
});
/** One acknowledgement for both existing and not-yet-existing accounts. */
export const CompanyEmailInvitationCreate19ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_19_SCHEMA_VERSION),
  invitationId: uuid,
  state: z.literal("accepted"),
  mailStatus: z.literal("accepted"),
  expiresAt: epochSeconds,
  replayed: z.boolean(),
});

export const CompanyEmailInvitationClaim19RequestSchema = z.strictObject({ requestId: uuid });
export const CompanyEmailInvitationClaimOutcome19Schema = z.union([
  z.strictObject({ companyId: uuid, invitationId: uuid, state: z.enum(["claimed", "settled"]), retryable: z.literal(false) }),
  z.strictObject({ companyId: uuid, invitationId: uuid, state: z.enum(["capacity", "unavailable"]), retryable: z.literal(true) }),
]);
export const CompanyEmailInvitationClaim19ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_19_SCHEMA_VERSION),
  outcomes: z.array(CompanyEmailInvitationClaimOutcome19Schema).max(100),
  replayed: z.boolean(),
}).refine(response => new Set(response.outcomes.map(item => item.invitationId)).size === response.outcomes.length,
  "email invitation outcomes are unique");

/**
 * Internal MAS fact contract. `verified` is emitted only by a server adapter that can
 * prove one of these ownership paths. The stock MAS user-email list is not enough.
 */
export const MasVerifiedEmailProof19Schema = z.enum([
  "password_registration",
  "upstream_verified_claim",
  "privileged_verified_assertion",
]);
export const MasVerifiedEmailFact19Schema = z.strictObject({
  issuer: z.string().trim().check(utf16Max(2048)).url(),
  masUser: z.string().regex(/^[0-9A-HJKMNP-TV-Z]{26}$/u),
  matrixUser: z.string().regex(/^@[a-z0-9._=\/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u),
  fingerprint: fingerprint19,
  fingerprintKeyVersion: z.number().int().min(1).max(255),
  proof: MasVerifiedEmailProof19Schema,
});
export const MasEmailResolution19Schema = z.union([
  z.strictObject({ state: z.literal("verified_match"), fact: MasVerifiedEmailFact19Schema,
    directoryVisibility: z.enum(["visible", "hidden"]) }),
  z.strictObject({ state: z.literal("absent") }),
  z.strictObject({ state: z.enum(["ambiguous", "malformed", "truncated", "unavailable", "unverified"]), retryable: z.boolean() }),
]);

export const CompanyCapabilities19ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_19_SCHEMA_VERSION),
  wireVersion: z.literal(COMPANY_WORKSPACE_19_WIRE_VALUE),
  supportedWireVersions: z.array(z.string()).min(1).max(16),
  features: z.strictObject({
    emailInvitations: z.boolean(),
    emailAutoClaim: z.enum(["active", "verification_required"]),
  }),
});

export const CompanyEmailInvitationError19Schema = z.union([
  z.strictObject({ error: z.literal("matrix_403"), details: z.strictObject({ reason: z.literal("email_invite_denied"), retryable: z.literal(false) }) }),
  z.strictObject({ error: z.literal("matrix_409"), details: z.strictObject({ reason: z.literal("email_invite_claim_required"), retryable: z.literal(false) }) }),
  z.strictObject({ error: z.literal("matrix_409"), details: z.strictObject({ reason: z.literal("email_invite_capacity"), retryable: z.literal(true) }) }),
  z.strictObject({ error: z.literal("matrix_429"), details: z.strictObject({ reason: z.literal("email_invite_limited"), retryable: z.literal(true) }) }),
  z.strictObject({ error: z.literal("matrix_503"), details: z.strictObject({ reason: z.enum(["email_invite_identity_unavailable", "email_invite_verification_unavailable"]), retryable: z.literal(true) }) }),
]);

export type CompanyEmailInvitationCreate19Request = z.infer<typeof CompanyEmailInvitationCreate19RequestSchema>;
export type CompanyEmailInvitationCreate19Response = z.infer<typeof CompanyEmailInvitationCreate19ResponseSchema>;
export type CompanyEmailInvitationClaim19Request = z.infer<typeof CompanyEmailInvitationClaim19RequestSchema>;
export type CompanyEmailInvitationClaim19Response = z.infer<typeof CompanyEmailInvitationClaim19ResponseSchema>;
export type MasVerifiedEmailFact19 = z.infer<typeof MasVerifiedEmailFact19Schema>;
export type MasEmailResolution19 = z.infer<typeof MasEmailResolution19Schema>;
export type CompanyCapabilities19Response = z.infer<typeof CompanyCapabilities19ResponseSchema>;

/**
 * `atum.company-workspace/1.10`: invite an existing person by Matrix user ID.
 *
 * Directory results (name, exact handle, server-side exact email) carry a Matrix user ID;
 * the platform resolves it to a person itself through the recorded human Matrix user and
 * never accepts a principal. A person need not have a handle, so the reselected invitation
 * family carries `targetHandle` nullable. Frozen 1.3/1.8 messages never see a handle-less
 * invitation. SQL authority: 0389.
 */
export const COMPANY_WORKSPACE_110_PROFILE = "atum.company-workspace/1.10" as const;
export const COMPANY_WORKSPACE_110_WIRE_VALUE = "1.10" as const;
export const COMPANY_WORKSPACE_110_SCHEMA_VERSION = 11 as const;
export const COMPANY_DIRECTORY_INVITATIONS_CAPABILITY = "company.directory-invitations" as const;

/** A canonical Matrix user ID: lowercase localpart, as Synapse issues it. */
export const CompanyMatrixUser110Schema = z.string().check(utf16Max(520))
  .regex(/^@[a-z0-9._=\/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u);

export const CompanyInvitationCreate110RequestSchema = z.strictObject({
  requestId: uuid,
  memberMatrixUser: CompanyMatrixUser110Schema,
  role: CompanyAssignableRole13Schema,
});

export const CompanyInvitation110Schema = z.strictObject({
  id: uuid,
  companyId: uuid,
  /** The person's handle at invitation time, or null when they have none. */
  targetHandle: CompanyHandleSchema.nullable(),
  role: CompanyAssignableRole13Schema,
  state: CompanyInvitationState13Schema,
  createdAt: epochSeconds,
  expiresAt: epochSeconds,
  inviter: CompanyInviterSchema,
  supersededByInvitationId: uuid.optional(),
}).superRefine((invitation, context) => {
  if (invitation.createdAt >= invitation.expiresAt)
    context.addIssue({ code: "custom", path: ["expiresAt"], message: "expiresAt is after createdAt" });
  if ((invitation.state === "superseded") !== (invitation.supersededByInvitationId !== undefined))
    context.addIssue({ code: "custom", path: ["supersededByInvitationId"], message: "only superseded invitations name a replacement" });
  if (invitation.supersededByInvitationId === invitation.id)
    context.addIssue({ code: "custom", path: ["supersededByInvitationId"], message: "replacement id differs" });
});

export const CompanyInvitationCreate110ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_110_SCHEMA_VERSION),
  invitation: CompanyInvitation110Schema,
  authorityGeneration: generation,
  replayed: z.boolean(),
});
export const CompanyInvitationMutation110ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_110_SCHEMA_VERSION),
  invitation: CompanyInvitation110Schema,
  replayed: z.boolean(),
});
export const CompanyInvitationResend110ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_110_SCHEMA_VERSION),
  superseded: CompanyInvitation110Schema,
  replacement: CompanyInvitation110Schema,
  authorityGeneration: generation,
  replayed: z.boolean(),
}).refine(response => response.superseded.supersededByInvitationId === response.replacement.id,
  "the superseded invitation names its replacement");

export const CompanyAdminSnapshot110ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_110_SCHEMA_VERSION),
  company: z.strictObject({
    id: uuid,
    displayName: companyName,
    role: CompanyRole13Schema,
    ownerMemberRef: CompanyMemberRefSchema,
    authorityGeneration: generation,
    policy: CompanyPolicy13Schema,
  }),
  members: z.array(CompanyMember13Schema).min(1).max(100),
  invitations: z.array(CompanyInvitation110Schema).max(100),
}).superRefine((snapshot, context) => {
  const owners = snapshot.members.filter(member => member.role === "owner" && member.state === "active");
  if (owners.length !== 1 || owners[0]?.memberRef !== snapshot.company.ownerMemberRef)
    context.addIssue({ code: "custom", path: ["members"], message: "one active owner matches ownerMemberRef" });
  if (new Set(snapshot.members.map(member => member.memberRef)).size !== snapshot.members.length)
    context.addIssue({ code: "custom", path: ["members"], message: "member refs are unique" });
  if (new Set(snapshot.invitations.map(invitation => invitation.id)).size !== snapshot.invitations.length)
    context.addIssue({ code: "custom", path: ["invitations"], message: "invitation ids are unique" });
});

export const CompanyCapabilities110ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_110_SCHEMA_VERSION),
  wireVersion: z.literal(COMPANY_WORKSPACE_110_WIRE_VALUE),
  supportedWireVersions: z.array(z.string().min(1).check(utf16Max(8))).min(1).max(16),
  features: z.strictObject({ directoryInvitations: z.literal(true) }),
}).refine(response => response.supportedWireVersions.includes(COMPANY_WORKSPACE_110_WIRE_VALUE),
  "a 1.10 platform lists 1.10");

export type CompanyInvitationCreate110Request = z.infer<typeof CompanyInvitationCreate110RequestSchema>;
export type CompanyInvitation110 = z.infer<typeof CompanyInvitation110Schema>;
export type CompanyInvitationCreate110Response = z.infer<typeof CompanyInvitationCreate110ResponseSchema>;
export type CompanyInvitationMutation110Response = z.infer<typeof CompanyInvitationMutation110ResponseSchema>;
export type CompanyInvitationResend110Response = z.infer<typeof CompanyInvitationResend110ResponseSchema>;
export type CompanyAdminSnapshot110Response = z.infer<typeof CompanyAdminSnapshot110ResponseSchema>;
export type CompanyCapabilities110Response = z.infer<typeof CompanyCapabilities110ResponseSchema>;

/**
 * `atum.company-workspace/1.11`: the leave-only refusal amendment.
 *
 * Successful leave responses keep the 1.1 `schemaVersion: 2` body. The new wire
 * reselects only the leave error family so frozen 1.1 clients continue to receive
 * a plain `matrix_409` for a funded last-member leave.
 */
export const COMPANY_WORKSPACE_111_PROFILE = "atum.company-workspace/1.11" as const;
export const COMPANY_WORKSPACE_111_WIRE_VALUE = "1.11" as const;

export const CompanyLeaveRefusalReason111Schema = z.enum([
  "last_admin",
  "company_wallet_not_empty",
]);
export const CompanyLeaveError111Schema = z.union([
  z.strictObject({
    error: z.enum(["matrix_400", "matrix_401", "matrix_403", "matrix_404", "matrix_409", "matrix_429", "matrix_503"]),
  }),
  z.strictObject({
    error: z.literal("matrix_409"),
    details: z.strictObject({ reason: CompanyLeaveRefusalReason111Schema }),
  }),
]);

export type CompanyLeaveRefusalReason111 = z.infer<typeof CompanyLeaveRefusalReason111Schema>;
export type CompanyLeaveError111 = z.infer<typeof CompanyLeaveError111Schema>;

// Additive command profile over Team Space wire 1.4+. Legacy commands stay frozen.
export const COMPANY_CHANNEL_COMMAND_PROFILE_HEADER = "Atum-Company-Channel-Command";
export const COMPANY_CHANNEL_COMMAND_PROFILE_VALUE = "1.1";
const initialMemberRefs = z.array(CompanyMemberRefSchema).max(100)
  .refine(refs => new Set(refs).size === refs.length, "member references are unique");
export const CompanyChannelCreate15RequestSchema = CompanyChannelCreate14RequestSchema.extend({ initialMemberRefs });
export const CompanyChannelAdd15RequestSchema = z.strictObject({
  requestId: uuid, operation: z.literal("add"), memberRef: CompanyMemberRefSchema, expectedChannelGeneration: generation,
});
export const CompanyChannelCommand15RequestSchema = z.union([CompanyChannelCreate15RequestSchema, CompanyChannelAdd15RequestSchema]);
export const CompanyChannelCommand15ResponseSchema = z.strictObject({
  schemaVersion: z.literal(6), operation: z.enum(["create", "add"]), channelId: uuid,
  authorityGeneration: generation, channelGeneration: generation,
  admissions: z.array(CompanyChannelAdmission14Schema.extend({ state: z.literal("active") })).max(101), replayed: z.boolean(),
}).refine(response => new Set(response.admissions.map(item => item.memberRef)).size === response.admissions.length,
  "admission references are unique");
export type CompanyChannelCommand15Request = z.infer<typeof CompanyChannelCommand15RequestSchema>;
export type CompanyChannelCommand15Response = z.infer<typeof CompanyChannelCommand15ResponseSchema>;

// Additive company-policy/1.1 profile over the existing administration endpoints.
export const COMPANY_POLICY_PROFILE_HEADER = "Atum-Company-Policy";
export const CompanyChannelMembershipPolicy11Schema = z.enum(["members", "admins"]);
export const CompanyPolicy11Schema = CompanyPolicy13Schema.extend({
  publicChannelMembership: CompanyChannelMembershipPolicy11Schema,
  privateChannelMembership: CompanyChannelMembershipPolicy11Schema,
});
export const CompanyPolicyUpdate11RequestSchema = CompanyPolicyUpdate13RequestSchema.extend({ policy: CompanyPolicy11Schema });
export const CompanyPolicyUpdate11ResponseSchema = CompanyPolicyUpdate13ResponseSchema.extend({ policy: CompanyPolicy11Schema });
export const CompanyAdminSnapshotPolicy11ResponseSchema = CompanyAdminSnapshot13ResponseSchema.safeExtend({
  company: CompanyAdminSnapshot13ResponseSchema.shape.company.extend({ policy: CompanyPolicy11Schema }),
});
export type CompanyPolicy11 = z.infer<typeof CompanyPolicy11Schema>;
export type CompanyPolicyUpdate11Request = z.infer<typeof CompanyPolicyUpdate11RequestSchema>;
export type CompanyPolicyUpdate11Response = z.infer<typeof CompanyPolicyUpdate11ResponseSchema>;

// Successor profile keeps company-policy/1.1 clients byte-compatible.
export const CompanyPolicy12Schema = CompanyPolicy11Schema.extend({ companyInvitations: CompanyChannelMembershipPolicy11Schema });
export const CompanyPolicyUpdate12RequestSchema = CompanyPolicyUpdate13RequestSchema.extend({ policy: CompanyPolicy12Schema });
export const CompanyPolicyUpdate12ResponseSchema = CompanyPolicyUpdate13ResponseSchema.extend({ policy: CompanyPolicy12Schema });
export const CompanyAdminSnapshotPolicy12ResponseSchema = CompanyAdminSnapshot13ResponseSchema.safeExtend({
  company: CompanyAdminSnapshot13ResponseSchema.shape.company.extend({ policy: CompanyPolicy12Schema }),
});
export const COMPANY_INVITES_PROFILE_HEADER = "Atum-Company-Invites";
export const CompanyInviteCapabilitiesSchema = z.strictObject({
  schemaVersion: z.literal(1),
  directoryInvite: z.enum(["ready", "inactive"]),
  emailInvite: z.enum(["delivery_unavailable", "inactive", "not_configured"]),
  emailCreation: z.enum(["ready", "inactive", "not_configured"]),
  emailDelivery: z.literal("not_implemented"),
  inviteLink: z.enum(["ready", "inactive", "not_configured"]),
  emailAutoClaim: z.enum(["active", "verification_required"]),
});

/**
 * Invite readiness profile 2 (`Atum-Company-Invites: 2`). Profile 1 stays byte-identical. Adds a
 * real delivery state: `emailInvite` is `ready` only when creation, the SES sender and automatic
 * claim are all ready, so one field tells the desktop whether to offer the email method.
 */
export const COMPANY_INVITES_PROFILE_2 = "2";
export const CompanyInviteCapabilities2Schema = z.strictObject({
  schemaVersion: z.literal(2),
  directoryInvite: z.enum(["ready", "inactive"]),
  emailInvite: z.enum(["ready", "delivery_unavailable", "verification_required", "inactive", "not_configured"]),
  emailCreation: z.enum(["ready", "inactive", "not_configured"]),
  emailDelivery: z.enum(["ready", "not_configured"]),
  inviteLink: z.enum(["ready", "inactive", "not_configured"]),
  emailAutoClaim: z.enum(["active", "verification_required"]),
});
/**
 * Mail state of one email invitation the caller created or administers (GET, wire 1.9, profile 2).
 * Carries no address, token or fingerprint; an existing account and an unknown address look alike.
 */
export const CompanyEmailInvitationStatus19ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_19_SCHEMA_VERSION),
  invitationId: uuid,
  mailStatus: z.enum(["queued", "sent", "failed", "cancelled"]),
  sentAt: epochSeconds.nullable(),
  failure: z.enum(["rejected", "exhausted", "unconfirmed"]).nullable(),
}).superRefine((value, context) => {
  if ((value.mailStatus === "failed") !== (value.failure !== null))
    context.addIssue({ code: "custom", path: ["failure"], message: "failure is present exactly when mailStatus is failed" });
  if (value.mailStatus === "sent" && value.sentAt === null)
    context.addIssue({ code: "custom", path: ["sentAt"], message: "sent requires sentAt" });
});

export type CompanyInviteCapabilities2 = z.infer<typeof CompanyInviteCapabilities2Schema>;
export type CompanyEmailInvitationStatus19Response = z.infer<typeof CompanyEmailInvitationStatus19ResponseSchema>;
export type CompanyPolicy12 = z.infer<typeof CompanyPolicy12Schema>;
export type CompanyPolicyUpdate12Request = z.infer<typeof CompanyPolicyUpdate12RequestSchema>;
export type CompanyPolicyUpdate12Response = z.infer<typeof CompanyPolicyUpdate12ResponseSchema>;
export type CompanyInviteCapabilities = z.infer<typeof CompanyInviteCapabilitiesSchema>;

/**
 * `atum.company-workspace/1.12`: add an existing person to a company directly.
 *
 * Opt-in by `Atum-Company-Wire: 1.12`; every earlier profile is byte-identical. The person does not
 * accept: authority is the adder's role plus the company's `directMemberAdd` policy (company-policy/1.3),
 * and the result is the same membership state an accepted invitation produces. The add is a normal
 * command with a request ID, so a retry replays the stored result. SQL authority: 0409.
 *
 * Every completed outcome reserves its request ID and carries `replayed`: a retry with the same input returns the
 * stored answer (`replayed: true`), and any change (target, target kind, role, actor) under that ID is a 409.
 *
 * Privacy: a Matrix-ID target that cannot be added for any reason the adder is not entitled to know
 * (no such person, hidden, at their own company limit, mid-removal) is one indistinguishable
 * `unknown_user`. An email target never adds: it takes the email-invitation path and always answers
 * `invited`, whether or not an account exists for the address.
 */
export const COMPANY_WORKSPACE_112_PROFILE = "atum.company-workspace/1.12" as const;
export const COMPANY_WORKSPACE_112_WIRE_VALUE = "1.12" as const;
export const COMPANY_WORKSPACE_112_SCHEMA_VERSION = 12 as const;
export const COMPANY_DIRECT_ADD_CAPABILITY = "company.direct-add" as const;

/** Who may add directly. `members` still requires the invitation policy to allow members. */
export const CompanyDirectAddPolicySchema = z.enum(["admins", "members"]);

// An email target is an invitation and can only carry the member role (an admin is a directory-person act):
// the schema is the Shell's rule, so a client cannot build a request the route will refuse.
export const CompanyMemberAdd112RequestSchema = z.union([
  z.strictObject({
    requestId: uuid,
    target: z.strictObject({ kind: z.literal("matrixUser"), memberMatrixUser: CompanyMatrixUser110Schema }),
    role: CompanyAssignableRole13Schema,
  }),
  z.strictObject({
    requestId: uuid,
    target: z.strictObject({ kind: z.literal("email"), email: email19, locale: CompanyEmailInvitationLocale19Schema }),
    role: z.literal("member"),
  }),
]);

export const COMPANY_MEMBER_ADD_ROSTER_LIMIT = 100 as const;
export const CompanyMemberAdd112ResponseSchema = z.discriminatedUnion("outcome", [
  z.strictObject({
    schemaVersion: z.literal(COMPANY_WORKSPACE_112_SCHEMA_VERSION), outcome: z.literal("added"),
    companyId: uuid, memberRef: CompanyMemberRefSchema, role: CompanyAssignableRole13Schema,
    /** The history row (an invitation already in state `accepted`). */
    invitationId: uuid, authorityGeneration: generation, replayed: z.boolean(),
  }),
  z.strictObject({
    schemaVersion: z.literal(COMPANY_WORKSPACE_112_SCHEMA_VERSION), outcome: z.literal("already_member"),
    companyId: uuid, memberRef: CompanyMemberRefSchema, replayed: z.boolean(),
  }),
  /** Email target only: identical for an address with an account and one without. */
  z.strictObject({
    schemaVersion: z.literal(COMPANY_WORKSPACE_112_SCHEMA_VERSION), outcome: z.literal("invited"),
    invitationId: uuid, expiresAt: epochSeconds, replayed: z.boolean(),
  }),
  z.strictObject({
    schemaVersion: z.literal(COMPANY_WORKSPACE_112_SCHEMA_VERSION), outcome: z.literal("not_allowed"),
    reason: z.enum(["admins_only", "owner_only_role"]), replayed: z.boolean(),
  }),
  z.strictObject({
    schemaVersion: z.literal(COMPANY_WORKSPACE_112_SCHEMA_VERSION), outcome: z.literal("roster_full"),
    limit: z.literal(COMPANY_MEMBER_ADD_ROSTER_LIMIT), replayed: z.boolean(),
  }),
  z.strictObject({
    schemaVersion: z.literal(COMPANY_WORKSPACE_112_SCHEMA_VERSION), outcome: z.literal("unknown_user"), replayed: z.boolean(),
  }),
]);

/**
 * What the calling person can do in one company (GET, wire 1.12). `invite_only`: may invite, may not
 * add. `not_allowed`: neither. `assignableRoles` is what an add or invitation may grant.
 */
export const CompanyMemberAddReadiness112ResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_WORKSPACE_112_SCHEMA_VERSION),
  companyId: uuid,
  directAdd: z.enum(["allowed", "invite_only", "not_allowed"]),
  policy: CompanyDirectAddPolicySchema,
  assignableRoles: z.array(CompanyAssignableRole13Schema).max(2),
  rosterRemaining: z.number().int().min(0).max(COMPANY_MEMBER_ADD_ROSTER_LIMIT),
}).superRefine((value, context) => {
  if ((value.directAdd === "not_allowed") !== (value.assignableRoles.length === 0))
    context.addIssue({ code: "custom", path: ["assignableRoles"], message: "roles are empty exactly when nothing is allowed" });
  if (new Set(value.assignableRoles).size !== value.assignableRoles.length)
    context.addIssue({ code: "custom", path: ["assignableRoles"], message: "roles are unique" });
});

/** Invite readiness profile 3 (`Atum-Company-Invites: 3`): profile 2 plus the install-level direct-add signal. */
export const COMPANY_INVITES_PROFILE_3 = "3";
export const CompanyInviteCapabilities3Schema = z.strictObject({
  ...CompanyInviteCapabilities2Schema.shape,
  schemaVersion: z.literal(3),
  directAdd: z.enum(["ready", "inactive"]),
});

/** Company policy 1.3 (`Atum-Company-Policy: 1.3`, wire 1.3): policy 1.2 plus `directMemberAdd`. */
export const COMPANY_POLICY_PROFILE_3 = "1.3";
export const CompanyPolicy3Schema = CompanyPolicy12Schema.extend({ directMemberAdd: CompanyDirectAddPolicySchema });
export const CompanyPolicyUpdate3RequestSchema = CompanyPolicyUpdate13RequestSchema.extend({ policy: CompanyPolicy3Schema });
export const CompanyPolicyUpdate3ResponseSchema = CompanyPolicyUpdate13ResponseSchema.extend({ policy: CompanyPolicy3Schema });
export const CompanyAdminSnapshotPolicy3ResponseSchema = CompanyAdminSnapshot13ResponseSchema.safeExtend({
  company: CompanyAdminSnapshot13ResponseSchema.shape.company.extend({ policy: CompanyPolicy3Schema }),
});

export type CompanyMemberAdd112Request = z.infer<typeof CompanyMemberAdd112RequestSchema>;
export type CompanyMemberAdd112Response = z.infer<typeof CompanyMemberAdd112ResponseSchema>;
export type CompanyMemberAddReadiness112Response = z.infer<typeof CompanyMemberAddReadiness112ResponseSchema>;
export type CompanyInviteCapabilities3 = z.infer<typeof CompanyInviteCapabilities3Schema>;
export type CompanyPolicy3 = z.infer<typeof CompanyPolicy3Schema>;
export type CompanyPolicyUpdate3Request = z.infer<typeof CompanyPolicyUpdate3RequestSchema>;
export type CompanyPolicyUpdate3Response = z.infer<typeof CompanyPolicyUpdate3ResponseSchema>;

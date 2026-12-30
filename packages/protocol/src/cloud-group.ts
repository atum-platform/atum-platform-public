import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

// atum.cloud-group/1 (spec/cloud-group/v1): a cloud assistant in a group chat. Owner decision
// 2026-10-24, "Full while only you": the assistant keeps its usual memory, tools and Macs while the
// owner is the room's only human, and answers reply-only as soon as another person is a member.
// The platform gate decides at claim and again at publish; the controller never names the owner, the
// sender, the audience or the profile. These are the wire shapes plus the pure reference decisions the
// pack's fixtures are executed through. Nothing here reads Matrix, a ledger or a clock.
//
// Three guards close the mid-turn join: the platform keeps a monotonic per-room audience epoch that a
// join or invite bumps; the invocation records it at claim; the controller asks the fence before every
// authority-bearing effect and the publish gate before the relay sends. Any epoch advance is a permanent
// taint of the invocation: it can only finish reply_only, even if the person left again. Every gate proves the
// freshness of the membership facts it decides on with ONE rule (a stream-position comparison, reviews r2 and r3,
// groupFreshness): a projector that lags the request, or a position that cannot be proven, makes the claim
// reply_only, withholds the full run at publish and halts the fence, instead of deciding on stale facts. A delegated
// child runs under the parent's invocation and asks the same fence before each of its own effects.
export const CLOUD_GROUP_PROFILE = "atum.cloud-group/1" as const;
export const CLOUD_GROUP_MEMBERS_MAX = 100 as const;
export const CLOUD_GROUP_MEMBERSHIP_MAX_AGE_MS = 5_000 as const;
// Pilot: no agent-to-agent chains for a cloud assistant.
export const CLOUD_GROUP_CHAIN_DEPTH_MAX = 0 as const;
export const CLOUD_GROUP_ADD_PERSON_WARNING_COPY_KEY = "cloudGroup.addPersonWarning" as const;
export const CLOUD_GROUP_CAPABILITIES = [
  "memoryRead", "memoryWrite", "files", "terminal", "code", "web", "browser", "google",
  "devices", "sessionSearch", "ownerChats", "skills", "cron", "mcp", "messaging", "delegation",
] as const;

const timestamp = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const epoch = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
// A Synapse room stream position (the current-state / stream token as an integer); only ever compared.
const streamPosition = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const microProtons = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const requestId = z.string().min(1).check(utf16Max(128)).regex(/^[A-Za-z0-9._:-]+$/u);
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const userId = z.string().check(utf16Min(3)).check(utf16Max(1024)).regex(/^@[!-~]+:[!-~]+$/u);
const roomId = z.string().check(utf16Min(2)).check(utf16Max(1024)).regex(/^![!-~]+$/u);
const eventId = z.string().check(utf16Min(2)).check(utf16Max(1024)).regex(/^\$[!-~]+$/u);

export const GroupMemberKindSchema = z.enum(["owner", "owner_agent", "app_bot", "other_agent", "human"]);
export const GroupAudienceKindSchema = z.enum(["owner_agent", "app_bot", "other_agent", "human"]);
export const GroupMembershipSchema = z.enum(["join", "invite", "leave", "ban", "knock"]);
export const GroupProfileSchema = z.enum(["full", "reply_only"]);
export const GroupRoomModeSchema = z.enum(["meeting", "shared"]);
export const GroupEventKindSchema = z.enum(["text", "edit", "reaction", "redaction", "thread", "file", "notice"]);
export const GroupReplyTargetSchema = z.enum(["none", "self", "own_agent", "other_agent", "app_bot", "person"]);
export const GroupHistoryVisibilitySchema = z.enum(["shared", "invited", "joined", "world_readable"]);
export const GroupCapabilitySchema = z.enum(CLOUD_GROUP_CAPABILITIES);
export const GroupIgnoreReasonSchema = z.enum([
  "event_already_invoked", "encrypted_room", "agent_not_member", "owner_not_member", "sender_unverified",
  "agent_sender", "sender_not_owner", "not_text", "not_addressed",
]);
export const GroupAddressedBySchema = z.enum(["mention", "reply"]);
export const GroupWithholdRoomReasonSchema = z.enum(["encrypted_room", "agent_not_member", "owner_not_member"]);

export type GroupMemberKind = z.infer<typeof GroupMemberKindSchema>;
export type GroupMembership = z.infer<typeof GroupMembershipSchema>;
export type GroupProfile = z.infer<typeof GroupProfileSchema>;
export type GroupIgnoreReason = z.infer<typeof GroupIgnoreReasonSchema>;
export type GroupCapability = (typeof CLOUD_GROUP_CAPABILITIES)[number];
export type GroupCapabilities = Record<GroupCapability, boolean>;

export const GroupAudienceMemberSchema = z.object({
  userId,
  membership: GroupMembershipSchema,
  kind: GroupAudienceKindSchema,
}).strict();
export type GroupAudienceMember = z.infer<typeof GroupAudienceMemberSchema>;
const members = z.array(GroupAudienceMemberSchema).max(CLOUD_GROUP_MEMBERS_MAX);

export const GROUP_FLAGS_FULL = { shared_room: false, reply_only: false, pet_surface: false } as const;
export const GROUP_FLAGS_REPLY_ONLY = { shared_room: true, reply_only: true, pet_surface: false } as const;
const FlagsFullSchema = z.object({
  shared_room: z.literal(false), reply_only: z.literal(false), pet_surface: z.literal(false),
}).strict();
const FlagsReplyOnlySchema = z.object({
  shared_room: z.literal(true), reply_only: z.literal(true), pet_surface: z.literal(false),
}).strict();

const capabilityShape = <T extends z.ZodTypeAny>(schema: T) =>
  Object.fromEntries(CLOUD_GROUP_CAPABILITIES.map((name) => [name, schema])) as Record<GroupCapability, T>;
// full: each switch is the agent's own usual policy, never widened by this contract.
export const GroupCapabilitiesFullSchema = z.object(capabilityShape(z.boolean())).strict();
// reply_only: every switch is off, no exception.
export const GroupCapabilitiesReplyOnlySchema = z.object(capabilityShape(z.literal(false))).strict();

export function groupCapabilities(value: boolean): GroupCapabilities {
  return Object.fromEntries(CLOUD_GROUP_CAPABILITIES.map((name) => [name, value])) as GroupCapabilities;
}

// ---- freshness: one rule for the claim, the publish gate and the fence ----------------------------------
// The membership facts a gate decides on come from a projector that can lag the Synapse stream. Every gate
// therefore proves the facts are at least as new as the room: observedStreamPosition is the room's current stream
// position the platform read when the gate was called, factsStreamPosition the position the facts reflect (null =
// not known), or the facts come from a direct authoritative current-state read taken at or after the call, flagged as
// such. The controller supplies none of it.
const freshnessAuthoritativeShape = { source: z.literal("authoritative") };
const freshnessProjectedShape = {
  source: z.literal("projected"),
  observedStreamPosition: streamPosition.nullable(), factsStreamPosition: streamPosition.nullable(),
};
export const GroupFreshnessSchema = z.union([
  z.object(freshnessAuthoritativeShape).strict(),
  z.object(freshnessProjectedShape).strict(),
]);
export type GroupFreshness = z.infer<typeof GroupFreshnessSchema>;
export type GroupFreshnessVerdict = "fresh" | "lagging" | "unknown";

/**
 * The single freshness check. An authoritative read is fresh. Projected facts are fresh only when both positions are
 * known and the facts are at or after the room's position (the projector has caught up); behind it they are lagging;
 * with a position unknown (lag it cannot measure, a failed read) they are unknown. Anything but fresh fails closed.
 */
export function groupFreshness(freshness: GroupFreshness): GroupFreshnessVerdict {
  if (freshness.source === "authoritative") return "fresh";
  const { observedStreamPosition: observed, factsStreamPosition: at } = freshness;
  if (observed === null || at === null) return "unknown";
  return at >= observed ? "fresh" : "lagging";
}

// ---- decisions ---------------------------------------------------------------------------------

const claimIgnoredShape = {
  admitted: z.literal(false), silent: z.literal(true), reason: GroupIgnoreReasonSchema,
};
// claimEpoch: the room's audience epoch the invocation recorded at claim (read before the audience).
const claimAdmittedFullShape = {
  admitted: z.literal(true), addressedBy: GroupAddressedBySchema, profile: z.literal("full"),
  flags: FlagsFullSchema, capabilities: GroupCapabilitiesFullSchema, claimEpoch: epoch,
};
const claimAdmittedReplyShape = {
  admitted: z.literal(true), addressedBy: GroupAddressedBySchema, profile: z.literal("reply_only"),
  flags: FlagsReplyOnlySchema, capabilities: GroupCapabilitiesReplyOnlySchema, claimEpoch: epoch,
};
// freshness: the evidence the membership facts of this decision were proven fresh (or not) with, see GroupFreshnessSchema.
const envelopeShape = { invocationId: uuid, membershipReadAt: timestamp, decidedAt: timestamp, freshness: GroupFreshnessSchema };

export const GroupClaimDecisionSchema = z.union([
  z.object(claimIgnoredShape).strict(),
  z.object(claimAdmittedFullShape).strict(),
  z.object(claimAdmittedReplyShape).strict(),
]);
export type GroupClaimDecision = z.infer<typeof GroupClaimDecisionSchema>;

// tainted: the room's audience epoch advanced past the invocation's claim epoch. It is permanent for the
// invocation, so a full run that is tainted never publishes, even when the person has already left.
const publishOkFullShape = {
  verdict: z.literal("publish"), profileClaimed: z.literal("full"), profileUsed: z.literal("full"),
  profileAtPublish: z.literal("full"), tainted: z.literal(false),
};
const publishOkReplyShape = {
  verdict: z.literal("publish"), profileClaimed: GroupProfileSchema, profileUsed: z.literal("reply_only"),
  profileAtPublish: GroupProfileSchema, tainted: z.boolean(),
};
const withholdDowngradedShape = {
  verdict: z.literal("withhold"), reason: z.literal("profile_downgraded"), rerun: z.literal("reply_only"),
  profileClaimed: z.literal("full"), profileUsed: z.literal("full"), profileAtPublish: GroupProfileSchema,
  tainted: z.boolean(),
};
const withholdExceedsShape = {
  verdict: z.literal("withhold"), reason: z.literal("profile_exceeds_claim"), rerun: z.literal("none"),
  profileClaimed: z.literal("reply_only"), profileUsed: z.literal("full"), profileAtPublish: GroupProfileSchema,
  tainted: z.boolean(),
};
const withholdRoomShape = {
  verdict: z.literal("withhold"), reason: GroupWithholdRoomReasonSchema, rerun: z.literal("none"),
  profileClaimed: GroupProfileSchema, profileUsed: GroupProfileSchema, tainted: z.boolean(),
};

export const GroupPublishDecisionSchema = z.union([
  z.object(publishOkFullShape).strict(),
  z.object(publishOkReplyShape).strict(),
  z.object(withholdDowngradedShape).strict(),
  z.object(withholdExceedsShape).strict(),
  z.object(withholdRoomShape).strict(),
]);
export type GroupPublishDecision = z.infer<typeof GroupPublishDecisionSchema>;

// The platform reads membership live; the read may be at most 5 s old when it decides.
function checkFreshness(value: { membershipReadAt: number; decidedAt: number }, context: z.RefinementCtx): void {
  if (value.membershipReadAt > value.decidedAt) {
    context.addIssue({ code: "custom", path: ["membershipReadAt"], message: "membership was read after the decision" });
  }
  if (value.decidedAt > value.membershipReadAt + CLOUD_GROUP_MEMBERSHIP_MAX_AGE_MS) {
    context.addIssue({ code: "custom", path: ["decidedAt"], message: "membership read is older than the freshness bound" });
  }
}

function checkProvenFresh(freshness: GroupFreshness, path: string, context: z.RefinementCtx): void {
  if (groupFreshness(freshness) !== "fresh") {
    context.addIssue({ code: "custom", path: [path], message: "a full decision requires membership facts proven fresh" });
  }
}

export const GroupClaimRequestSchema = z.object({
  invocationId: uuid, roomId, eventId, agentUserId: userId,
}).strict();

export const GroupClaimResponseSchema = z.union([
  z.object({ ...claimIgnoredShape, ...envelopeShape }).strict(),
  z.object({ ...claimAdmittedFullShape, ...envelopeShape }).strict(),
  z.object({ ...claimAdmittedReplyShape, ...envelopeShape }).strict(),
]).superRefine(checkFreshness).superRefine((value, context) => {
  // A full claim is a claim that the audience is known to be empty, so its facts must be proven fresh.
  if ("profile" in value && value.profile === "full") checkProvenFresh(value.freshness, "profile", context);
});

export const GroupPublishRequestSchema = z.object({
  invocationId: uuid, roomId, eventId, agentUserId: userId, profileUsed: GroupProfileSchema,
}).strict();

const publishEnvelopeShape = { ...envelopeShape, claimEpoch: epoch, audienceEpoch: epoch };

// The epoch only grows, and `tainted` is exactly "it grew".
function checkTaint(value: { claimEpoch: number; audienceEpoch: number; tainted?: boolean }, context: z.RefinementCtx): void {
  if (value.claimEpoch > value.audienceEpoch) {
    context.addIssue({ code: "custom", path: ["audienceEpoch"], message: "the audience epoch went backwards" });
  }
  if (value.tainted !== undefined && value.tainted !== value.audienceEpoch > value.claimEpoch) {
    context.addIssue({ code: "custom", path: ["tainted"], message: "tainted must equal audienceEpoch > claimEpoch" });
  }
}

export const GroupPublishResponseSchema = z.union([
  z.object({ ...publishOkFullShape, ...publishEnvelopeShape }).strict(),
  z.object({ ...publishOkReplyShape, ...publishEnvelopeShape }).strict(),
  z.object({ ...withholdDowngradedShape, ...publishEnvelopeShape }).strict(),
  z.object({ ...withholdExceedsShape, ...publishEnvelopeShape }).strict(),
  z.object({ ...withholdRoomShape, ...publishEnvelopeShape }).strict(),
]).superRefine(checkFreshness).superRefine(checkTaint).superRefine((value, context) => {
  // profileAtPublish full is a statement about the live audience, which needs facts proven fresh.
  if ("profileAtPublish" in value && value.profileAtPublish === "full") checkProvenFresh(value.freshness, "profileAtPublish", context);
});

// ---- the fence: asked before EVERY authority-bearing effect ---------------------------------------
// effect: the capability the controller is about to exercise. Every capability is fenced, reads of
// private context included, so a turn that is about to become reply_only never pulls more in.

const fenceProceedShape = { verdict: z.literal("proceed"), profile: z.literal("full") };
const fenceAudienceChangedShape = {
  verdict: z.literal("halt"), reason: z.literal("audience_changed"), rerun: z.literal("reply_only"),
};
// Freshness (reviews r2, r3: the rule every gate shares, groupFreshness): the membership facts must be proven at or after
// the room's stream position when the fence was called. Behind it (membership_lagging) or not provable
// (membership_unknown: lag, read failure, unknown position) the fence fails closed: halt, reply_only rerun. Never a
// proceed on stale data.
const fenceLaggingShape = {
  verdict: z.literal("halt"), reason: z.literal("membership_lagging"), rerun: z.literal("reply_only"),
};
const fenceUnknownShape = {
  verdict: z.literal("halt"), reason: z.literal("membership_unknown"), rerun: z.literal("reply_only"),
};
const fenceReplyOnlyShape = {
  verdict: z.literal("halt"), reason: z.literal("profile_reply_only"), rerun: z.literal("none"),
};
const fenceRoomShape = { verdict: z.literal("halt"), reason: GroupWithholdRoomReasonSchema, rerun: z.literal("none") };

export const GroupFenceDecisionSchema = z.union([
  z.object(fenceProceedShape).strict(),
  z.object(fenceAudienceChangedShape).strict(),
  z.object(fenceLaggingShape).strict(),
  z.object(fenceUnknownShape).strict(),
  z.object(fenceReplyOnlyShape).strict(),
  z.object(fenceRoomShape).strict(),
]);
export type GroupFenceDecision = z.infer<typeof GroupFenceDecisionSchema>;

// childRunId: set by a delegated child run. The child runs under the PARENT's invocationId, profile and claimEpoch
// (it never claims) and asks this fence before each of its own authority-bearing effects. The decision is the
// invocation's, so it is the same for parent and child; the marker keys the child's request separately.
export const GroupFenceRequestSchema = z.object({
  invocationId: uuid, roomId, eventId, agentUserId: userId, effect: GroupCapabilitySchema, childRunId: requestId.optional(),
}).strict();

// freshness: the evidence for the membership facts (the epoch) this answer was decided on.
const fenceEnvelopeShape = {
  invocationId: uuid, claimEpoch: epoch, audienceEpoch: epoch, decidedAt: timestamp, freshness: GroupFreshnessSchema,
};

export const GroupFenceResponseSchema = z.union([
  z.object({ ...fenceProceedShape, ...fenceEnvelopeShape }).strict(),
  z.object({ ...fenceAudienceChangedShape, ...fenceEnvelopeShape }).strict(),
  z.object({ ...fenceLaggingShape, ...fenceEnvelopeShape }).strict(),
  z.object({ ...fenceUnknownShape, ...fenceEnvelopeShape }).strict(),
  z.object({ ...fenceReplyOnlyShape, ...fenceEnvelopeShape }).strict(),
  z.object({ ...fenceRoomShape, ...fenceEnvelopeShape }).strict(),
]).superRefine((value, context) => {
  checkTaint(value, context);
  const freshness = groupFreshness(value.freshness);
  const reason = "reason" in value ? value.reason : undefined;
  if (value.verdict === "proceed" && value.audienceEpoch !== value.claimEpoch) {
    context.addIssue({ code: "custom", path: ["verdict"], message: "proceed requires an unchanged audience epoch" });
  }
  if (value.verdict === "proceed" && freshness !== "fresh") {
    context.addIssue({ code: "custom", path: ["verdict"], message: "proceed requires membership facts proven fresh" });
  }
  if (reason === "audience_changed" && value.audienceEpoch <= value.claimEpoch) {
    context.addIssue({ code: "custom", path: ["reason"], message: "audience_changed requires an advanced audience epoch" });
  }
  if (reason === "membership_lagging" && freshness !== "lagging") {
    context.addIssue({ code: "custom", path: ["reason"], message: "membership_lagging requires facts behind the observed stream position" });
  }
  if (reason === "membership_unknown" && freshness !== "unknown") {
    context.addIssue({ code: "custom", path: ["reason"], message: "membership_unknown requires an unproven stream position" });
  }
  if ((reason === "membership_lagging" || reason === "membership_unknown") && value.audienceEpoch !== value.claimEpoch) {
    context.addIssue({ code: "custom", path: ["reason"], message: "an advanced epoch is reported as audience_changed" });
  }
});

// ---- facts (verified-reader output; never wire) --------------------------------------------------

// audienceComplete is false when the reader saw more than CLOUD_GROUP_MEMBERS_MAX entries, a truncated or
// paginated page, a failed read or an unknown state: the audience is then not known to be empty.
const audienceComplete = z.boolean();

export const GroupProfileFactsSchema = z.object({ roomId, members, audienceComplete }).strict();

export const GroupClaimFactsSchema = z.object({
  roomId, eventId, agentUserId: userId,
  encrypted: z.boolean(),
  agentMembership: GroupMembershipSchema, ownerMembership: GroupMembershipSchema,
  senderKind: GroupMemberKindSchema, senderVerified: z.boolean(), eventKind: GroupEventKindSchema,
  mentionsAgent: z.boolean(), mentionsOtherOwnAgent: z.boolean(), mentionsRoom: z.boolean(),
  replyTarget: GroupReplyTargetSchema,
  eventAlreadyInvoked: z.boolean(),
  members, audienceComplete, audienceEpoch: epoch,
  freshness: GroupFreshnessSchema,
}).strict();
export type GroupClaimFacts = z.infer<typeof GroupClaimFactsSchema>;

export const GroupPublishFactsSchema = z.object({
  roomId, eventId, agentUserId: userId,
  encrypted: z.boolean(),
  agentMembership: GroupMembershipSchema, ownerMembership: GroupMembershipSchema,
  profileClaimed: GroupProfileSchema, profileUsed: GroupProfileSchema,
  members, audienceComplete, claimEpoch: epoch, audienceEpoch: epoch,
  freshness: GroupFreshnessSchema,
}).strict().superRefine(checkTaint);
export type GroupPublishFacts = z.infer<typeof GroupPublishFactsSchema>;

export const GroupFenceFactsSchema = z.object({
  roomId, eventId, agentUserId: userId,
  encrypted: z.boolean(),
  agentMembership: GroupMembershipSchema, ownerMembership: GroupMembershipSchema,
  effect: GroupCapabilitySchema,
  // The profile the platform currently holds for the invocation: reply_only from the claim or once moved.
  invocationProfile: GroupProfileSchema,
  claimEpoch: epoch, audienceEpoch: epoch,
  freshness: GroupFreshnessSchema,
  // Present for a delegated child's request; the decision does not depend on it.
  childRunId: requestId.optional(),
}).strict().superRefine(checkTaint);
export type GroupFenceFacts = z.infer<typeof GroupFenceFactsSchema>;

export const GroupDisclosureFactsSchema = z.object({
  roomId,
  historyVisibility: GroupHistoryVisibilitySchema,
  encrypted: z.boolean(),
  ownerAgentJoined: z.boolean(),
  added: GroupAudienceMemberSchema,
}).strict();
export type GroupDisclosureFacts = z.infer<typeof GroupDisclosureFactsSchema>;

export const GroupProfileResultSchema = z.union([
  z.object({
    profile: z.literal("full"), others: z.literal(0), roomMode: z.literal("meeting"), audienceComplete: z.literal(true),
  }).strict(),
  z.object({
    profile: z.literal("reply_only"), others: z.number().int().min(1).max(CLOUD_GROUP_MEMBERS_MAX),
    roomMode: z.literal("shared"), audienceComplete: z.literal(true),
  }).strict(),
  // Overflow, truncation or an unknown read: fail closed. `others` is only what was seen.
  z.object({
    profile: z.literal("reply_only"), others: z.number().int().min(0).max(CLOUD_GROUP_MEMBERS_MAX),
    roomMode: z.literal("shared"), audienceComplete: z.literal(false),
  }).strict(),
]);
export type GroupProfileResult = z.infer<typeof GroupProfileResultSchema>;

export const GroupDisclosureResultSchema = z.union([
  z.object({ warn: z.literal(true), copyKey: z.literal(CLOUD_GROUP_ADD_PERSON_WARNING_COPY_KEY) }).strict(),
  z.object({ warn: z.literal(false) }).strict(),
]);
export type GroupDisclosureResult = z.infer<typeof GroupDisclosureResultSchema>;

// ---- reference decisions ----------------------------------------------------------------------------

/**
 * Another person: a member who is joined or invited and is a human or another person's agent. The
 * owner's own agents and app bots never count; leave, ban and knock never count. An invitee counts
 * because a shared-history room shows them everything the moment they join.
 */
export function countsAsAnotherPerson(member: Pick<GroupAudienceMember, "membership" | "kind">): boolean {
  return (member.membership === "join" || member.membership === "invite")
    && (member.kind === "human" || member.kind === "other_agent");
}

/**
 * The profile a turn runs under, derived from live membership; never stored, never sticky. An audience
 * that is not known to be complete (more than the bound, truncated, failed read) is reply_only.
 */
export function deriveGroupProfile(facts: { members: readonly GroupAudienceMember[]; audienceComplete: boolean }): GroupProfileResult {
  const others = facts.members.filter(countsAsAnotherPerson).length;
  if (!facts.audienceComplete) return { profile: "reply_only", others, roomMode: "shared", audienceComplete: false };
  return others === 0
    ? { profile: "full", others: 0, roomMode: "meeting", audienceComplete: true }
    : { profile: "reply_only", others, roomMode: "shared", audienceComplete: true };
}

/**
 * The audience as a gate may use it: complete (not overflowed, truncated or failed) AND read from membership facts
 * proven fresh. Either failing makes the audience not known to be empty, so the profile is reply_only (a claim) and a
 * full run is withheld (publish). The same rule feeds the claim and the publish gate; the fence applies it too.
 */
function knownAudience(facts: { members: readonly GroupAudienceMember[]; audienceComplete: boolean; freshness: GroupFreshness }) {
  return { members: facts.members, audienceComplete: facts.audienceComplete && groupFreshness(facts.freshness) === "fresh" };
}

export type GroupClaimOutcome =
  | { admitted: false; silent: true; reason: GroupIgnoreReason }
  | { admitted: true; addressedBy: "mention" | "reply"; profile: GroupProfile; claimEpoch: number };

const ignore = (reason: GroupIgnoreReason): GroupClaimOutcome => ({ admitted: false, silent: true, reason });

/**
 * Admission, first failing stage wins: a second invocation for the trigger event, encrypted room, agent and owner membership, verified sender,
 * an agent sender (no chains), a non-owner sender, a non-text event, then addressing. A mention of
 * the agent wins; otherwise a reply to the agent counts only when no other of the owner's agents is
 * mentioned. m.mentions.room and message text never address an agent.
 */
export function decideGroupClaim(facts: GroupClaimFacts): GroupClaimOutcome {
  if (facts.eventAlreadyInvoked) return ignore("event_already_invoked");
  if (facts.encrypted) return ignore("encrypted_room");
  if (facts.agentMembership !== "join") return ignore("agent_not_member");
  if (facts.ownerMembership !== "join") return ignore("owner_not_member");
  if (!facts.senderVerified) return ignore("sender_unverified");
  if (facts.senderKind === "owner_agent" || facts.senderKind === "app_bot" || facts.senderKind === "other_agent") {
    return ignore("agent_sender");
  }
  if (facts.senderKind !== "owner") return ignore("sender_not_owner");
  if (facts.eventKind !== "text") return ignore("not_text");
  const addressedBy = facts.mentionsAgent
    ? "mention"
    : !facts.mentionsOtherOwnAgent && facts.replyTarget === "self" ? "reply" : null;
  if (addressedBy === null) return ignore("not_addressed");
  return { admitted: true, addressedBy, profile: deriveGroupProfile(knownAudience(facts)).profile, claimEpoch: facts.audienceEpoch };
}

/** The wire decision for an outcome; `usual` is the agent's own full-profile switches (reply_only ignores it). */
export function groupClaimDecision(outcome: GroupClaimOutcome, usual: GroupCapabilities): GroupClaimDecision {
  if (!outcome.admitted) return { admitted: false, silent: true, reason: outcome.reason };
  return outcome.profile === "full"
    ? {
      admitted: true, addressedBy: outcome.addressedBy, profile: "full", flags: GROUP_FLAGS_FULL,
      capabilities: { ...usual }, claimEpoch: outcome.claimEpoch,
    }
    : {
      admitted: true, addressedBy: outcome.addressedBy, profile: "reply_only", flags: GROUP_FLAGS_REPLY_ONLY,
      capabilities: groupCapabilities(false) as z.infer<typeof GroupCapabilitiesReplyOnlySchema>,
      claimEpoch: outcome.claimEpoch,
    };
}

/**
 * The publish check. A run under full is private-context for its whole life, so it publishes only while
 * the invocation is untainted (the audience epoch has not advanced since claim) and the live audience is
 * still full, on membership facts proven fresh (groupFreshness). Either failing withholds it and the platform moves the invocation to reply_only (`rerun`).
 * Taint is monotonic: a person who joined and left inside the turn still downgrades it. A turn never
 * upgrades: a reply_only claim that reports a full run is refused.
 */
export function decideGroupPublish(facts: GroupPublishFacts): GroupPublishDecision {
  const { profileClaimed, profileUsed } = facts;
  const tainted = facts.audienceEpoch > facts.claimEpoch;
  const room = (reason: z.infer<typeof GroupWithholdRoomReasonSchema>): GroupPublishDecision =>
    ({ verdict: "withhold", reason, rerun: "none", profileClaimed, profileUsed, tainted });
  if (facts.encrypted) return room("encrypted_room");
  if (facts.agentMembership !== "join") return room("agent_not_member");
  if (facts.ownerMembership !== "join") return room("owner_not_member");
  const profileAtPublish = deriveGroupProfile(knownAudience(facts)).profile;
  if (profileUsed === "full" && profileClaimed === "reply_only") {
    return { verdict: "withhold", reason: "profile_exceeds_claim", rerun: "none", profileClaimed: "reply_only", profileUsed: "full", profileAtPublish, tainted };
  }
  if (profileUsed === "full") {
    return !tainted && profileAtPublish === "full"
      ? { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false }
      : { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish, tainted };
  }
  return { verdict: "publish", profileClaimed, profileUsed: "reply_only", profileAtPublish, tainted };
}

/**
 * The fence check, asked before every authority-bearing effect of a full run, by the run itself or by a
 * delegated child under the same invocation. First match wins: an unusable room; an invocation already
 * reply_only (a reply_only turn has no effect to run); an epoch that advanced since claim (conclusive even from
 * stale facts, because the epoch only grows); facts not proven fresh by groupFreshness, the rule the claim and the
 * publish gate share (lagging projector, read failure, unknown position: fail closed); otherwise proceed. Every
 * halt that reruns reply_only moves the invocation to reply_only atomically (see invocationProfileAfterFence).
 */
export function decideGroupFence(facts: GroupFenceFacts): GroupFenceDecision {
  const room = (reason: z.infer<typeof GroupWithholdRoomReasonSchema>): GroupFenceDecision =>
    ({ verdict: "halt", reason, rerun: "none" });
  if (facts.encrypted) return room("encrypted_room");
  if (facts.agentMembership !== "join") return room("agent_not_member");
  if (facts.ownerMembership !== "join") return room("owner_not_member");
  if (facts.invocationProfile === "reply_only") return { verdict: "halt", reason: "profile_reply_only", rerun: "none" };
  if (facts.audienceEpoch > facts.claimEpoch) return { verdict: "halt", reason: "audience_changed", rerun: "reply_only" };
  const freshness = groupFreshness(facts.freshness);
  if (freshness === "unknown") return { verdict: "halt", reason: "membership_unknown", rerun: "reply_only" };
  if (freshness === "lagging") return { verdict: "halt", reason: "membership_lagging", rerun: "reply_only" };
  return { verdict: "proceed", profile: "full" };
}

/** The profile the platform holds for the invocation after a fence answer: a rerun halt moves it to reply_only, for the parent and every child. */
export function invocationProfileAfterFence(current: GroupProfile, decision: GroupFenceDecision): GroupProfile {
  return decision.verdict === "halt" && decision.rerun === "reply_only" ? "reply_only" : current;
}

// ---- delegated child work ---------------------------------------------------------------------------
// A child or delegated run is the same invocation: it inherits the parent's invocationId, profile and claimEpoch,
// never claims (a claim for the event is event_already_invoked) and asks the fence before each of its own
// authority-bearing effects. A child of a reply_only or tainted invocation is reply_only, and a downgrade halts
// the parent and every child.

export interface GroupRun {
  invocationId: string;
  profile: GroupProfile;
  claimEpoch: number;
  /** null for the invocation's own run. */
  childRunId: string | null;
  /** True once a fence answer halted this run; a halted run starts nothing more. */
  halted: boolean;
}

export function startGroupRun(invocationId: string, profile: GroupProfile, claimEpoch: number): GroupRun {
  return { invocationId, profile, claimEpoch, childRunId: null, halted: false };
}

export function startGroupChildRun(parent: GroupRun, childRunId: string): GroupRun {
  return {
    invocationId: parent.invocationId, claimEpoch: parent.claimEpoch, childRunId,
    profile: parent.halted ? "reply_only" : parent.profile, halted: parent.halted,
  };
}

/** The fence request a run sends: the parent's invocation, plus the child marker for a child. */
export function groupFenceRequest(
  run: GroupRun, scope: { roomId: string; eventId: string; agentUserId: string }, effect: GroupCapability,
): z.infer<typeof GroupFenceRequestSchema> {
  return { invocationId: run.invocationId, ...scope, effect, ...(run.childRunId === null ? {} : { childRunId: run.childRunId }) };
}

/**
 * The one door to an authority-bearing effect, for the invocation's run and for every child alike: a halted run
 * is refused without a call, anything else asks the fence, and a halt stops the run. There is no child shortcut.
 */
export function guardGroupEffect(
  run: GroupRun, scope: { roomId: string; eventId: string; agentUserId: string }, effect: GroupCapability,
  askFence: (request: z.infer<typeof GroupFenceRequestSchema>) => GroupFenceDecision,
): { allowed: boolean; run: GroupRun; decision: GroupFenceDecision | null } {
  if (run.halted) return { allowed: false, run, decision: null };
  const decision = askFence(groupFenceRequest(run, scope, effect));
  if (decision.verdict === "proceed") return { allowed: true, run, decision };
  return { allowed: false, run: { ...run, halted: true, profile: "reply_only" }, decision };
}

/** The request body the platform stores a decision under: kind plus the request's own fields, key-sorted. */
export function groupRequestKey(kind: "claim" | "publish" | "fence", request: Record<string, unknown>): string {
  return `${kind}\0${JSON.stringify(Object.entries(request).sort(([a], [b]) => (a < b ? -1 : 1)))}`;
}

/**
 * The platform's decision store. getOrCreate is ATOMIC insert-if-absent keyed by the request: the first writer
 * wins and a concurrent loser gets the winner's stored decision back. In SQL it is a unique key on the request
 * id with INSERT ... ON CONFLICT DO NOTHING followed by a read of the row.
 */
export interface GroupDecisionStore<T extends object> {
  get(key: string): T | undefined;
  getOrCreate(key: string, candidate: T): T;
}

/** The in-memory reference store: one synchronous step, so the check-and-insert cannot interleave. */
export function createGroupDecisionStore<T extends object>(): GroupDecisionStore<T> {
  const rows = new Map<string, T>();
  return {
    get: (key) => rows.get(key),
    getOrCreate(key, candidate) {
      const winner = rows.get(key);
      if (winner !== undefined) return winner;
      rows.set(key, candidate);
      return candidate;
    },
  };
}

/**
 * Idempotency: an identical retry returns the SAME stored decision, never a recomputed one (a downgrade keeps
 * its `rerun: reply_only`; a claim stays what it was). Every stored decision (claim, fence halt, publish,
 * downgrade) goes through the store's atomic getOrCreate, so two concurrent first requests that both missed and
 * computed different answers (the room changed between their reads) both return the first writer's. Only a
 * fence `proceed` is not stored: each effect is a new question and is always asked afresh.
 */
export function replayGroupDecision<T extends object>(store: GroupDecisionStore<T>, key: string, compute: () => T): T {
  const stored = store.get(key);
  if (stored !== undefined) return stored;
  const candidate = compute();
  if ("verdict" in candidate && candidate.verdict === "proceed") return candidate;
  return store.getOrCreate(key, candidate);
}

/**
 * The one-line "earlier replies stay visible" warning, from Matrix state the client already holds:
 * warn when another person is invited or joined, an owner assistant is in the room, the room is not
 * encrypted and a new member can read earlier events (shared or world_readable history).
 */
export function evaluateGroupDisclosure(facts: GroupDisclosureFacts): GroupDisclosureResult {
  const warn = !facts.encrypted
    && facts.ownerAgentJoined
    && (facts.historyVisibility === "shared" || facts.historyVisibility === "world_readable")
    && countsAsAnotherPerson(facts.added);
  return warn ? { warn: true, copyKey: CLOUD_GROUP_ADD_PERSON_WARNING_COPY_KEY } : { warn: false };
}

// ---- the turn's state machine -----------------------------------------------------------------------

export const CLOUD_GROUP_TURN_TRANSITIONS = [
  ["offered", "ignored", "gate_refused"],
  ["offered", "claimed_full", "claim_full"],
  ["offered", "claimed_reply_only", "claim_reply_only"],
  ["claimed_full", "published_full", "publish_full"],
  ["claimed_full", "claimed_reply_only", "downgrade_rerun"],
  ["claimed_full", "claimed_reply_only", "fence_downgrade"],
  ["claimed_full", "withheld", "withhold"],
  ["claimed_reply_only", "published_reply_only", "publish_reply_only"],
  ["claimed_reply_only", "withheld", "withhold"],
] as const;

export const GroupTurnStepsSchema = z.object({
  steps: z.array(z.object({ from: z.string(), to: z.string(), event: z.string() }).strict()).min(1),
}).strict();

/** True when the steps start at `offered`, chain from each other's end state and use only declared edges. */
export function isLegalGroupTurn(steps: ReadonlyArray<{ from: string; to: string; event: string }>): boolean {
  if (steps.length === 0 || steps[0]?.from !== "offered") return false;
  let previous: string | undefined;
  for (const step of steps) {
    if (previous !== undefined && step.from !== previous) return false;
    if (!CLOUD_GROUP_TURN_TRANSITIONS.some(([from, to, event]) => from === step.from && to === step.to && event === step.event)) return false;
    previous = step.to;
  }
  return true;
}

/**
 * A turn as a trace: every step carries the invocation id, and the rerun after a downgrade keeps it. A
 * second invocation for the same trigger event is a different id and so an illegal trace.
 */
export const GroupTurnTraceSchema = z.object({
  invocationId: uuid, eventId,
  steps: z.array(z.object({ from: z.string(), to: z.string(), event: z.string(), invocationId: uuid }).strict()).min(1).max(8),
}).strict();

export function isLegalGroupTurnTrace(trace: z.infer<typeof GroupTurnTraceSchema>): boolean {
  return trace.steps.every((step) => step.invocationId === trace.invocationId) && isLegalGroupTurn(trace.steps);
}

// ---- billing ---------------------------------------------------------------------------------------------
// The owner pays for the model usage actually consumed, the rule Stop uses (owner decision 2026-10-17,
// "charge for what's used before stop"): the aborted full attempt up to the moment the fence or the publish
// gate halted it, plus the reply-only rerun. Never the same request id twice, whatever the retries.

const billingAttempt = z.object({ requestId, usedMicroProtons: microProtons }).strict();
export const GroupBillingFactsSchema = z.object({
  invocationId: uuid,
  abortedFull: billingAttempt,
  rerun: billingAttempt,
  identicalRetries: z.number().int().min(0).max(16),
}).strict().superRefine((value, context) => {
  if (value.abortedFull.requestId === value.rerun.requestId) {
    context.addIssue({ code: "custom", path: ["rerun", "requestId"], message: "the two attempts are two model requests" });
  }
});
export type GroupBillingFacts = z.infer<typeof GroupBillingFactsSchema>;
export const GroupBillingResultSchema = z.object({ chargedMicroProtons: microProtons }).strict();

export function settleGroupTurn(facts: GroupBillingFacts): z.infer<typeof GroupBillingResultSchema> {
  return { chargedMicroProtons: facts.abortedFull.usedMicroProtons + facts.rerun.usedMicroProtons };
}

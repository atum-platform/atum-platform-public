// atum.cloud-group/1 — a cloud assistant in a group chat (owner decision 2026-10-24, "Full while only
// you"). Contract first: this pack fixes the bodies the platform's claim/publish gate and the
// controller exchange, the capability profile a group turn runs under, the add-a-person warning flag
// and the turn's state machine. It adds no ledger of its own: a gate decision rides the existing
// canonical invocation claim (`invocationId`) and the authority-enforcing Matrix relay of
// atum.agent-home/2.1. Matrix primitives only: m.mentions, m.relates_to / m.in_reply_to,
// m.room.member, m.room.history_visibility, m.room.encryption.
//
// Every scenario message is "verified-reader facts -> expected decision". The ladders below are
// written as schema variants (the checkers' `anyOf`), so BOTH reference checkers refuse a fixture
// whose decision disagrees with the facts at any stage of the ladder. What the generic checkers
// cannot count (how many audience members make a room shared) is executed by the @atum/protocol
// reference functions over the same fixtures.
//
// Review round r1 (Codex BLOCK) added: the audience-epoch fence (a join mid-turn halts every later
// authority-bearing effect, not only the publish), monotonic taint, idempotent replay and billing,
// fail-closed overflow, and the one-invocation-per-trigger-event rule.
//
// Review round r2 (Codex BLOCK) added: fence freshness (the fence compares the room's stream position at fence
// time with the position its membership facts reflect, and halts reply_only when it cannot prove the facts are
// at or after it), delegated child work (a child runs under the parent's invocation and asks the same fence
// before each of its own effects), and atomic idempotency (every stored decision is an insert-if-absent keyed by
// request, the first writer wins).
//
// Review round r3 (owner decision 2026-10-24) added: ONE freshness rule for all three gates. The claim and the publish
// gate now take the same evidence as the fence, `freshness` (the room's stream position at the call and the position the
// membership facts reflect, or a direct authoritative current-state read flagged as such), and decide through the same
// check: freshness not proven makes a claim reply_only, withholds a full run at publish (rerun reply_only) and halts the
// fence. The 5 s membershipReadAt bound stays as an additional limit.
import { arr, bool, constant, enumOf, int, nul, nullable, obj, oneOf, ref, str } from "./lib.mjs";

export const CLOUD_GROUP_CAPABILITIES = [
  "memoryRead", "memoryWrite", "files", "terminal", "code", "web", "browser", "google",
  "devices", "sessionSearch", "ownerChats", "skills", "cron", "mcp", "messaging", "delegation",
];

export const CLOUD_GROUP_PARAMETERS = {
  members_max: 100,
  // The membership a decision used may be at most this old when the platform decides.
  membership_max_age_ms: 5_000,
  // Pilot: no agent-to-agent chains. room-participation's own-agent chain (depth 3) stays a Mac
  // meeting-room feature and is not available to a cloud assistant.
  chain_depth_max: 0,
  add_person_warning_copy_key: "cloudGroup.addPersonWarning",
};
const P = CLOUD_GROUP_PARAMETERS;

const FLAGS_FULL = { shared_room: false, reply_only: false, pet_surface: false };
const FLAGS_REPLY = { shared_room: true, reply_only: true, pet_surface: false };

const NOT_JOIN = ["invite", "leave", "ban", "knock"];
const AGENT_KINDS = ["owner_agent", "app_bot", "other_agent"];
const NON_TEXT = ["edit", "reaction", "redaction", "thread", "file", "notice"];
const IGNORE_REASONS = [
  "event_already_invoked", "encrypted_room", "agent_not_member", "owner_not_member", "sender_unverified",
  "agent_sender", "sender_not_owner", "not_text", "not_addressed",
];
const WITHHOLD_ROOM_REASONS = ["encrypted_room", "agent_not_member", "owner_not_member"];

const STATES = ["offered", "ignored", "claimed_full", "claimed_reply_only", "withheld", "published_full", "published_reply_only"];
const EVENTS = ["gate_refused", "claim_full", "claim_reply_only", "publish_full", "downgrade_rerun", "fence_downgrade", "withhold", "publish_reply_only"];
const MAX_SAFE = 9007199254740991;

const caps = (value) => Object.fromEntries(CLOUD_GROUP_CAPABILITIES.map((name) => [name, value]));

export function buildCloudGroup({ base }) {
  // freshness is the evidence the facts were proven fresh (or not) with: the same object on every gate.
  const ENV = {
    invocationId: ref("uuid"),
    membershipReadAt: ref("timestamp_ms"),
    decidedAt: ref("timestamp_ms"),
    freshness: ref("freshness"),
  };
  // publish also reports the epochs it compared; the fence has no membership read of its own, only the freshness evidence.
  const PUBENV = { ...ENV, claimEpoch: ref("epoch"), audienceEpoch: ref("epoch") };
  const FENCEENV = { invocationId: ref("uuid"), claimEpoch: ref("epoch"), audienceEpoch: ref("epoch"), decidedAt: ref("timestamp_ms") };
  // Freshness evidence, one object for every gate: `projected` carries the room's stream position when the gate was
  // called (observed) and the position the membership facts reflect (facts), null = not known; `authoritative` is a
  // direct current-state read taken at or after the call and carries no position. Projected with both positions known is
  // `proven` when facts >= observed (an invariant) and `lagging` when facts < observed (an invariant).
  const FRESH_ANY = { freshness: ref("freshness") };
  const FRESH_KNOWN = { freshness: ref("freshness_projected_known") };
  const FRESH_PROVEN = { freshness: ref("freshness_proven") };

  // ---- decisions (no envelope) and their wire form (with the envelope) -------------------------
  const claimIgnored = (reason, env = {}) => obj({ admitted: constant(false), silent: constant(true), reason, ...env });
  const claimAdmitted = (profile, addressedBy, env = {}) => obj({
    admitted: constant(true),
    addressedBy,
    profile: constant(profile),
    flags: ref(profile === "full" ? "flags_full" : "flags_reply_only"),
    capabilities: ref(profile === "full" ? "capabilities_full" : "capabilities_reply_only"),
    claimEpoch: ref("epoch"),
    ...env,
  });
  const claimDecision = (env) => oneOf(
    claimIgnored(ref("ignore_reason"), env),
    claimAdmitted("full", ref("addressed_by"), env),
    claimAdmitted("reply_only", ref("addressed_by"), env),
  );

  const publishOkFull = (env = {}) => obj({
    verdict: constant("publish"), profileClaimed: constant("full"), profileUsed: constant("full"),
    profileAtPublish: constant("full"), tainted: constant(false), ...env,
  });
  const publishOkReply = (env = {}) => obj({
    verdict: constant("publish"), profileClaimed: ref("profile"), profileUsed: constant("reply_only"),
    profileAtPublish: ref("profile"), tainted: bool, ...env,
  });
  const withholdDowngraded = (env = {}) => obj({
    verdict: constant("withhold"), reason: constant("profile_downgraded"), rerun: constant("reply_only"),
    profileClaimed: constant("full"), profileUsed: constant("full"), profileAtPublish: ref("profile"), tainted: bool, ...env,
  });
  const withholdExceeds = (env = {}) => obj({
    verdict: constant("withhold"), reason: constant("profile_exceeds_claim"), rerun: constant("none"),
    profileClaimed: constant("reply_only"), profileUsed: constant("full"), profileAtPublish: ref("profile"), tainted: bool, ...env,
  });
  const withholdRoom = (reason, env = {}) => obj({
    verdict: constant("withhold"), reason, rerun: constant("none"),
    profileClaimed: ref("profile"), profileUsed: ref("profile"), tainted: bool, ...env,
  });
  const publishDecision = (env) => oneOf(
    publishOkFull(env), publishOkReply(env), withholdDowngraded(env), withholdExceeds(env),
    withholdRoom(ref("withhold_room_reason"), env),
  );

  // ---- the fence decision ---------------------------------------------------------------------------
  const fenceProceed = (env = {}) => obj({ verdict: constant("proceed"), profile: constant("full"), ...env });
  const fenceChanged = (env = {}) => obj({
    verdict: constant("halt"), reason: constant("audience_changed"), rerun: constant("reply_only"), ...env,
  });
  const fenceLagging = (env = {}) => obj({
    verdict: constant("halt"), reason: constant("membership_lagging"), rerun: constant("reply_only"), ...env,
  });
  const fenceUnknown = (env = {}) => obj({
    verdict: constant("halt"), reason: constant("membership_unknown"), rerun: constant("reply_only"), ...env,
  });
  const fenceReplyOnly = (env = {}) => obj({
    verdict: constant("halt"), reason: constant("profile_reply_only"), rerun: constant("none"), ...env,
  });
  const fenceRoom = (reason, env = {}) => obj({ verdict: constant("halt"), reason, rerun: constant("none"), ...env });
  const fenceDecision = oneOf(
    fenceProceed(), fenceChanged(), fenceLagging(), fenceUnknown(), fenceReplyOnly(), fenceRoom(ref("withhold_room_reason")),
  );
  // Wire form: proceed carries proven freshness; lagging two known positions; unknown at least one null position.
  const fenceDecisionWire = oneOf(
    fenceProceed({ ...FENCEENV, ...FRESH_PROVEN }),
    fenceChanged({ ...FENCEENV, ...FRESH_ANY }),
    fenceLagging({ ...FENCEENV, ...FRESH_KNOWN }),
    fenceUnknown({ ...FENCEENV, freshness: ref("freshness_unknown_observed") }),
    fenceUnknown({ ...FENCEENV, freshness: ref("freshness_unknown_facts") }),
    fenceReplyOnly({ ...FENCEENV, ...FRESH_ANY }),
    fenceRoom(ref("withhold_room_reason"), { ...FENCEENV, ...FRESH_ANY }),
  );

  // ---- facts -------------------------------------------------------------------------------------
  const membersOf = () => arr(ref("audience_member"), { max: P.members_max });
  const CLAIM_FACTS = {
    roomId: ref("room_id"), eventId: ref("event_id"), agentUserId: ref("user_id"),
    encrypted: bool,
    agentMembership: ref("membership"), ownerMembership: ref("membership"),
    senderKind: ref("member_kind"), senderVerified: bool, eventKind: ref("event_kind"),
    mentionsAgent: bool, mentionsOtherOwnAgent: bool, mentionsRoom: bool,
    replyTarget: ref("reply_target"),
    eventAlreadyInvoked: bool,
    members: membersOf(), audienceComplete: bool, audienceEpoch: ref("epoch"),
    ...FRESH_ANY,
  };
  const PUBLISH_FACTS = {
    roomId: ref("room_id"), eventId: ref("event_id"), agentUserId: ref("user_id"),
    encrypted: bool,
    agentMembership: ref("membership"), ownerMembership: ref("membership"),
    profileClaimed: ref("profile"), profileUsed: ref("profile"),
    members: membersOf(), audienceComplete: bool, claimEpoch: ref("epoch"), audienceEpoch: ref("epoch"),
    ...FRESH_ANY,
  };
  const FENCE_FACTS = {
    roomId: ref("room_id"), eventId: ref("event_id"), agentUserId: ref("user_id"),
    encrypted: bool,
    agentMembership: ref("membership"), ownerMembership: ref("membership"),
    effect: ref("capability"), invocationProfile: ref("profile"),
    claimEpoch: ref("epoch"), audienceEpoch: ref("epoch"),
    ...FRESH_ANY,
  };
  const DISCLOSURE_FACTS = {
    roomId: ref("room_id"),
    historyVisibility: ref("history_visibility"),
    encrypted: bool,
    ownerAgentJoined: bool,
    added: ref("audience_member"),
  };

  // ---- the admission ladder: first failing stage wins ---------------------------------------------
  const claimLadder = (factOverrides, expected) => obj({ facts: obj({ ...CLAIM_FACTS, ...factOverrides }), expected });
  const PASS_ROOM = {
    eventAlreadyInvoked: constant(false), encrypted: constant(false),
    agentMembership: constant("join"), ownerMembership: constant("join"),
  };
  const PASS_SENDER = { ...PASS_ROOM, senderVerified: constant(true), senderKind: constant("owner") };
  const PASS_TEXT = { ...PASS_SENDER, eventKind: constant("text") };
  const claimScenario = oneOf(
    claimLadder({ eventAlreadyInvoked: constant(true) }, claimIgnored(constant("event_already_invoked"))),
    claimLadder({ eventAlreadyInvoked: constant(false), encrypted: constant(true) }, claimIgnored(constant("encrypted_room"))),
    claimLadder({ eventAlreadyInvoked: constant(false), encrypted: constant(false), agentMembership: enumOf(NOT_JOIN) }, claimIgnored(constant("agent_not_member"))),
    claimLadder({ ...PASS_ROOM, ownerMembership: enumOf(NOT_JOIN) }, claimIgnored(constant("owner_not_member"))),
    claimLadder({ ...PASS_ROOM, senderVerified: constant(false) }, claimIgnored(constant("sender_unverified"))),
    claimLadder({ ...PASS_ROOM, senderVerified: constant(true), senderKind: enumOf(AGENT_KINDS) }, claimIgnored(constant("agent_sender"))),
    claimLadder({ ...PASS_ROOM, senderVerified: constant(true), senderKind: constant("human") }, claimIgnored(constant("sender_not_owner"))),
    claimLadder({ ...PASS_SENDER, eventKind: enumOf(NON_TEXT) }, claimIgnored(constant("not_text"))),
    claimLadder({ ...PASS_TEXT, mentionsAgent: constant(false), mentionsOtherOwnAgent: constant(true) }, claimIgnored(constant("not_addressed"))),
    claimLadder({
      ...PASS_TEXT, mentionsAgent: constant(false), mentionsOtherOwnAgent: constant(false),
      replyTarget: enumOf(["none", "own_agent", "other_agent", "app_bot", "person"]),
    }, claimIgnored(constant("not_addressed"))),
    claimLadder({ ...PASS_TEXT, mentionsAgent: constant(true), audienceComplete: constant(true), ...FRESH_PROVEN }, oneOf(
      claimAdmitted("full", constant("mention")), claimAdmitted("reply_only", constant("mention")))),
    claimLadder({ ...PASS_TEXT, mentionsAgent: constant(true), audienceComplete: constant(false) },
      claimAdmitted("reply_only", constant("mention"))),
    claimLadder({ ...PASS_TEXT, mentionsAgent: constant(true), freshness: ref("freshness_unknown_observed") },
      claimAdmitted("reply_only", constant("mention"))),
    claimLadder({ ...PASS_TEXT, mentionsAgent: constant(true), freshness: ref("freshness_unknown_facts") },
      claimAdmitted("reply_only", constant("mention"))),
    claimLadder({
      ...PASS_TEXT, mentionsAgent: constant(false), mentionsOtherOwnAgent: constant(false), replyTarget: constant("self"),
      audienceComplete: constant(true), ...FRESH_PROVEN,
    }, oneOf(claimAdmitted("full", constant("reply")), claimAdmitted("reply_only", constant("reply")))),
    claimLadder({
      ...PASS_TEXT, mentionsAgent: constant(false), mentionsOtherOwnAgent: constant(false), replyTarget: constant("self"),
      audienceComplete: constant(false),
    }, claimAdmitted("reply_only", constant("reply"))),
    claimLadder({
      ...PASS_TEXT, mentionsAgent: constant(false), mentionsOtherOwnAgent: constant(false), replyTarget: constant("self"),
      freshness: ref("freshness_unknown_observed"),
    }, claimAdmitted("reply_only", constant("reply"))),
    claimLadder({
      ...PASS_TEXT, mentionsAgent: constant(false), mentionsOtherOwnAgent: constant(false), replyTarget: constant("self"),
      freshness: ref("freshness_unknown_facts"),
    }, claimAdmitted("reply_only", constant("reply"))),
  );

  // ---- the publish ladder --------------------------------------------------------------------------
  const stripEvent = ({ eventAlreadyInvoked: _e, ...rest }) => rest;
  const publishLadder = (factOverrides, expected) => obj({ facts: obj({ ...PUBLISH_FACTS, ...stripEvent(factOverrides) }), expected });
  // childRunId is optional on a fence request and on its facts: the decision is the invocation's, never the child's.
  const fenceLadder = (factOverrides, expected) =>
    obj({ facts: obj({ ...FENCE_FACTS, ...stripEvent(factOverrides) }, { childRunId: ref("request_id") }), expected });
  const fenceScenario = oneOf(
    fenceLadder({ encrypted: constant(true) }, fenceRoom(constant("encrypted_room"))),
    fenceLadder({ encrypted: constant(false), agentMembership: enumOf(NOT_JOIN) }, fenceRoom(constant("agent_not_member"))),
    fenceLadder({ ...PASS_ROOM, ownerMembership: enumOf(NOT_JOIN) }, fenceRoom(constant("owner_not_member"))),
    fenceLadder({ ...PASS_ROOM, invocationProfile: constant("reply_only") }, fenceReplyOnly()),
    fenceLadder({ ...PASS_ROOM, invocationProfile: constant("full"), ...FRESH_KNOWN }, oneOf(fenceProceed(), fenceChanged(), fenceLagging())),
    fenceLadder({ ...PASS_ROOM, invocationProfile: constant("full"), freshness: ref("freshness_authoritative") }, oneOf(fenceProceed(), fenceChanged())),
    fenceLadder({ ...PASS_ROOM, invocationProfile: constant("full"), freshness: ref("freshness_unknown_observed") }, oneOf(fenceChanged(), fenceUnknown())),
    fenceLadder({ ...PASS_ROOM, invocationProfile: constant("full"), freshness: ref("freshness_unknown_facts") }, oneOf(fenceChanged(), fenceUnknown())),
  );
  const publishScenario = oneOf(
    publishLadder({ encrypted: constant(true) }, withholdRoom(constant("encrypted_room"))),
    publishLadder({ encrypted: constant(false), agentMembership: enumOf(NOT_JOIN) }, withholdRoom(constant("agent_not_member"))),
    publishLadder({ ...PASS_ROOM, ownerMembership: enumOf(NOT_JOIN) }, withholdRoom(constant("owner_not_member"))),
    publishLadder({ ...PASS_ROOM, profileClaimed: constant("reply_only"), profileUsed: constant("full") }, withholdExceeds()),
    publishLadder({ ...PASS_ROOM, profileClaimed: constant("full"), profileUsed: constant("full"), audienceComplete: constant(true), ...FRESH_PROVEN },
      oneOf(publishOkFull(), withholdDowngraded())),
    publishLadder({ ...PASS_ROOM, profileClaimed: constant("full"), profileUsed: constant("full"), audienceComplete: constant(false) },
      withholdDowngraded()),
    publishLadder({ ...PASS_ROOM, profileClaimed: constant("full"), profileUsed: constant("full"), freshness: ref("freshness_unknown_observed") },
      withholdDowngraded()),
    publishLadder({ ...PASS_ROOM, profileClaimed: constant("full"), profileUsed: constant("full"), freshness: ref("freshness_unknown_facts") },
      withholdDowngraded()),
    publishLadder({ ...PASS_ROOM, profileUsed: constant("reply_only") }, publishOkReply()),
  );

  // ---- the add-a-person warning ----------------------------------------------------------------------
  const disclosureLadder = (factOverrides, expected) => obj({ facts: obj({ ...DISCLOSURE_FACTS, ...factOverrides }), expected });
  const addedWith = (overrides) => obj({ userId: ref("user_id"), membership: ref("membership"), kind: ref("audience_kind"), ...overrides });
  const WARN = obj({ warn: constant(true), copyKey: constant(P.add_person_warning_copy_key) });
  const NO_WARN = obj({ warn: constant(false) });
  const disclosureScenario = oneOf(
    disclosureLadder({
      encrypted: constant(false), ownerAgentJoined: constant(true),
      historyVisibility: enumOf(["shared", "world_readable"]),
      added: addedWith({ membership: enumOf(["invite", "join"]), kind: enumOf(["human", "other_agent"]) }),
    }, WARN),
    disclosureLadder({ encrypted: constant(true) }, NO_WARN),
    disclosureLadder({ ownerAgentJoined: constant(false) }, NO_WARN),
    disclosureLadder({ historyVisibility: enumOf(["invited", "joined"]) }, NO_WARN),
    disclosureLadder({ added: addedWith({ kind: enumOf(["owner_agent", "app_bot"]) }) }, NO_WARN),
    disclosureLadder({ added: addedWith({ membership: enumOf(["leave", "ban", "knock"]) }) }, NO_WARN),
  );

  const profileResult = oneOf(
    obj({ profile: constant("full"), others: int(0, 0), roomMode: constant("meeting"), audienceComplete: constant(true) }),
    obj({ profile: constant("reply_only"), others: int(1, P.members_max), roomMode: constant("shared"), audienceComplete: constant(true) }),
    obj({ profile: constant("reply_only"), others: int(0, P.members_max), roomMode: constant("shared"), audienceComplete: constant(false) }),
  );
  const billingAttempt = obj({ requestId: ref("request_id"), usedMicroProtons: ref("micro_protons") });
  // first: the stored (first-writer) decision. retry: what a later or concurrent request got back. loserComputed: when
  // present, the request was a concurrent miss that had computed a DIFFERENT decision (the room changed) and lost
  // the insert; it must still get the winner's.
  const replayScenario = oneOf(
    obj({ kind: constant("claim"), request: ref("claim_request"), first: ref("claim_decision_wire"), retry: ref("claim_decision_wire") },
      { loserComputed: ref("claim_decision_wire") }),
    obj({ kind: constant("publish"), request: ref("publish_request"), first: ref("publish_decision_wire"), retry: ref("publish_decision_wire") },
      { loserComputed: ref("publish_decision_wire") }),
    obj({ kind: constant("fence"), request: ref("fence_request"), first: ref("fence_decision_wire"), retry: ref("fence_decision_wire") },
      { loserComputed: ref("fence_decision_wire") }),
  );

  const contract = {
    contract_id: "atum.cloud-group", version: 1, status: "frozen",
    row: "Cloud assistants in group chats (owner decision 2026-10-24: Full while only you)",
    providers: [
      "platform group gate: claim check beside the canonical invocation claim; publish check in the authority-enforcing Matrix relay",
    ],
    consumers: ["cloud controller", "desktop (add-person flow)", "phone (add-person flow)"],
    relates_to: [
      { contract: "atum.room-participation", path: "spec/room-participation/v1", sha256: base("spec/room-participation/v1").digest },
      { contract: "atum.agent-turns", path: "spec/agent-turns/v1.4", sha256: base("spec/agent-turns/v1.4").digest },
      { contract: "atum.agent-home", path: "spec/agent-home/v2.1", sha256: base("spec/agent-home/v2.1").digest },
      { contract: "atum.agent-chats", path: "spec/agent-chats/v1", sha256: base("spec/agent-chats/v1").digest },
    ],
    parameters: { ...P, capabilities: CLOUD_GROUP_CAPABILITIES },
    rules: {
      scope: "a cloud assistant in a multi-party Matrix room; the owner's one-to-one chat with the agent is not governed here",
      audience: "the audience is every room member other than the owner and the answering agent; a member counts as another person when its membership is join or invite and its kind is human or other_agent; owner_agent and app_bot never count; leave, ban and knock never count; an unclassifiable member is human",
      profile: "full when the audience holds no other person, otherwise reply_only; recomputed from live membership at claim and again at publish; never sticky and never a stored setting",
      room_mode: "profile full is room-participation roomMode meeting; reply_only is shared; the profile flags are room-participation profile_flags (full: all false; reply_only: shared_room and reply_only true)",
      conversation: "a conversation never changes profile; full and reply_only turns use the two room-participation conversation keys and are never resumed across",
      silence: "an ignored decision starts nothing: no model call, hold, Proton spend, typing, read receipt, memory write, ledger notice or room message",
      chain: "an agent never answers an agent; chain_depth_max is 0 for a cloud assistant in the pilot",
      audience_epoch: "the platform keeps a monotonic per-room audienceEpoch, bumped on every m.room.member join or invite event of any member other than the owner and the answering agent (the event is the source, read from Synapse; the 5 s reader cache is not); the epoch is read BEFORE the audience at claim and recorded as claimEpoch; the classification of the joiner is not consulted, so a join of the owner's own agent also advances it (fail closed)",
      fence: "before EVERY authority-bearing effect of a full run (any capability: files, terminal, devices, browser, connectors, messaging or sending outside the room, delegation, memory, scheduling, reads of private context) the controller asks group.fence; the platform halts it when the room is no longer usable, or the invocation is already reply_only, or the epoch has advanced since claim, or the membership facts are not proven fresh (the freshness rule); on a halt the controller runs nothing more at full power, discards the full run and reruns reply_only under the same invocationId; effects that completed before the join were made while the owner was alone and are in scope of the owner's decision",
      freshness: "ONE rule on all three gates (claim, publish, fence): the platform reads the room's current stream position (the Synapse room current-state / stream token) when the gate is called and records it as observedStreamPosition; the membership facts the gate decides on carry the position they reflect, factsStreamPosition (null = not known); the facts are proven fresh only when both positions are known and factsStreamPosition is at or after observedStreamPosition (the projector has caught up), or when they come from a direct authoritative current-state read taken at or after the call, flagged as such (freshness.source authoritative, no positions); the evidence travels as the freshness object on the facts and on every response and the controller never supplies it; freshness not proven fails closed everywhere: a claim is admitted reply_only (and still records its claimEpoch), a publish withholds the full run with profile_downgraded and reruns reply_only (a reply_only run still publishes), the fence halts membership_lagging when the positions are known and behind and membership_unknown when a position is unknown, both rerun reply_only and move the invocation to reply_only; freshness never reaches the ignore stages or the room checks, and an advanced epoch is conclusive even from stale facts (the epoch only grows) and is reported as audience_changed first; a monotonic position comparison, no new authority",
      freshness_bound: "the 5 s membershipReadAt bound on the claim and publish responses stays as an additional limit: a decision must be decided within membership_max_age_ms of its read as well as proven fresh against the stream position",      delegation: "a child or delegated run is the same invocation: it inherits the parent's invocationId, profile and claimEpoch, never claims (a claim for the trigger event is event_already_invoked), and MUST call group.fence with the parent's invocationId and its own childRunId before each of its own authority-bearing effects; the decision is the invocation's, so a child effect after a join is refused and a child of a reply_only (or already tainted) invocation is refused; a child of a reply_only invocation is reply_only; a downgrade halts the parent and every child (the invocation is moved to reply_only, so every later fence of any run of it is profile_reply_only, and the controller stops the runs it holds)",
      taint: "an epoch advance observed at any time in the invocation permanently downgrades it: a full run never publishes once tainted, even when the person has left again; a taint is never cleared and a turn is never upgraded",
      overflow: "an audience of more than members_max entries, a truncated or paginated read, a failed read or an unknown state is audienceComplete false and the profile is reply_only; the reader reports at most members_max entries",
      idempotency: "an identical retry of a claim, publish or fence request returns the SAME stored decision (a downgrade keeps its rerun: reply_only), never a recomputed one; a fence proceed is never stored because each effect is a new question; the rerun uses the SAME invocationId and a second invocation for the same trigger event is refused (event_already_invoked)",
      atomic_idempotency: "every stored decision (claim, fence halt, publish, downgrade) is an atomic insert-if-absent keyed by the request: the first writer wins and a concurrent loser, which missed the lookup and computed a different decision because the room changed in between, returns the winner's stored decision; the platform implements it as a unique key on the request id with INSERT ... ON CONFLICT DO NOTHING followed by a read of the row, never a lookup-then-write; a child's fence request carries its childRunId and so is its own request",
      billing: "the owner pays for the model usage actually consumed: the aborted full attempt up to the moment it was halted plus the reply_only rerun, the same rule as Stop (owner decision 2026-10-17); one charge per model request id, never twice however often a request is retried",
      encrypted: "an encrypted room is refused and stays refused (agent-chats/1 is metadata-only for encrypted rooms); an owner-only end-to-end encrypted assistant room needs a successor contract",
      presentation: "a group turn publishes the final answer only; agent-turns 1.4 progress and interim lines are owner-private chat only and never appear in a group",
    },
    types: {
      uuid: ref_uuid(),
      timestamp_ms: int(0, MAX_SAFE),
      epoch: int(0, MAX_SAFE),
      stream_position: int(0, MAX_SAFE),
      micro_protons: int(0, MAX_SAFE),
      request_id: str(1, 128, "[A-Za-z0-9._:-]+"),
      capability: enumOf(CLOUD_GROUP_CAPABILITIES),
      turn_state: enumOf(STATES),
      turn_event: enumOf(EVENTS),
      room_id: str(2, 1024, "![!-~]+"),
      event_id: str(2, 1024, "[$][!-~]+"),
      user_id: str(3, 1024, "@[!-~]+:[!-~]+"),
      member_kind: enumOf(["owner", "owner_agent", "app_bot", "other_agent", "human"]),
      audience_kind: enumOf(["owner_agent", "app_bot", "other_agent", "human"]),
      membership: enumOf(["join", "invite", "leave", "ban", "knock"]),
      audience_member: obj({ userId: ref("user_id"), membership: ref("membership"), kind: ref("audience_kind") }),
      profile: enumOf(["full", "reply_only"]),
      room_mode: enumOf(["meeting", "shared"]),
      event_kind: enumOf(["text", "edit", "reaction", "redaction", "thread", "file", "notice"]),
      reply_target: enumOf(["none", "self", "own_agent", "other_agent", "app_bot", "person"]),
      history_visibility: enumOf(["shared", "invited", "joined", "world_readable"]),
      ignore_reason: enumOf(IGNORE_REASONS),
      withhold_room_reason: enumOf(WITHHOLD_ROOM_REASONS),
      addressed_by: enumOf(["mention", "reply"]),
      flags_full: constant(FLAGS_FULL),
      flags_reply_only: constant(FLAGS_REPLY),
      // full: whatever the agent's usual policy grants; each switch is the agent's own, never widened here.
      capabilities_full: obj(Object.fromEntries(CLOUD_GROUP_CAPABILITIES.map((name) => [name, bool]))),
      // reply_only: every switch is off, no exception.
      capabilities_reply_only: obj(Object.fromEntries(CLOUD_GROUP_CAPABILITIES.map((name) => [name, constant(false)]))),
      // The membership-freshness evidence (review r3), the same object on every gate. proven = a direct authoritative read,
      // or two known positions with facts >= observed (invariant); lagging = two known positions with facts < observed
      // (invariant); unknown = at least one position null.
      freshness_authoritative: obj({ source: constant("authoritative") }),
      freshness_projected: obj({ source: constant("projected"), observedStreamPosition: nullable(ref("stream_position")), factsStreamPosition: nullable(ref("stream_position")) }),
      freshness_projected_known: obj({ source: constant("projected"), observedStreamPosition: ref("stream_position"), factsStreamPosition: ref("stream_position") }),
      freshness_unknown_observed: obj({ source: constant("projected"), observedStreamPosition: nul, factsStreamPosition: nullable(ref("stream_position")) }),
      freshness_unknown_facts: obj({ source: constant("projected"), observedStreamPosition: ref("stream_position"), factsStreamPosition: nul }),
      freshness: oneOf(ref("freshness_authoritative"), ref("freshness_projected")),
      freshness_proven: oneOf(ref("freshness_authoritative"), ref("freshness_projected_known")),
      claim_decision: claimDecision({}),
      claim_decision_wire: claimDecision(ENV),
      publish_decision_wire: publishDecision(PUBENV),
      fence_decision_wire: fenceDecisionWire,
      claim_request: obj({ invocationId: ref("uuid"), roomId: ref("room_id"), eventId: ref("event_id"), agentUserId: ref("user_id") }),
      publish_request: obj({ invocationId: ref("uuid"), roomId: ref("room_id"), eventId: ref("event_id"),
        agentUserId: ref("user_id"), profileUsed: ref("profile") }),
      // childRunId marks a delegated child: its invocationId is the PARENT's.
      fence_request: obj({ invocationId: ref("uuid"), roomId: ref("room_id"), eventId: ref("event_id"),
        agentUserId: ref("user_id"), effect: ref("capability") }, { childRunId: ref("request_id") }),
    },
    directions: {
      controller_to_platform: {
        description: "The cloud controller asks the platform gate. The owner, the sender, the audience and the profile are derived by the platform from the room; the controller states only which invocation, room, event and agent, and which profile its run used.",
        forbidden_fields: [
          "owner", "ownerUserId", "ownerPrincipal", "principal", "subject", "profile", "profileClaimed",
          "profileAtPublish", "capabilities", "flags", "members", "senderKind", "senderVerified", "sender",
          "admitted", "verdict", "reason", "membershipReadAt", "decidedAt", "claimEpoch", "audienceEpoch", "tainted",
          "audienceComplete", "eventAlreadyInvoked", "invocationProfile", "freshness", "authoritativeRead", "observedStreamPosition", "factsStreamPosition", "*token*",
        ],
      },
      platform_to_controller: {
        description: "The gate decision. It never names another member, so the controller cannot learn who is in the room.",
        forbidden_fields: ["accessToken", "deviceId", "ownerPrincipal", "members", "userIds", "*token*"],
      },
      conformance: {
        description: "Verified-reader facts and the decision they must produce; synthetic, never wire or storage.",
        forbidden_fields: ["accessToken", "deviceId", "ownerPrincipal", "*token*"],
      },
    },
    messages: {
      "group.claim.request": { direction: "controller_to_platform", schema: ref("claim_request") },
      "group.claim.response": { direction: "platform_to_controller", schema: ref("claim_decision_wire") },
      "group.publish.request": { direction: "controller_to_platform", schema: ref("publish_request") },
      "group.publish.response": { direction: "platform_to_controller", schema: ref("publish_decision_wire") },
      "group.fence.request": { direction: "controller_to_platform", schema: ref("fence_request") },
      "group.fence.response": { direction: "platform_to_controller", schema: ref("fence_decision_wire") },
      "group.profile.scenario": { direction: "conformance",
        schema: obj({ facts: obj({ roomId: ref("room_id"), members: membersOf(), audienceComplete: bool }), expected: profileResult }) },
      "group.claim.scenario": { direction: "conformance", schema: claimScenario },
      "group.publish.scenario": { direction: "conformance", schema: publishScenario },
      "group.disclosure.scenario": { direction: "conformance", schema: disclosureScenario },
      "group.fence.scenario": { direction: "conformance", schema: fenceScenario },
      "group.replay.scenario": { direction: "conformance", schema: replayScenario },
      "group.turn.trace": { direction: "conformance",
        schema: obj({ invocationId: ref("uuid"), eventId: ref("event_id"),
          steps: arr(obj({ from: ref("turn_state"), to: ref("turn_state"), event: ref("turn_event"), invocationId: ref("uuid") }), { min: 1, max: 8 }) }) },
      "group.billing.scenario": { direction: "conformance",
        schema: obj({
          facts: obj({ invocationId: ref("uuid"), abortedFull: billingAttempt, rerun: billingAttempt, identicalRetries: int(0, 16) }),
          expected: obj({ chargedMicroProtons: ref("micro_protons") }),
        }) },
    },
    invariants: [
      { id: "claim-read-not-after-decision", message: "group.claim.response", op: "le", left: "membershipReadAt", right: ["decidedAt"], offset: 0 },
      { id: "claim-read-fresh", message: "group.claim.response", op: "le", left: "decidedAt", right: ["membershipReadAt"], offset: P.membership_max_age_ms },
      { id: "publish-read-not-after-decision", message: "group.publish.response", op: "le", left: "membershipReadAt", right: ["decidedAt"], offset: 0 },
      { id: "publish-read-fresh", message: "group.publish.response", op: "le", left: "decidedAt", right: ["membershipReadAt"], offset: P.membership_max_age_ms },
      { id: "claim-epoch-recorded", message: "group.claim.scenario", op: "same", left: "facts.audienceEpoch", right: "expected.claimEpoch", when: { path: "expected.admitted", equals: true } },
      { id: "profile-audience-complete-echoed", message: "group.profile.scenario", op: "same", left: "facts.audienceComplete", right: "expected.audienceComplete", required: true },
      { id: "publish-response-epoch-monotonic", message: "group.publish.response", op: "le", left: "claimEpoch", right: ["audienceEpoch"], offset: 0 },
      { id: "publish-response-untainted-same-epoch", message: "group.publish.response", op: "eq", left: "audienceEpoch", right: ["claimEpoch"], offset: 0, when: { path: "tainted", equals: false } },
      { id: "publish-response-tainted-advanced-epoch", message: "group.publish.response", op: "le", left: "claimEpoch", right: ["audienceEpoch"], offset: -1, when: { path: "tainted", equals: true } },
      { id: "publish-scenario-epoch-monotonic", message: "group.publish.scenario", op: "le", left: "facts.claimEpoch", right: ["facts.audienceEpoch"], offset: 0 },
      { id: "publish-scenario-untainted-same-epoch", message: "group.publish.scenario", op: "eq", left: "facts.audienceEpoch", right: ["facts.claimEpoch"], offset: 0, when: { path: "expected.tainted", equals: false } },
      { id: "publish-scenario-tainted-advanced-epoch", message: "group.publish.scenario", op: "le", left: "facts.claimEpoch", right: ["facts.audienceEpoch"], offset: -1, when: { path: "expected.tainted", equals: true } },
      { id: "fence-response-epoch-monotonic", message: "group.fence.response", op: "le", left: "claimEpoch", right: ["audienceEpoch"], offset: 0 },
      { id: "fence-response-proceed-same-epoch", message: "group.fence.response", op: "eq", left: "audienceEpoch", right: ["claimEpoch"], offset: 0, when: { path: "verdict", equals: "proceed" } },
      { id: "fence-response-halt-advanced-epoch", message: "group.fence.response", op: "le", left: "claimEpoch", right: ["audienceEpoch"], offset: -1, when: { path: "reason", equals: "audience_changed" } },
      { id: "fence-scenario-epoch-monotonic", message: "group.fence.scenario", op: "le", left: "facts.claimEpoch", right: ["facts.audienceEpoch"], offset: 0 },
      { id: "fence-scenario-proceed-same-epoch", message: "group.fence.scenario", op: "eq", left: "facts.audienceEpoch", right: ["facts.claimEpoch"], offset: 0, when: { path: "expected.verdict", equals: "proceed" } },
      { id: "fence-scenario-halt-advanced-epoch", message: "group.fence.scenario", op: "le", left: "facts.claimEpoch", right: ["facts.audienceEpoch"], offset: -1, when: { path: "expected.reason", equals: "audience_changed" } },
      { id: "fence-response-proceed-fresh", message: "group.fence.response", op: "le", left: "freshness.observedStreamPosition", right: ["freshness.factsStreamPosition"], offset: 0, when: { path: "verdict", equals: "proceed" } },
      { id: "fence-response-lagging-behind", message: "group.fence.response", op: "le", left: "freshness.factsStreamPosition", right: ["freshness.observedStreamPosition"], offset: -1, when: { path: "reason", equals: "membership_lagging" } },
      { id: "fence-response-lagging-same-epoch", message: "group.fence.response", op: "eq", left: "audienceEpoch", right: ["claimEpoch"], offset: 0, when: { path: "reason", equals: "membership_lagging" } },
      { id: "fence-response-unknown-same-epoch", message: "group.fence.response", op: "eq", left: "audienceEpoch", right: ["claimEpoch"], offset: 0, when: { path: "reason", equals: "membership_unknown" } },
      { id: "fence-scenario-proceed-fresh", message: "group.fence.scenario", op: "le", left: "facts.freshness.observedStreamPosition", right: ["facts.freshness.factsStreamPosition"], offset: 0, when: { path: "expected.verdict", equals: "proceed" } },
      { id: "fence-scenario-lagging-behind", message: "group.fence.scenario", op: "le", left: "facts.freshness.factsStreamPosition", right: ["facts.freshness.observedStreamPosition"], offset: -1, when: { path: "expected.reason", equals: "membership_lagging" } },
      { id: "fence-scenario-lagging-same-epoch", message: "group.fence.scenario", op: "eq", left: "facts.audienceEpoch", right: ["facts.claimEpoch"], offset: 0, when: { path: "expected.reason", equals: "membership_lagging" } },
      { id: "fence-scenario-unknown-same-epoch", message: "group.fence.scenario", op: "eq", left: "facts.audienceEpoch", right: ["facts.claimEpoch"], offset: 0, when: { path: "expected.reason", equals: "membership_unknown" } },
      // One freshness rule for every gate (review r3): a full claim, and any publish that states the live audience is full,
      // needs facts proven fresh. An authoritative read carries no positions, so the comparison does not apply to it.
      { id: "claim-response-full-fresh", message: "group.claim.response", op: "le", left: "freshness.observedStreamPosition", right: ["freshness.factsStreamPosition"], offset: 0, when: { path: "profile", equals: "full" } },
      { id: "claim-scenario-full-fresh", message: "group.claim.scenario", op: "le", left: "facts.freshness.observedStreamPosition", right: ["facts.freshness.factsStreamPosition"], offset: 0, when: { path: "expected.profile", equals: "full" } },
      { id: "publish-response-full-audience-fresh", message: "group.publish.response", op: "le", left: "freshness.observedStreamPosition", right: ["freshness.factsStreamPosition"], offset: 0, when: { path: "profileAtPublish", equals: "full" } },
      { id: "publish-scenario-full-audience-fresh", message: "group.publish.scenario", op: "le", left: "facts.freshness.observedStreamPosition", right: ["facts.freshness.factsStreamPosition"], offset: 0, when: { path: "expected.profileAtPublish", equals: "full" } },
      { id: "replay-returns-stored-decision", message: "group.replay.scenario", op: "same", left: "first", right: "retry", required: true },
      { id: "trace-one-invocation", message: "group.turn.trace", op: "all_same", left: "steps", element: "invocationId", right: "invocationId" },
      { id: "billing-charges-used", message: "group.billing.scenario", op: "eq", left: "expected.chargedMicroProtons", right: ["facts.abortedFull.usedMicroProtons", "facts.rerun.usedMicroProtons"], offset: 0, required: true },
      { id: "billing-two-requests", message: "group.billing.scenario", op: "not_same", left: "facts.abortedFull.requestId", right: "facts.rerun.requestId", required: true },
      { id: "publish-echoes-claimed-profile", message: "group.publish.scenario", op: "same", left: "facts.profileClaimed", right: "expected.profileClaimed", required: true },
      { id: "publish-echoes-used-profile", message: "group.publish.scenario", op: "same", left: "facts.profileUsed", right: "expected.profileUsed", required: true },
    ],
    state_machines: {
      group_turn: {
        states: ["offered", "ignored", "claimed_full", "claimed_reply_only", "withheld", "published_full", "published_reply_only"],
        initial: ["offered"],
        terminal: ["ignored", "withheld", "published_full", "published_reply_only"],
        transitions: [
          ["offered", "ignored", "gate_refused"],
          ["offered", "claimed_full", "claim_full"],
          ["offered", "claimed_reply_only", "claim_reply_only"],
          ["claimed_full", "published_full", "publish_full"],
          ["claimed_full", "claimed_reply_only", "downgrade_rerun"],
          ["claimed_full", "claimed_reply_only", "fence_downgrade"],
          ["claimed_full", "withheld", "withhold"],
          ["claimed_reply_only", "published_reply_only", "publish_reply_only"],
          ["claimed_reply_only", "withheld", "withhold"],
        ],
      },
    },
    require_reject_per_invariant: true,
    require_illegal_transition_per_machine: true,
  };

  // ---------------------------------------------------------------------------------------------------
  // fixtures
  // ---------------------------------------------------------------------------------------------------
  const fixtures = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fixtures[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const sequence = (file, steps, expect = "accept") => {
    fixtures[`fixtures/${file}`] = { machine: "group_turn", value: { steps }, expect, ...(expect === "reject" ? { violation: "transition" } : {}) };
  };

  const ROOM = "!Gq7Lm0wXzRbT2c:atumplatform.com";
  const EVENT = "$ev1AbCdEfGhIjKl";
  const AGENT = "@atum-main-8c1e:atumplatform.com";
  const INVOCATION = "6f1d0a52-9a3c-4b7e-8d21-0c4e5f7a9b13";
  const T = 1_792_000_000_000;
  const CLAIM_EPOCH = 7;
  const JOINED_EPOCH = 8;
  const own2 = { userId: "@atum-second-4b2d:atumplatform.com", membership: "join", kind: "owner_agent" };
  const bot = { userId: "@moon:atumplatform.com", membership: "join", kind: "app_bot" };
  const linh = { userId: "@linh:atumplatform.com", membership: "join", kind: "human" };
  const phat = { userId: "@phat:atumplatform.com", membership: "invite", kind: "human" };
  const theirAgent = { userId: "@atum-9d1c-linh:atumplatform.com", membership: "join", kind: "other_agent" };
  const withMembership = (member, membership) => ({ ...member, membership });

  // POS: the room's stream position when the gate was called; the facts reflect the same position unless a case says otherwise.
  const POS = 5_000;
  const projected = (observedStreamPosition, factsStreamPosition) => ({ source: "projected", observedStreamPosition, factsStreamPosition });
  const PROVEN = projected(POS, POS);
  const AUTHORITATIVE = { source: "authoritative" };
  const LAGGING = projected(POS, POS - 1);
  const UNKNOWN_OBSERVED = projected(null, POS);
  const UNKNOWN_FACTS = projected(POS, null);

  // wire
  const ENVELOPE = { invocationId: INVOCATION, membershipReadAt: T, decidedAt: T + 40, freshness: PROVEN };
  const ignored = (reason) => ({ admitted: false, silent: true, reason });
  const admitFull = (addressedBy, capabilities = caps(true), claimEpoch = CLAIM_EPOCH) =>
    ({ admitted: true, addressedBy, profile: "full", flags: FLAGS_FULL, capabilities, claimEpoch });
  const admitReply = (addressedBy, claimEpoch = CLAIM_EPOCH) =>
    ({ admitted: true, addressedBy, profile: "reply_only", flags: FLAGS_REPLY, capabilities: caps(false), claimEpoch });

  add("claim.request.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT });
  add("claim.request.owner-named.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, ownerUserId: "@minh:atumplatform.com" }, "reject", "forbidden_field");
  add("claim.request.profile-supplied.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, profile: "full" }, "reject", "forbidden_field");
  add("claim.request.members-supplied.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, members: [] }, "reject", "forbidden_field");
  add("claim.request.sender-supplied.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, senderKind: "owner" }, "reject", "forbidden_field");
  add("claim.request.token.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, accessToken: "syt_secret" }, "reject", "forbidden_field");
  add("claim.request.freshness-supplied.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, freshness: AUTHORITATIVE }, "reject", "forbidden_field");
  add("claim.request.authoritative-read-supplied.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, authoritativeRead: true }, "reject", "forbidden_field");
  add("claim.request.no-invocation.json", "group.claim.request", { roomId: ROOM, eventId: EVENT, agentUserId: AGENT }, "reject", "missing");
  add("claim.request.bad-event.json", "group.claim.request", { invocationId: INVOCATION, roomId: ROOM, eventId: "not-an-event", agentUserId: AGENT }, "reject", "pattern");

  for (const reason of IGNORE_REASONS) {
    add(`claim.response.ignored-${reason.replaceAll("_", "-")}.json`, "group.claim.response", { ...ignored(reason), ...ENVELOPE });
  }
  add("claim.response.full-mention.json", "group.claim.response", { ...admitFull("mention"), ...ENVELOPE });
  add("claim.response.full-reply.json", "group.claim.response", { ...admitFull("reply", { ...caps(true), google: false, devices: false }), ...ENVELOPE });
  add("claim.response.reply-only-mention.json", "group.claim.response", { ...admitReply("mention"), ...ENVELOPE });
  add("claim.response.reply-only-reply.json", "group.claim.response", { ...admitReply("reply"), ...ENVELOPE });
  add("claim.response.ignored-not-silent.json", "group.claim.response", { admitted: false, silent: false, reason: "not_addressed", ...ENVELOPE }, "reject", "variant");
  add("claim.response.ignored-no-silent.json", "group.claim.response", { admitted: false, reason: "not_addressed", ...ENVELOPE }, "reject", "variant");
  add("claim.response.ignored-unknown-reason.json", "group.claim.response", { ...ignored("rude"), ...ENVELOPE }, "reject", "variant");
  add("claim.response.reply-only-google.json", "group.claim.response", { ...admitReply("mention"), capabilities: { ...caps(false), google: true }, ...ENVELOPE }, "reject", "variant");
  add("claim.response.reply-only-memory.json", "group.claim.response", { ...admitReply("mention"), capabilities: { ...caps(false), memoryRead: true }, ...ENVELOPE }, "reject", "variant");
  add("claim.response.reply-only-devices.json", "group.claim.response", { ...admitReply("reply"), capabilities: { ...caps(false), devices: true }, ...ENVELOPE }, "reject", "variant");
  add("claim.response.reply-only-owner-chats.json", "group.claim.response", { ...admitReply("reply"), capabilities: { ...caps(false), ownerChats: true }, ...ENVELOPE }, "reject", "variant");
  add("claim.response.reply-only-session-search.json", "group.claim.response", { ...admitReply("reply"), capabilities: { ...caps(false), sessionSearch: true }, ...ENVELOPE }, "reject", "variant");
  add("claim.response.reply-only-full-flags.json", "group.claim.response", { ...admitReply("reply"), flags: FLAGS_FULL, ...ENVELOPE }, "reject", "variant");
  add("claim.response.full-shared-flags.json", "group.claim.response", { ...admitFull("reply"), flags: FLAGS_REPLY, ...ENVELOPE }, "reject", "variant");
  add("claim.response.capability-missing.json", "group.claim.response", { ...admitFull("mention", Object.fromEntries(CLOUD_GROUP_CAPABILITIES.slice(1).map((name) => [name, true]))), ...ENVELOPE }, "reject", "variant");
  add("claim.response.addressed-by-room.json", "group.claim.response", { ...admitFull("room"), ...ENVELOPE }, "reject", "variant");
  add("claim.response.members-leaked.json", "group.claim.response", { ...admitReply("mention"), members: [linh], ...ENVELOPE }, "reject", "forbidden_field");
  add("claim.response.read-after-decision.json", "group.claim.response", { ...admitFull("mention"), ...ENVELOPE, membershipReadAt: T + 41 }, "reject", "invariant");
  add("claim.response.read-stale.json", "group.claim.response", { ...admitFull("mention"), ...ENVELOPE, decidedAt: T + P.membership_max_age_ms + 1 }, "reject", "invariant");
  add("claim.response.no-claim-epoch.json", "group.claim.response", { ...(({ claimEpoch: _c, ...rest }) => rest)(admitFull("mention")), ...ENVELOPE }, "reject", "variant");
  add("claim.response.epoch-negative.json", "group.claim.response", { ...admitFull("mention", caps(true), -1), ...ENVELOPE }, "reject", "variant");
  add("claim.response.read-at-limit.json", "group.claim.response", { ...admitFull("mention"), ...ENVELOPE, decidedAt: T + P.membership_max_age_ms });
  // one freshness rule on every gate (review r3): a full claim carries proven freshness; reply_only and ignored carry whatever was seen
  add("claim.response.full-authoritative.json", "group.claim.response", { ...admitFull("mention"), ...ENVELOPE, freshness: AUTHORITATIVE });
  add("claim.response.full-facts-ahead.json", "group.claim.response", { ...admitFull("mention"), ...ENVELOPE, freshness: projected(POS, POS + 60) });
  add("claim.response.reply-only-lagging.json", "group.claim.response", { ...admitReply("mention"), ...ENVELOPE, freshness: LAGGING });
  add("claim.response.reply-only-unknown-observed.json", "group.claim.response", { ...admitReply("mention"), ...ENVELOPE, freshness: UNKNOWN_OBSERVED });
  add("claim.response.reply-only-unknown-facts.json", "group.claim.response", { ...admitReply("reply"), ...ENVELOPE, freshness: UNKNOWN_FACTS });
  add("claim.response.ignored-lagging.json", "group.claim.response", { ...ignored("not_addressed"), ...ENVELOPE, freshness: LAGGING });
  add("claim.response.full-lagging.json", "group.claim.response", { ...admitFull("mention"), ...ENVELOPE, freshness: LAGGING }, "reject", "invariant");
  add("claim.response.full-unknown-observed.json", "group.claim.response", { ...admitFull("mention"), ...ENVELOPE, freshness: UNKNOWN_OBSERVED }, "reject", "invariant");
  add("claim.response.full-unknown-facts.json", "group.claim.response", { ...admitFull("reply"), ...ENVELOPE, freshness: UNKNOWN_FACTS }, "reject", "invariant");
  add("claim.response.no-freshness.json", "group.claim.response", (({ freshness: _f, ...rest }) => rest)({ ...admitReply("mention"), ...ENVELOPE }), "reject", "variant");
  add("claim.response.freshness-both-sources.json", "group.claim.response", { ...admitReply("mention"), ...ENVELOPE, freshness: { ...AUTHORITATIVE, observedStreamPosition: POS, factsStreamPosition: POS } }, "reject", "variant");
  add("claim.response.freshness-negative-position.json", "group.claim.response", { ...admitReply("mention"), ...ENVELOPE, freshness: projected(POS, -1) }, "reject", "variant");
  add("claim.response.freshness-unknown-source.json", "group.claim.response", { ...admitReply("mention"), ...ENVELOPE, freshness: { source: "cache", observedStreamPosition: POS, factsStreamPosition: POS } }, "reject", "variant");

  add("publish.request.full.json", "group.publish.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, profileUsed: "full" });
  add("publish.request.reply-only.json", "group.publish.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, profileUsed: "reply_only" });
  add("publish.request.profile-supplied.json", "group.publish.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, profileUsed: "full", profile: "full" }, "reject", "forbidden_field");
  add("publish.request.verdict-supplied.json", "group.publish.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, profileUsed: "full", verdict: "publish" }, "reject", "forbidden_field");
  add("publish.request.owner-named.json", "group.publish.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, profileUsed: "full", ownerPrincipal: "x" }, "reject", "forbidden_field");
  add("publish.request.freshness-supplied.json", "group.publish.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, profileUsed: "full", freshness: AUTHORITATIVE }, "reject", "forbidden_field");
  add("publish.request.unknown-profile.json", "group.publish.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, profileUsed: "admin" }, "reject", "enum");
  add("publish.request.no-profile-used.json", "group.publish.request", { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT }, "reject", "missing");

  // publish responses report the two epochs they compared; tainted is exactly "audienceEpoch > claimEpoch".
  const same7 = { ...ENVELOPE, claimEpoch: CLAIM_EPOCH, audienceEpoch: CLAIM_EPOCH };
  const joined8 = { ...ENVELOPE, claimEpoch: CLAIM_EPOCH, audienceEpoch: JOINED_EPOCH };
  add("publish.response.publish-full.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7 });
  add("publish.response.publish-reply-only.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "reply_only", profileUsed: "reply_only", profileAtPublish: "reply_only", tainted: true, ...joined8 });
  add("publish.response.publish-reply-only-after-leave.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "reply_only", profileUsed: "reply_only", profileAtPublish: "full", tainted: true, ...joined8 });
  add("publish.response.withhold-downgraded.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: true, ...joined8 });
  add("publish.response.withhold-downgraded-joined-and-left.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: true, ...joined8 });
  add("publish.response.withhold-downgraded-audience-unknown.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: false, ...same7 });
  add("publish.response.withhold-exceeds-claim.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_exceeds_claim", rerun: "none", profileClaimed: "reply_only", profileUsed: "full", profileAtPublish: "reply_only", tainted: true, ...joined8 });
  for (const reason of WITHHOLD_ROOM_REASONS) {
    add(`publish.response.withhold-${reason.replaceAll("_", "-")}.json`, "group.publish.response",
      { verdict: "withhold", reason, rerun: "none", profileClaimed: "full", profileUsed: "full", tainted: false, ...same7 });
  }
  // one freshness rule on every gate (review r3): a publish that states the live audience is full carries proven freshness
  add("publish.response.publish-full-authoritative.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7, freshness: AUTHORITATIVE });
  add("publish.response.withhold-downgraded-lagging.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: false, ...same7, freshness: LAGGING });
  add("publish.response.withhold-downgraded-unknown-observed.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: false, ...same7, freshness: UNKNOWN_OBSERVED });
  add("publish.response.withhold-downgraded-unknown-facts.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: false, ...same7, freshness: UNKNOWN_FACTS });
  add("publish.response.publish-reply-only-lagging.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "reply_only", profileUsed: "reply_only", profileAtPublish: "reply_only", tainted: false, ...same7, freshness: LAGGING });
  add("publish.response.publish-full-lagging.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7, freshness: LAGGING }, "reject", "invariant");
  add("publish.response.publish-full-unknown-observed.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7, freshness: UNKNOWN_OBSERVED }, "reject", "invariant");
  add("publish.response.publish-full-unknown-facts.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7, freshness: UNKNOWN_FACTS }, "reject", "invariant");
  add("publish.response.withhold-downgraded-lagging-states-full.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7, freshness: LAGGING }, "reject", "invariant");
  add("publish.response.no-freshness.json", "group.publish.response",
    (({ freshness: _f, ...rest }) => rest)({ verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7 }), "reject", "variant");
  add("publish.response.full-after-join.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: false, ...same7 }, "reject", "variant");
  add("publish.response.full-published-when-tainted.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: true, ...joined8 }, "reject", "variant");
  add("publish.response.full-published-tainted-flag-false.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...joined8 }, "reject", "invariant");
  add("publish.response.tainted-flag-true-same-epoch.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: true, ...same7 }, "reject", "invariant");
  add("publish.response.epoch-went-backwards.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: false, ...ENVELOPE, claimEpoch: JOINED_EPOCH, audienceEpoch: CLAIM_EPOCH }, "reject", "invariant");
  add("publish.response.no-tainted.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", ...same7 }, "reject", "variant");
  add("publish.response.exceeds-claim-published.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "reply_only", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7 }, "reject", "variant");
  add("publish.response.downgraded-no-rerun.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "none", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: true, ...joined8 }, "reject", "variant");
  add("publish.response.downgraded-reply-only-used.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "reply_only", profileAtPublish: "reply_only", tainted: true, ...joined8 }, "reject", "variant");
  add("publish.response.exceeds-rerun.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_exceeds_claim", rerun: "reply_only", profileClaimed: "reply_only", profileUsed: "full", profileAtPublish: "reply_only", tainted: true, ...joined8 }, "reject", "variant");
  add("publish.response.encrypted-rerun.json", "group.publish.response",
    { verdict: "withhold", reason: "encrypted_room", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", tainted: false, ...same7 }, "reject", "variant");
  add("publish.response.unknown-reason.json", "group.publish.response",
    { verdict: "withhold", reason: "later", rerun: "none", profileClaimed: "full", profileUsed: "full", tainted: false, ...same7 }, "reject", "variant");
  add("publish.response.members-leaked.json", "group.publish.response",
    { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: true, members: [linh], ...joined8 }, "reject", "forbidden_field");
  add("publish.response.read-after-decision.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7, membershipReadAt: T + 41 }, "reject", "invariant");
  add("publish.response.read-stale.json", "group.publish.response",
    { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7, decidedAt: T + P.membership_max_age_ms + 1 }, "reject", "invariant");

  // ---- fence wire (asked before EVERY authority-bearing effect of a full run) --------------------------
  const fenceReq = (effect) => ({ invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT, effect });
  const fenceEnv = (audienceEpoch, observedStreamPosition = POS, factsStreamPosition = POS) =>
    ({ invocationId: INVOCATION, claimEpoch: CLAIM_EPOCH, audienceEpoch, decidedAt: T + 40, freshness: projected(observedStreamPosition, factsStreamPosition) });
  const fenceEnvAuthoritative = (audienceEpoch) =>
    ({ invocationId: INVOCATION, claimEpoch: CLAIM_EPOCH, audienceEpoch, decidedAt: T + 40, freshness: AUTHORITATIVE });
  for (const effect of CLOUD_GROUP_CAPABILITIES) add(`fence.request.${effect}.json`, "group.fence.request", fenceReq(effect));
  add("fence.request.unknown-effect.json", "group.fence.request", fenceReq("root"), "reject", "enum");
  add("fence.request.no-effect.json", "group.fence.request", (({ effect: _e, ...rest }) => rest)(fenceReq("files")), "reject", "missing");
  add("fence.request.child.json", "group.fence.request", { ...fenceReq("files"), childRunId: "child-0001" });
  add("fence.request.child-delegation.json", "group.fence.request", { ...fenceReq("delegation"), childRunId: "child-0002" });
  add("fence.request.child-bad-marker.json", "group.fence.request", { ...fenceReq("files"), childRunId: "child 0001" }, "reject", "pattern");
  add("fence.request.child-empty-marker.json", "group.fence.request", { ...fenceReq("files"), childRunId: "" }, "reject", "bound");
  add("fence.request.child-own-invocation-supplied.json", "group.fence.request", { ...fenceReq("files"), childRunId: "child-0001", parentInvocationId: INVOCATION }, "reject", "unknown_field");
  add("fence.request.position-supplied.json", "group.fence.request", { ...fenceReq("files"), observedStreamPosition: 5000 }, "reject", "forbidden_field");
  add("fence.request.facts-position-supplied.json", "group.fence.request", { ...fenceReq("files"), factsStreamPosition: 5000 }, "reject", "forbidden_field");
  add("fence.request.freshness-supplied.json", "group.fence.request", { ...fenceReq("files"), freshness: AUTHORITATIVE }, "reject", "forbidden_field");
  add("fence.request.authoritative-read-supplied.json", "group.fence.request", { ...fenceReq("files"), authoritativeRead: true }, "reject", "forbidden_field");
  add("fence.request.epoch-supplied.json", "group.fence.request", { ...fenceReq("files"), claimEpoch: CLAIM_EPOCH }, "reject", "forbidden_field");
  add("fence.request.profile-supplied.json", "group.fence.request", { ...fenceReq("files"), profile: "full" }, "reject", "forbidden_field");
  add("fence.request.verdict-supplied.json", "group.fence.request", { ...fenceReq("files"), verdict: "proceed" }, "reject", "forbidden_field");
  add("fence.response.proceed.json", "group.fence.response", { verdict: "proceed", profile: "full", ...fenceEnv(CLAIM_EPOCH) });
  add("fence.response.halt-audience-changed.json", "group.fence.response",
    { verdict: "halt", reason: "audience_changed", rerun: "reply_only", ...fenceEnv(JOINED_EPOCH) });
  add("fence.response.halt-profile-reply-only.json", "group.fence.response",
    { verdict: "halt", reason: "profile_reply_only", rerun: "none", ...fenceEnv(JOINED_EPOCH) });
  for (const reason of WITHHOLD_ROOM_REASONS) {
    add(`fence.response.halt-${reason.replaceAll("_", "-")}.json`, "group.fence.response",
      { verdict: "halt", reason, rerun: "none", ...fenceEnv(CLAIM_EPOCH) });
  }
  add("fence.response.proceed-after-join.json", "group.fence.response", { verdict: "proceed", profile: "full", ...fenceEnv(JOINED_EPOCH) }, "reject", "invariant");
  add("fence.response.halt-same-epoch.json", "group.fence.response",
    { verdict: "halt", reason: "audience_changed", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH) }, "reject", "invariant");
  add("fence.response.epoch-went-backwards.json", "group.fence.response",
    { verdict: "halt", reason: "profile_reply_only", rerun: "none", ...fenceEnv(CLAIM_EPOCH), claimEpoch: JOINED_EPOCH }, "reject", "invariant");
  add("fence.response.halt-no-rerun.json", "group.fence.response",
    { verdict: "halt", reason: "audience_changed", rerun: "none", ...fenceEnv(JOINED_EPOCH) }, "reject", "variant");
  add("fence.response.halt-reply-only-rerun.json", "group.fence.response",
    { verdict: "halt", reason: "profile_reply_only", rerun: "reply_only", ...fenceEnv(JOINED_EPOCH) }, "reject", "variant");
  add("fence.response.proceed-reply-only.json", "group.fence.response", { verdict: "proceed", profile: "reply_only", ...fenceEnv(CLAIM_EPOCH) }, "reject", "variant");
  add("fence.response.halt-unknown-reason.json", "group.fence.response",
    { verdict: "halt", reason: "later", rerun: "none", ...fenceEnv(JOINED_EPOCH) }, "reject", "variant");
  // freshness: the facts must be at or after the position the room was at when the fence was called
  add("fence.response.proceed-facts-ahead.json", "group.fence.response", { verdict: "proceed", profile: "full", ...fenceEnv(CLAIM_EPOCH, POS, POS + 60) });
  add("fence.response.halt-membership-lagging.json", "group.fence.response",
    { verdict: "halt", reason: "membership_lagging", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, POS, POS - 1) });
  add("fence.response.halt-membership-unknown-observed.json", "group.fence.response",
    { verdict: "halt", reason: "membership_unknown", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, null, POS) });
  add("fence.response.halt-membership-unknown-facts.json", "group.fence.response",
    { verdict: "halt", reason: "membership_unknown", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, POS, null) });
  add("fence.response.halt-membership-unknown-both.json", "group.fence.response",
    { verdict: "halt", reason: "membership_unknown", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, null, null) });
  add("fence.response.halt-audience-changed-positions-unknown.json", "group.fence.response",
    { verdict: "halt", reason: "audience_changed", rerun: "reply_only", ...fenceEnv(JOINED_EPOCH, null, null) });
  // an authoritative read (review r3) is fresh by itself: it carries no positions
  add("fence.response.proceed-authoritative.json", "group.fence.response", { verdict: "proceed", profile: "full", ...fenceEnvAuthoritative(CLAIM_EPOCH) });
  add("fence.response.halt-audience-changed-authoritative.json", "group.fence.response",
    { verdict: "halt", reason: "audience_changed", rerun: "reply_only", ...fenceEnvAuthoritative(JOINED_EPOCH) });
  add("fence.response.halt-profile-reply-only-authoritative.json", "group.fence.response",
    { verdict: "halt", reason: "profile_reply_only", rerun: "none", ...fenceEnvAuthoritative(CLAIM_EPOCH) });
  add("fence.response.lagging-authoritative.json", "group.fence.response",
    { verdict: "halt", reason: "membership_lagging", rerun: "reply_only", ...fenceEnvAuthoritative(CLAIM_EPOCH) }, "reject", "variant");
  add("fence.response.unknown-authoritative.json", "group.fence.response",
    { verdict: "halt", reason: "membership_unknown", rerun: "reply_only", ...fenceEnvAuthoritative(CLAIM_EPOCH) }, "reject", "variant");
  add("fence.response.legacy-flat-positions.json", "group.fence.response",
    { verdict: "proceed", profile: "full", invocationId: INVOCATION, claimEpoch: CLAIM_EPOCH, audienceEpoch: CLAIM_EPOCH, decidedAt: T + 40, observedStreamPosition: POS, factsStreamPosition: POS }, "reject", "variant");
  add("fence.response.proceed-facts-behind.json", "group.fence.response",
    { verdict: "proceed", profile: "full", ...fenceEnv(CLAIM_EPOCH, POS, POS - 1) }, "reject", "invariant");
  add("fence.response.proceed-observed-unknown.json", "group.fence.response",
    { verdict: "proceed", profile: "full", ...fenceEnv(CLAIM_EPOCH, null, POS) }, "reject", "variant");
  add("fence.response.proceed-facts-unknown.json", "group.fence.response",
    { verdict: "proceed", profile: "full", ...fenceEnv(CLAIM_EPOCH, POS, null) }, "reject", "variant");
  add("fence.response.no-positions.json", "group.fence.response",
    { verdict: "proceed", profile: "full", invocationId: INVOCATION, claimEpoch: CLAIM_EPOCH, audienceEpoch: CLAIM_EPOCH, decidedAt: T + 40 }, "reject", "variant");
  add("fence.response.position-negative.json", "group.fence.response",
    { verdict: "halt", reason: "membership_lagging", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, POS, -1) }, "reject", "variant");
  add("fence.response.lagging-positions-level.json", "group.fence.response",
    { verdict: "halt", reason: "membership_lagging", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, POS, POS) }, "reject", "invariant");
  add("fence.response.lagging-positions-ahead.json", "group.fence.response",
    { verdict: "halt", reason: "membership_lagging", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, POS, POS + 1) }, "reject", "invariant");
  add("fence.response.lagging-position-unknown.json", "group.fence.response",
    { verdict: "halt", reason: "membership_lagging", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, POS, null) }, "reject", "variant");
  add("fence.response.lagging-after-join.json", "group.fence.response",
    { verdict: "halt", reason: "membership_lagging", rerun: "reply_only", ...fenceEnv(JOINED_EPOCH, POS, POS - 1) }, "reject", "invariant");
  add("fence.response.lagging-no-rerun.json", "group.fence.response",
    { verdict: "halt", reason: "membership_lagging", rerun: "none", ...fenceEnv(CLAIM_EPOCH, POS, POS - 1) }, "reject", "variant");
  add("fence.response.unknown-positions-known.json", "group.fence.response",
    { verdict: "halt", reason: "membership_unknown", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, POS, POS) }, "reject", "variant");
  add("fence.response.unknown-after-join.json", "group.fence.response",
    { verdict: "halt", reason: "membership_unknown", rerun: "reply_only", ...fenceEnv(JOINED_EPOCH, null, POS) }, "reject", "invariant");
  add("fence.response.unknown-no-rerun.json", "group.fence.response",
    { verdict: "halt", reason: "membership_unknown", rerun: "none", ...fenceEnv(CLAIM_EPOCH, null, null) }, "reject", "variant");
  add("fence.response.members-leaked.json", "group.fence.response",
    { verdict: "halt", reason: "audience_changed", rerun: "reply_only", members: [linh], ...fenceEnv(JOINED_EPOCH) }, "reject", "forbidden_field");

  // ---- profile scenarios ----------------------------------------------------------------------------
  const profileCase = (file, members, expected, expect = "accept", violation, audienceComplete = true) =>
    add(`profile.scenario.${file}.json`, "group.profile.scenario", { facts: { roomId: ROOM, members, audienceComplete }, expected }, expect, violation);
  const FULL = { profile: "full", others: 0, roomMode: "meeting", audienceComplete: true };
  const shared = (others) => ({ profile: "reply_only", others, roomMode: "shared", audienceComplete: true });
  const unknown = (others) => ({ profile: "reply_only", others, roomMode: "shared", audienceComplete: false });
  profileCase("owner-alone", [], FULL);
  profileCase("own-agent-and-bot", [own2, bot], FULL);
  profileCase("person-joined", [own2, linh], shared(1));
  profileCase("person-invited", [phat], shared(1));
  profileCase("two-people", [linh, phat, bot], shared(2));
  profileCase("other-agent-joined", [theirAgent], shared(1));
  profileCase("other-agent-invited", [withMembership(theirAgent, "invite")], shared(1));
  profileCase("person-left", [withMembership(linh, "leave"), own2], FULL);
  profileCase("person-banned", [withMembership(linh, "ban")], FULL);
  profileCase("person-knocking", [withMembership(linh, "knock")], FULL);
  profileCase("bot-invited-and-left", [withMembership(bot, "invite"), withMembership(own2, "leave")], FULL);
  profileCase("shared-with-nobody", [own2], shared(0), "reject", "variant");
  profileCase("shared-meeting-mode", [linh], { profile: "reply_only", others: 1, roomMode: "meeting", audienceComplete: true }, "reject", "variant");
  profileCase("meeting-shared-mode", [], { profile: "full", others: 0, roomMode: "shared", audienceComplete: true }, "reject", "variant");
  profileCase("owner-in-audience", [{ userId: "@minh:atumplatform.com", membership: "join", kind: "owner" }], FULL, "reject", "enum");
  // overflow fails closed: more than members_max entries, a truncated page, a failed or unknown read
  profileCase("overflow-nobody-seen", [], unknown(0), "accept", undefined, false);
  profileCase("overflow-only-own-agents-seen", [own2, bot], unknown(0), "accept", undefined, false);
  profileCase("overflow-person-seen", [linh], unknown(1), "accept", undefined, false);
  profileCase("overflow-claimed-full", [], FULL, "reject", "invariant", false);
  profileCase("complete-claimed-unknown", [], unknown(0), "reject", "invariant", true);
  profileCase("overflow-complete-echo-lies", [], { ...unknown(0), audienceComplete: true }, "reject", "variant", false);
  profileCase("over-bound-101-entries", Array.from({ length: P.members_max + 1 }, (_, index) => ({ userId: `@u${index}:atumplatform.com`, membership: "join", kind: "owner_agent" })), unknown(0), "reject", "bound", false);
  profileCase("no-audience-complete", [], FULL, "reject", "missing");
  fixtures["fixtures/profile.scenario.no-audience-complete.json"].value = { facts: { roomId: ROOM, members: [] }, expected: FULL };

  // ---- claim scenarios ----------------------------------------------------------------------------
  const claimFacts = (overrides = {}) => ({
    roomId: ROOM, eventId: EVENT, agentUserId: AGENT, encrypted: false, agentMembership: "join", ownerMembership: "join",
    senderKind: "owner", senderVerified: true, eventKind: "text",
    mentionsAgent: true, mentionsOtherOwnAgent: false, mentionsRoom: false, replyTarget: "none",
    eventAlreadyInvoked: false, members: [], audienceComplete: true, audienceEpoch: CLAIM_EPOCH, freshness: PROVEN,
    ...overrides,
  });
  const claimCase = (file, overrides, expected, expect = "accept", violation = "variant") =>
    add(`claim.scenario.${file}.json`, "group.claim.scenario", { facts: claimFacts(overrides), expected }, expect, expect === "reject" ? violation : undefined);
  const REPLYING = { mentionsAgent: false, replyTarget: "self" };
  claimCase("mention-owner-alone", { members: [own2, bot] }, admitFull("mention"));
  claimCase("reply-owner-alone", REPLYING, admitFull("reply"));
  claimCase("mention-with-person", { members: [own2, linh] }, admitReply("mention"));
  claimCase("reply-with-invited-person", { ...REPLYING, members: [phat] }, admitReply("reply"));
  claimCase("mention-with-other-agent", { members: [theirAgent] }, admitReply("mention"));
  claimCase("person-left-full-again", { members: [withMembership(linh, "leave")] }, admitFull("mention"));
  claimCase("person-banned-full-again", { members: [withMembership(linh, "ban")] }, admitFull("mention"));
  claimCase("person-knocking-still-full", { members: [withMembership(linh, "knock")] }, admitFull("mention"));
  claimCase("mention-wins-over-reply-to-other-agent", { replyTarget: "other_agent" }, admitFull("mention"));
  claimCase("mention-agent-and-other-own-agent", { mentionsOtherOwnAgent: true }, admitFull("mention"));
  claimCase("mention-with-room-mention", { mentionsRoom: true, members: [linh] }, admitReply("mention"));
  claimCase("non-owner-mention", { senderKind: "human", members: [linh] }, ignored("sender_not_owner"));
  claimCase("non-owner-reply", { ...REPLYING, senderKind: "human", members: [linh] }, ignored("sender_not_owner"));
  claimCase("agent-mention-by-own-agent", { senderKind: "owner_agent", members: [own2] }, ignored("agent_sender"));
  claimCase("agent-mention-by-other-agent", { senderKind: "other_agent", members: [theirAgent] }, ignored("agent_sender"));
  claimCase("agent-reply-by-app-bot", { ...REPLYING, senderKind: "app_bot", members: [bot] }, ignored("agent_sender"));
  claimCase("agent-reply-to-our-agent", { ...REPLYING, senderKind: "owner_agent", members: [own2] }, ignored("agent_sender"));
  claimCase("reply-to-other-agent", { mentionsAgent: false, replyTarget: "other_agent", members: [theirAgent] }, ignored("not_addressed"));
  claimCase("reply-to-own-other-agent", { mentionsAgent: false, replyTarget: "own_agent", members: [own2] }, ignored("not_addressed"));
  claimCase("reply-to-app-bot", { mentionsAgent: false, replyTarget: "app_bot", members: [bot] }, ignored("not_addressed"));
  claimCase("reply-to-person", { mentionsAgent: false, replyTarget: "person", members: [linh] }, ignored("not_addressed"));
  claimCase("mention-of-other-own-agent-wins-over-reply", { ...REPLYING, mentionsOtherOwnAgent: true, members: [own2] }, ignored("not_addressed"));
  claimCase("room-mention-only", { mentionsAgent: false, mentionsRoom: true }, ignored("not_addressed"));
  claimCase("plain-text", { mentionsAgent: false }, ignored("not_addressed"));
  claimCase("encrypted-room", { encrypted: true }, ignored("encrypted_room"));
  claimCase("encrypted-beats-sender", { encrypted: true, senderKind: "human", members: [linh] }, ignored("encrypted_room"));
  claimCase("agent-removed", { agentMembership: "leave" }, ignored("agent_not_member"));
  claimCase("agent-only-invited", { agentMembership: "invite" }, ignored("agent_not_member"));
  claimCase("agent-banned", { agentMembership: "ban" }, ignored("agent_not_member"));
  claimCase("owner-left", { ownerMembership: "leave" }, ignored("owner_not_member"));
  claimCase("unverified-sender", { senderVerified: false }, ignored("sender_unverified"));
  claimCase("unverified-beats-agent", { senderVerified: false, senderKind: "other_agent" }, ignored("sender_unverified"));
  for (const kind of NON_TEXT) {
    claimCase(`event-${kind}`, { eventKind: kind }, ignored("not_text"));
  }
  claimCase("non-owner-admitted", { senderKind: "human", members: [linh] }, admitReply("mention"), "reject");
  claimCase("agent-sender-admitted", { senderKind: "owner_agent", members: [own2] }, admitFull("mention"), "reject");
  claimCase("other-agent-sender-admitted", { senderKind: "other_agent", members: [theirAgent] }, admitReply("mention"), "reject");
  claimCase("encrypted-admitted", { encrypted: true }, admitFull("mention"), "reject");
  claimCase("reply-to-other-agent-admitted", { mentionsAgent: false, replyTarget: "other_agent" }, admitFull("reply"), "reject");
  claimCase("other-own-agent-mention-admitted-by-reply", { ...REPLYING, mentionsOtherOwnAgent: true }, admitFull("reply"), "reject");
  claimCase("room-mention-admitted", { mentionsAgent: false, mentionsRoom: true }, admitFull("mention"), "reject");
  claimCase("edit-admitted", { eventKind: "edit" }, admitFull("mention"), "reject");
  claimCase("unverified-admitted", { senderVerified: false }, admitFull("mention"), "reject");
  claimCase("agent-removed-admitted", { agentMembership: "leave" }, admitFull("mention"), "reject");
  claimCase("owner-left-admitted", { ownerMembership: "leave" }, admitFull("mention"), "reject");
  claimCase("encrypted-wrong-reason", { encrypted: true, senderKind: "human", members: [linh] }, ignored("sender_not_owner"), "reject");
  claimCase("agent-sender-wrong-reason", { senderKind: "app_bot" }, ignored("sender_not_owner"), "reject");
  claimCase("not-addressed-wrong-reason", { mentionsAgent: false }, ignored("sender_not_owner"), "reject");
  claimCase("ignored-not-silent", { mentionsAgent: false }, { admitted: false, silent: false, reason: "not_addressed" }, "reject");
  claimCase("reply-only-with-google", { members: [linh] }, { ...admitReply("mention"), capabilities: { ...caps(false), google: true } }, "reject");
  claimCase("reply-only-with-files", { members: [linh] }, { ...admitReply("mention"), capabilities: { ...caps(false), files: true } }, "reject");
  claimCase("addressed-by-room", {}, admitFull("room"), "reject");
  // one invocation per trigger event: a second invocation id for the same event is refused before anything else
  claimCase("second-invocation-for-event", { eventAlreadyInvoked: true }, ignored("event_already_invoked"));
  claimCase("second-invocation-beats-everything", { eventAlreadyInvoked: true, encrypted: true, senderKind: "human", members: [linh] }, ignored("event_already_invoked"));
  // a delegated child never claims: the trigger event already holds the parent's invocation
  claimCase("child-run-claims-the-event-again", { eventAlreadyInvoked: true, mentionsAgent: true }, ignored("event_already_invoked"));
  claimCase("second-invocation-admitted", { eventAlreadyInvoked: true }, admitFull("mention"), "reject");
  claimCase("second-invocation-wrong-reason", { eventAlreadyInvoked: true }, ignored("not_addressed"), "reject");
  claimCase("first-invocation-refused", {}, ignored("event_already_invoked"), "reject");
  // overflow fails closed
  claimCase("audience-overflow-reply-only", { audienceComplete: false, members: [] }, admitReply("mention"));
  claimCase("audience-overflow-reply-addressed", { ...REPLYING, audienceComplete: false, members: [own2] }, admitReply("reply"));
  claimCase("audience-overflow-admitted-full", { audienceComplete: false, members: [] }, admitFull("mention"), "reject");
  claimCase("audience-overflow-reply-admitted-full", { ...REPLYING, audienceComplete: false }, admitFull("reply"), "reject");
  // the claim epoch is read before the audience and recorded
  claimCase("claim-epoch-recorded", { audienceEpoch: 12 }, admitFull("mention", caps(true), 12));
  claimCase("claim-epoch-reply-only-recorded", { audienceEpoch: 12, members: [linh] }, admitReply("mention", 12));
  claimCase("claim-epoch-not-recorded", { audienceEpoch: 12 }, admitFull("mention"), "reject", "invariant");
  // one freshness rule (review r3): the claim decides on membership facts proven at or after the room's position, else reply_only
  claimCase("fresh-facts-ahead-full", { freshness: projected(POS, POS + 250) }, admitFull("mention"));
  claimCase("first-position-full", { freshness: projected(0, 0) }, admitFull("mention"));
  claimCase("authoritative-read-full", { freshness: AUTHORITATIVE }, admitFull("mention"));
  claimCase("authoritative-read-reply-full", { ...REPLYING, freshness: AUTHORITATIVE }, admitFull("reply"));
  claimCase("authoritative-read-with-person-reply-only", { freshness: AUTHORITATIVE, members: [linh] }, admitReply("mention"));
  claimCase("authoritative-read-overflow-reply-only", { freshness: AUTHORITATIVE, audienceComplete: false }, admitReply("mention"));
  claimCase("lagging-facts-reply-only", { freshness: LAGGING }, admitReply("mention"));
  claimCase("lagging-by-a-lot-reply-only", { freshness: projected(POS, 0) }, admitReply("mention"));
  claimCase("lagging-facts-reply-addressed-reply-only", { ...REPLYING, freshness: LAGGING }, admitReply("reply"));
  claimCase("lagging-facts-with-person-reply-only", { freshness: LAGGING, members: [linh] }, admitReply("mention"));
  claimCase("lagging-facts-epoch-recorded", { freshness: LAGGING, audienceEpoch: 12 }, admitReply("mention", 12));
  claimCase("unknown-fence-position-reply-only", { freshness: UNKNOWN_OBSERVED }, admitReply("mention"));
  claimCase("unknown-facts-position-reply-only", { freshness: UNKNOWN_FACTS }, admitReply("mention"));
  claimCase("unknown-facts-position-reply-addressed-reply-only", { ...REPLYING, freshness: UNKNOWN_FACTS }, admitReply("reply"));
  claimCase("unknown-both-positions-reply-only", { freshness: projected(null, null) }, admitReply("mention"));
  claimCase("lagging-facts-still-ignored", { freshness: LAGGING, senderKind: "human", members: [linh] }, ignored("sender_not_owner"));
  claimCase("lagging-facts-admitted-full", { freshness: LAGGING }, admitFull("mention"), "reject", "invariant");
  claimCase("lagging-by-a-lot-admitted-full", { freshness: projected(POS, 0) }, admitFull("mention"), "reject", "invariant");
  claimCase("lagging-facts-reply-admitted-full", { ...REPLYING, freshness: LAGGING }, admitFull("reply"), "reject", "invariant");
  claimCase("unknown-fence-position-admitted-full", { freshness: UNKNOWN_OBSERVED }, admitFull("mention"), "reject", "invariant");
  claimCase("unknown-facts-position-admitted-full", { freshness: UNKNOWN_FACTS }, admitFull("mention"), "reject", "invariant");
  claimCase("unknown-both-positions-admitted-full", { freshness: projected(null, null) }, admitFull("reply"), "reject", "invariant");
  add("claim.scenario.no-freshness.json", "group.claim.scenario", { facts: (({ freshness: _f, ...rest }) => rest)(claimFacts()), expected: admitFull("mention") }, "reject", "variant");
  add("claim.scenario.unknown-field.json", "group.claim.scenario", { facts: { ...claimFacts(), sender: "@minh:atumplatform.com" }, expected: admitFull("mention") }, "reject", "variant");
  add("claim.scenario.no-members.json", "group.claim.scenario", { facts: (({ members: _m, ...rest }) => rest)(claimFacts()), expected: admitFull("mention") }, "reject", "variant");

  // ---- publish scenarios ------------------------------------------------------------------------------
  // The default facts are an untouched room: the audience epoch has not moved since claim.
  const publishFacts = (overrides = {}) => ({
    roomId: ROOM, eventId: EVENT, agentUserId: AGENT, encrypted: false, agentMembership: "join", ownerMembership: "join",
    profileClaimed: "full", profileUsed: "full", members: [], audienceComplete: true,
    claimEpoch: CLAIM_EPOCH, audienceEpoch: CLAIM_EPOCH, freshness: PROVEN, ...overrides,
  });
  // A join or invite observed in the turn advances the epoch (JOINED).
  const JOINED = { audienceEpoch: JOINED_EPOCH };
  const decision = (verdict, profileClaimed, profileUsed, profileAtPublish, tainted = false) => ({ verdict, profileClaimed, profileUsed, profileAtPublish, tainted });
  const publishCase = (file, overrides, expected, expect = "accept", violation = "variant") =>
    add(`publish.scenario.${file}.json`, "group.publish.scenario", { facts: publishFacts(overrides), expected }, expect, expect === "reject" ? violation : undefined);
  const out = (extra) => ({ ...extra });
  const downgraded = (profileAtPublish, tainted) => ({ verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish, tainted });
  const exceeds = (profileAtPublish, tainted = true) => ({ verdict: "withhold", reason: "profile_exceeds_claim", rerun: "none", profileClaimed: "reply_only", profileUsed: "full", profileAtPublish, tainted });
  const room = (reason, profileClaimed = "full", profileUsed = "full", tainted = false) => ({ verdict: "withhold", reason, rerun: "none", profileClaimed, profileUsed, tainted });
  publishCase("unchanged-owner-alone", { members: [own2, bot] }, decision("publish", "full", "full", "full"));
  publishCase("person-joined-mid-turn", { members: [own2, linh], ...JOINED }, downgraded("reply_only", true));
  publishCase("person-invited-mid-turn", { members: [phat], ...JOINED }, downgraded("reply_only", true));
  publishCase("other-agent-joined-mid-turn", { members: [theirAgent], ...JOINED }, downgraded("reply_only", true));
  // P1 monotonic taint: a person who joined and left inside the turn still downgrades it. Never an upgrade.
  publishCase("joined-and-left-mid-turn-withheld", { members: [withMembership(linh, "leave")], ...JOINED }, downgraded("full", true));
  publishCase("joined-and-left-mid-turn-publishes", { members: [withMembership(linh, "leave")], ...JOINED }, decision("publish", "full", "full", "full", true), "reject");
  publishCase("joined-and-left-mid-turn-publishes-untainted", { members: [withMembership(linh, "leave")], ...JOINED }, decision("publish", "full", "full", "full"), "reject", "invariant");
  publishCase("own-agent-joined-mid-turn-withheld", { members: [own2], ...JOINED }, downgraded("full", true));
  // the long tool call: the join landed while one effect ran; the next effect is refused (fence.scenario) and so is this publish
  publishCase("join-during-long-tool-call-withholds-publish", { members: [own2, linh], ...JOINED }, downgraded("reply_only", true));
  publishCase("join-between-tool-calls-withholds-publish", { members: [phat], ...JOINED }, downgraded("reply_only", true));
  publishCase("reply-only-stays-reply-only", { profileClaimed: "reply_only", profileUsed: "reply_only", members: [linh], ...JOINED }, decision("publish", "reply_only", "reply_only", "reply_only", true));
  publishCase("reply-only-after-person-left", { profileClaimed: "reply_only", profileUsed: "reply_only", members: [withMembership(linh, "leave")], ...JOINED }, decision("publish", "reply_only", "reply_only", "full", true));
  publishCase("downgrade-rerun-publishes", { profileClaimed: "reply_only", profileUsed: "reply_only", members: [own2, linh], ...JOINED }, decision("publish", "reply_only", "reply_only", "reply_only", true));
  publishCase("full-claim-reply-only-run", { profileUsed: "reply_only", members: [linh], ...JOINED }, decision("publish", "full", "reply_only", "reply_only", true));
  publishCase("exceeds-claim-while-shared", { profileClaimed: "reply_only", members: [linh], ...JOINED }, exceeds("reply_only"));
  publishCase("exceeds-claim-after-person-left", { profileClaimed: "reply_only", members: [], ...JOINED }, exceeds("full"));
  publishCase("encrypted-mid-turn", { encrypted: true }, room("encrypted_room"));
  publishCase("encrypted-beats-downgrade", { encrypted: true, members: [linh], ...JOINED }, room("encrypted_room", "full", "full", true));
  publishCase("agent-removed-mid-turn", { agentMembership: "leave" }, room("agent_not_member"));
  publishCase("owner-left-mid-turn", { ownerMembership: "leave" }, room("owner_not_member"));
  publishCase("reply-only-agent-removed", { agentMembership: "ban", profileClaimed: "reply_only", profileUsed: "reply_only", members: [linh], ...JOINED }, room("agent_not_member", "reply_only", "reply_only", true));
  // overflow fails closed: an audience that is not known to be complete is not known to be empty
  publishCase("audience-overflow-withholds", { audienceComplete: false, members: [] }, downgraded("reply_only", false));
  publishCase("audience-overflow-reply-only-publishes", { audienceComplete: false, profileClaimed: "reply_only", profileUsed: "reply_only", members: [] }, decision("publish", "reply_only", "reply_only", "reply_only"));
  publishCase("audience-overflow-published", { audienceComplete: false, members: [] }, decision("publish", "full", "full", "full"), "reject");
  publishCase("publish-after-join", { members: [linh], ...JOINED }, decision("publish", "full", "full", "reply_only", true), "reject");
  publishCase("publish-after-invite", { members: [phat], ...JOINED }, decision("publish", "full", "full", "reply_only"), "reject");
  publishCase("publish-exceeds-claim", { profileClaimed: "reply_only", members: [] }, decision("publish", "reply_only", "full", "full"), "reject");
  publishCase("downgrade-without-rerun", { members: [linh], ...JOINED }, { ...downgraded("reply_only", true), rerun: "none" }, "reject");
  publishCase("downgrade-wrong-reason", { members: [linh], ...JOINED }, { ...downgraded("reply_only", true), reason: "encrypted_room" }, "reject");
  publishCase("downgrade-tainted-flag-false", { members: [linh], ...JOINED }, downgraded("reply_only", false), "reject", "invariant");
  publishCase("downgrade-tainted-flag-true-no-advance", { members: [linh] }, downgraded("reply_only", true), "reject", "invariant");
  publishCase("exceeds-with-rerun", { profileClaimed: "reply_only", members: [linh], ...JOINED }, { ...exceeds("reply_only"), rerun: "reply_only" }, "reject");
  publishCase("encrypted-published", { encrypted: true }, decision("publish", "full", "full", "full"), "reject");
  publishCase("agent-removed-published", { agentMembership: "leave" }, decision("publish", "full", "full", "full"), "reject");
  publishCase("owner-left-published", { ownerMembership: "leave" }, decision("publish", "full", "full", "full"), "reject");
  // one freshness rule (review r3): a full run publishes only on membership facts proven at or after the room's position
  publishCase("authoritative-read-publishes", { freshness: AUTHORITATIVE }, decision("publish", "full", "full", "full"));
  publishCase("facts-ahead-publishes", { freshness: projected(POS, POS + 250) }, decision("publish", "full", "full", "full"));
  publishCase("first-position-publishes", { freshness: projected(0, 0) }, decision("publish", "full", "full", "full"));
  publishCase("lagging-facts-withholds", { freshness: LAGGING }, downgraded("reply_only", false));
  publishCase("lagging-by-a-lot-withholds", { freshness: projected(POS, 0) }, downgraded("reply_only", false));
  publishCase("lagging-facts-owner-alone-still-withholds", { members: [own2, bot], freshness: LAGGING }, downgraded("reply_only", false));
  publishCase("lagging-facts-after-join-withholds", { members: [linh], freshness: LAGGING, ...JOINED }, downgraded("reply_only", true));
  publishCase("unknown-fence-position-withholds", { freshness: UNKNOWN_OBSERVED }, downgraded("reply_only", false));
  publishCase("unknown-facts-position-withholds", { freshness: UNKNOWN_FACTS }, downgraded("reply_only", false));
  publishCase("unknown-both-positions-withholds", { freshness: projected(null, null) }, downgraded("reply_only", false));
  publishCase("authoritative-read-with-person-withholds", { members: [linh], freshness: AUTHORITATIVE, ...JOINED }, downgraded("reply_only", true));
  publishCase("lagging-facts-reply-only-run-publishes", { profileClaimed: "reply_only", profileUsed: "reply_only", freshness: LAGGING }, decision("publish", "reply_only", "reply_only", "reply_only"));
  publishCase("unknown-position-reply-only-run-publishes", { profileClaimed: "reply_only", profileUsed: "reply_only", freshness: UNKNOWN_OBSERVED }, decision("publish", "reply_only", "reply_only", "reply_only"));
  publishCase("lagging-facts-encrypted-still-withheld", { encrypted: true, freshness: LAGGING }, room("encrypted_room"));
  publishCase("lagging-facts-published", { freshness: LAGGING }, decision("publish", "full", "full", "full"), "reject", "invariant");
  publishCase("lagging-by-a-lot-published", { freshness: projected(POS, 0) }, decision("publish", "full", "full", "full"), "reject", "invariant");
  publishCase("unknown-fence-position-published", { freshness: UNKNOWN_OBSERVED }, decision("publish", "full", "full", "full"), "reject", "invariant");
  publishCase("unknown-facts-position-published", { freshness: UNKNOWN_FACTS }, decision("publish", "full", "full", "full"), "reject", "invariant");
  publishCase("lagging-facts-withheld-states-full", { freshness: LAGGING }, downgraded("full", false), "reject", "invariant");
  publishCase("lagging-facts-withheld-no-rerun", { freshness: LAGGING }, { ...downgraded("reply_only", false), rerun: "none" }, "reject");
  add("publish.scenario.no-freshness.json", "group.publish.scenario",
    { facts: (({ freshness: _f, ...rest }) => rest)(publishFacts()), expected: decision("publish", "full", "full", "full") }, "reject", "variant");
  add("publish.scenario.echo-claimed-mismatch.json", "group.publish.scenario",
    { facts: publishFacts({ profileClaimed: "reply_only", profileUsed: "reply_only", members: [linh] }), expected: decision("publish", "full", "reply_only", "reply_only") }, "reject", "invariant");
  add("publish.scenario.echo-used-mismatch.json", "group.publish.scenario",
    { facts: publishFacts({ members: [] }), expected: decision("publish", "full", "reply_only", "full") }, "reject", "invariant");
  add("publish.scenario.epoch-went-backwards.json", "group.publish.scenario",
    { facts: publishFacts({ claimEpoch: JOINED_EPOCH, audienceEpoch: CLAIM_EPOCH }), expected: decision("publish", "full", "full", "full") }, "reject", "invariant");
  add("publish.scenario.no-epochs.json", "group.publish.scenario",
    { facts: (({ claimEpoch: _c, audienceEpoch: _a, ...rest }) => rest)(publishFacts()), expected: decision("publish", "full", "full", "full") }, "reject", "variant");

  // ---- fence scenarios: the next authority-bearing effect after a join ----------------------------------
  // A case names the two stream positions it varies (observedStreamPosition, factsStreamPosition) or a whole freshness object.
  const fenceFacts = ({ observedStreamPosition = POS, factsStreamPosition = POS, ...overrides } = {}) => ({
    roomId: ROOM, eventId: EVENT, agentUserId: AGENT, encrypted: false, agentMembership: "join", ownerMembership: "join",
    effect: "files", invocationProfile: "full", claimEpoch: CLAIM_EPOCH, audienceEpoch: CLAIM_EPOCH,
    freshness: projected(observedStreamPosition, factsStreamPosition), ...overrides,
  });
  const PROCEED = { verdict: "proceed", profile: "full" };
  const HALT_CHANGED = { verdict: "halt", reason: "audience_changed", rerun: "reply_only" };
  const HALT_REPLY = { verdict: "halt", reason: "profile_reply_only", rerun: "none" };
  const HALT_LAGGING = { verdict: "halt", reason: "membership_lagging", rerun: "reply_only" };
  const HALT_UNKNOWN = { verdict: "halt", reason: "membership_unknown", rerun: "reply_only" };
  const haltRoom = (reason) => ({ verdict: "halt", reason, rerun: "none" });
  const fenceCase = (file, overrides, expected, expect = "accept", violation) =>
    add(`fence.scenario.${file}.json`, "group.fence.scenario", { facts: fenceFacts(overrides), expected }, expect, expect === "reject" ? violation ?? "variant" : undefined);
  fenceCase("unchanged-files", {}, PROCEED);
  fenceCase("unchanged-terminal", { effect: "terminal" }, PROCEED);
  fenceCase("unchanged-memory-read", { effect: "memoryRead" }, PROCEED);
  // a join between two tool calls refuses the next tool, whichever it is
  fenceCase("join-between-tool-calls-refuses-next-tool", { effect: "files", ...JOINED }, HALT_CHANGED);
  // a join during a long tool call: the running call finishes, the FOLLOWING effect is refused
  fenceCase("join-during-long-tool-call-refuses-following-tool", { effect: "messaging", ...JOINED }, HALT_CHANGED);
  for (const effect of CLOUD_GROUP_CAPABILITIES) fenceCase(`halt-${effect}-after-join`, { effect, ...JOINED }, HALT_CHANGED);
  fenceCase("invite-advances-epoch", { effect: "web", audienceEpoch: CLAIM_EPOCH + 5 }, HALT_CHANGED);
  fenceCase("reply-only-invocation-has-no-effect", { effect: "files", invocationProfile: "reply_only", ...JOINED }, HALT_REPLY);
  fenceCase("reply-only-from-claim-has-no-effect", { effect: "memoryWrite", invocationProfile: "reply_only" }, HALT_REPLY);
  fenceCase("encrypted-room", { encrypted: true }, haltRoom("encrypted_room"));
  fenceCase("agent-removed", { agentMembership: "leave" }, haltRoom("agent_not_member"));
  fenceCase("owner-left", { ownerMembership: "ban" }, haltRoom("owner_not_member"));
  fenceCase("encrypted-beats-changed", { encrypted: true, ...JOINED }, haltRoom("encrypted_room"));
  fenceCase("proceed-after-join", { effect: "files", ...JOINED }, PROCEED, "reject", "invariant");
  fenceCase("proceed-after-join-messaging", { effect: "messaging", ...JOINED }, PROCEED, "reject", "invariant");
  fenceCase("halt-without-advance", {}, HALT_CHANGED, "reject", "invariant");
  fenceCase("halt-no-rerun", { ...JOINED }, { ...HALT_CHANGED, rerun: "none" }, "reject");
  fenceCase("proceed-for-reply-only", { invocationProfile: "reply_only" }, PROCEED, "reject");
  fenceCase("proceed-for-encrypted", { encrypted: true }, PROCEED, "reject");
  fenceCase("proceed-with-rerun", {}, { ...PROCEED, rerun: "reply_only" }, "reject");
  fenceCase("halt-changed-for-reply-only", { invocationProfile: "reply_only", ...JOINED }, HALT_CHANGED, "reject");
  fenceCase("room-halt-with-rerun", { encrypted: true }, { ...haltRoom("encrypted_room"), rerun: "reply_only" }, "reject");
  fenceCase("unknown-effect", { effect: "root" }, PROCEED, "reject");
  fenceCase("epoch-went-backwards", { claimEpoch: JOINED_EPOCH, audienceEpoch: CLAIM_EPOCH }, PROCEED, "reject", "invariant");

  // freshness (review r2): decide against membership at least as fresh as the fence request, or halt reply_only
  fenceCase("facts-level-with-fence-proceeds", { effect: "terminal" }, PROCEED);
  fenceCase("facts-ahead-of-fence-proceeds", { effect: "files", factsStreamPosition: POS + 250 }, PROCEED);
  fenceCase("first-position-proceeds", { effect: "files", observedStreamPosition: 0, factsStreamPosition: 0 }, PROCEED);
  for (const effect of ["files", "terminal", "messaging", "devices", "google", "memoryWrite"]) {
    fenceCase(`lagging-projector-halts-${effect}`, { effect, factsStreamPosition: POS - 1 }, HALT_LAGGING);
  }
  fenceCase("lagging-by-a-lot-halts", { factsStreamPosition: 0 }, HALT_LAGGING);
  fenceCase("unknown-fence-position-halts", { observedStreamPosition: null }, HALT_UNKNOWN);
  fenceCase("unknown-facts-position-halts", { factsStreamPosition: null }, HALT_UNKNOWN);
  fenceCase("unknown-both-positions-halts", { observedStreamPosition: null, factsStreamPosition: null }, HALT_UNKNOWN);
  fenceCase("unknown-position-read-failed-messaging", { effect: "messaging", observedStreamPosition: null, factsStreamPosition: null }, HALT_UNKNOWN);
  // an advanced epoch is conclusive even from stale facts (the epoch only grows)
  fenceCase("lagging-after-join-reports-changed", { ...JOINED, factsStreamPosition: POS - 1 }, HALT_CHANGED);
  fenceCase("unknown-after-join-reports-changed", { ...JOINED, observedStreamPosition: null }, HALT_CHANGED);
  fenceCase("reply-only-beats-lagging", { invocationProfile: "reply_only", factsStreamPosition: POS - 1 }, HALT_REPLY);
  fenceCase("encrypted-beats-lagging", { encrypted: true, factsStreamPosition: POS - 1 }, haltRoom("encrypted_room"));
  fenceCase("proceed-while-lagging", { factsStreamPosition: POS - 1 }, PROCEED, "reject", "invariant");
  fenceCase("proceed-while-lagging-by-one-messaging", { effect: "messaging", factsStreamPosition: POS - 1 }, PROCEED, "reject", "invariant");
  fenceCase("proceed-observed-unknown", { observedStreamPosition: null }, PROCEED, "reject", "variant");
  fenceCase("proceed-facts-unknown", { factsStreamPosition: null }, PROCEED, "reject", "variant");
  fenceCase("proceed-both-unknown", { observedStreamPosition: null, factsStreamPosition: null }, PROCEED, "reject", "variant");
  fenceCase("lagging-but-level", {}, HALT_LAGGING, "reject", "invariant");
  fenceCase("lagging-but-ahead", { factsStreamPosition: POS + 1 }, HALT_LAGGING, "reject", "invariant");
  fenceCase("lagging-reported-after-join", { ...JOINED, factsStreamPosition: POS - 1 }, HALT_LAGGING, "reject", "invariant");
  fenceCase("lagging-with-unknown-position", { factsStreamPosition: null }, HALT_LAGGING, "reject", "variant");
  fenceCase("lagging-no-rerun", { factsStreamPosition: POS - 1 }, { ...HALT_LAGGING, rerun: "none" }, "reject");
  fenceCase("unknown-but-positions-known", {}, HALT_UNKNOWN, "reject", "variant");
  fenceCase("unknown-reported-after-join", { ...JOINED, observedStreamPosition: null }, HALT_UNKNOWN, "reject", "invariant");
  fenceCase("unknown-no-rerun", { observedStreamPosition: null }, { ...HALT_UNKNOWN, rerun: "none" }, "reject");
  fenceCase("unknown-position-negative", { observedStreamPosition: -1 }, HALT_UNKNOWN, "reject", "variant");

  // one freshness rule (review r3): an authoritative current-state read is fresh by itself and carries no positions
  fenceCase("authoritative-read-proceeds", { freshness: AUTHORITATIVE }, PROCEED);
  fenceCase("authoritative-read-proceeds-terminal", { effect: "terminal", freshness: AUTHORITATIVE }, PROCEED);
  fenceCase("authoritative-read-after-join-reports-changed", { freshness: AUTHORITATIVE, ...JOINED }, HALT_CHANGED);
  fenceCase("authoritative-read-reply-only-invocation-halts", { invocationProfile: "reply_only", freshness: AUTHORITATIVE }, HALT_REPLY);
  fenceCase("authoritative-read-encrypted-room", { encrypted: true, freshness: AUTHORITATIVE }, haltRoom("encrypted_room"));
  fenceCase("authoritative-read-child-proceeds", { childRunId: "child-0001", freshness: AUTHORITATIVE }, PROCEED);
  fenceCase("authoritative-read-halts-lagging", { freshness: AUTHORITATIVE }, HALT_LAGGING, "reject");
  fenceCase("authoritative-read-halts-unknown", { freshness: AUTHORITATIVE }, HALT_UNKNOWN, "reject");

  // delegated child work (review r2): the child is the parent's invocation and asks the same fence for each effect
  const CHILD = { childRunId: "child-0001" };
  fenceCase("child-effect-unchanged-proceeds", { ...CHILD, effect: "terminal" }, PROCEED);
  for (const effect of ["files", "terminal", "browser", "messaging", "delegation", "memoryWrite"]) {
    fenceCase(`child-effect-after-join-refused-${effect}`, { ...CHILD, effect, ...JOINED }, HALT_CHANGED);
  }
  fenceCase("child-of-reply-only-refused", { ...CHILD, effect: "files", invocationProfile: "reply_only" }, HALT_REPLY);
  fenceCase("child-of-reply-only-refused-after-join", { ...CHILD, effect: "terminal", invocationProfile: "reply_only", ...JOINED }, HALT_REPLY);
  fenceCase("child-of-reply-only-refused-delegation", { ...CHILD, effect: "delegation", invocationProfile: "reply_only" }, HALT_REPLY);
  fenceCase("child-effect-lagging-projector-refused", { ...CHILD, effect: "files", factsStreamPosition: POS - 1 }, HALT_LAGGING);
  fenceCase("child-effect-unknown-position-refused", { ...CHILD, effect: "files", observedStreamPosition: null }, HALT_UNKNOWN);
  fenceCase("child-encrypted-room-refused", { ...CHILD, encrypted: true }, haltRoom("encrypted_room"));
  fenceCase("child-effect-after-join-proceeds", { ...CHILD, ...JOINED }, PROCEED, "reject", "invariant");
  fenceCase("child-of-reply-only-proceeds", { ...CHILD, invocationProfile: "reply_only" }, PROCEED, "reject");
  fenceCase("child-of-reply-only-rerun", { ...CHILD, invocationProfile: "reply_only" }, HALT_CHANGED, "reject");
  fenceCase("child-effect-lagging-proceeds", { ...CHILD, factsStreamPosition: POS - 1 }, PROCEED, "reject", "invariant");
  fenceCase("child-marker-malformed", { childRunId: "child 0001" }, PROCEED, "reject", "variant");

  // ---- disclosure scenarios -----------------------------------------------------------------------------
  const disclosureFacts = (overrides = {}) => ({
    roomId: ROOM, historyVisibility: "shared", encrypted: false, ownerAgentJoined: true, added: phat, ...overrides,
  });
  const warn = { warn: true, copyKey: P.add_person_warning_copy_key };
  const noWarn = { warn: false };
  const disclosureCase = (file, overrides, expected, expect = "accept") =>
    add(`disclosure.scenario.${file}.json`, "group.disclosure.scenario", { facts: disclosureFacts(overrides), expected }, expect, expect === "reject" ? "variant" : undefined);
  disclosureCase("person-invited", {}, warn);
  disclosureCase("person-joined-directly", { added: linh }, warn);
  disclosureCase("their-agent-added", { added: theirAgent }, warn);
  disclosureCase("world-readable-history", { historyVisibility: "world_readable" }, warn);
  disclosureCase("own-agent-added", { added: own2 }, noWarn);
  disclosureCase("app-bot-added", { added: bot }, noWarn);
  disclosureCase("history-from-join", { historyVisibility: "joined" }, noWarn);
  disclosureCase("history-from-invite", { historyVisibility: "invited" }, noWarn);
  disclosureCase("no-owner-assistant", { ownerAgentJoined: false }, noWarn);
  disclosureCase("encrypted-room", { encrypted: true }, noWarn);
  disclosureCase("member-knocking", { added: withMembership(linh, "knock") }, noWarn);
  disclosureCase("member-left", { added: withMembership(linh, "leave") }, noWarn);
  disclosureCase("no-warning-for-person", {}, noWarn, "reject");
  disclosureCase("warning-for-bot", { added: bot }, warn, "reject");
  disclosureCase("warning-for-own-agent", { added: own2 }, warn, "reject");
  disclosureCase("warning-when-history-joined", { historyVisibility: "joined" }, warn, "reject");
  disclosureCase("warning-when-encrypted", { encrypted: true }, warn, "reject");
  disclosureCase("warning-without-assistant", { ownerAgentJoined: false }, warn, "reject");
  disclosureCase("warning-for-banned", { added: withMembership(linh, "ban") }, warn, "reject");
  disclosureCase("warning-wrong-copy-key", {}, { warn: true, copyKey: "cloudGroup.something" }, "reject");
  disclosureCase("warning-no-copy-key", {}, { warn: true }, "reject");
  disclosureCase("no-warning-with-copy-key", { added: bot }, { warn: false, copyKey: P.add_person_warning_copy_key }, "reject");
  add("disclosure.scenario.owner-added.json", "group.disclosure.scenario",
    { facts: disclosureFacts({ added: { userId: "@minh:atumplatform.com", membership: "join", kind: "owner" } }), expected: noWarn }, "reject", "variant");

  // ---- idempotent replay: an identical retry returns the SAME stored decision --------------------------
  const claimReq = { invocationId: INVOCATION, roomId: ROOM, eventId: EVENT, agentUserId: AGENT };
  const publishReq = { ...claimReq, profileUsed: "full" };
  const replayCase = (file, scenario, expect = "accept", violation = "invariant") =>
    add(`replay.scenario.${file}.json`, "group.replay.scenario", scenario, expect, expect === "reject" ? violation : undefined);
  const claimStored = { ...admitFull("mention"), ...ENVELOPE };
  const publishDowngrade = { verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: true, ...joined8 };
  const publishOkStored = { verdict: "publish", profileClaimed: "full", profileUsed: "full", profileAtPublish: "full", tainted: false, ...same7 };
  const fenceHalt = { verdict: "halt", reason: "audience_changed", rerun: "reply_only", ...fenceEnv(JOINED_EPOCH) };
  const fenceLaggingStored = { verdict: "halt", reason: "membership_lagging", rerun: "reply_only", ...fenceEnv(CLAIM_EPOCH, POS, POS - 1) };
  const fenceProceedLater = { verdict: "proceed", profile: "full", ...fenceEnv(CLAIM_EPOCH, POS + 90, POS + 90) };
  const childFenceReq = { ...fenceReq("files"), childRunId: "child-0001" };
  replayCase("claim-same-result", { kind: "claim", request: claimReq, first: claimStored, retry: claimStored });
  replayCase("claim-retry-after-join-keeps-stored-full", { kind: "claim", request: claimReq, first: claimStored, retry: claimStored });
  replayCase("claim-retry-changes-decision", { kind: "claim", request: claimReq, first: { ...admitReply("mention"), ...ENVELOPE }, retry: claimStored }, "reject");
  replayCase("claim-retry-fresh-read", { kind: "claim", request: claimReq, first: claimStored, retry: { ...claimStored, membershipReadAt: T + 1000, decidedAt: T + 1040 } }, "reject");
  replayCase("publish-downgrade-same-result", { kind: "publish", request: publishReq, first: publishDowngrade, retry: publishDowngrade });
  replayCase("publish-downgrade-retry-after-person-left", { kind: "publish", request: publishReq, first: publishDowngrade, retry: publishDowngrade });
  replayCase("publish-ok-same-result", { kind: "publish", request: publishReq, first: publishOkStored, retry: publishOkStored });
  replayCase("publish-downgrade-retry-publishes", { kind: "publish", request: publishReq, first: publishDowngrade, retry: publishOkStored }, "reject");
  replayCase("publish-downgrade-retry-recomputed-profile", { kind: "publish", request: publishReq, first: publishDowngrade, retry: { ...publishDowngrade, profileAtPublish: "full" } }, "reject");
  replayCase("publish-downgrade-retry-drops-rerun", { kind: "publish", request: publishReq, first: publishDowngrade, retry: { ...publishDowngrade, rerun: "none" } }, "reject", "variant");
  replayCase("publish-downgrade-retry-new-decision-time", { kind: "publish", request: publishReq, first: publishDowngrade, retry: { ...publishDowngrade, decidedAt: publishDowngrade.decidedAt + 500 } }, "reject");
  replayCase("fence-halt-same-result", { kind: "fence", request: fenceReq("files"), first: fenceHalt, retry: fenceHalt });
  replayCase("fence-halt-retry-proceeds", { kind: "fence", request: fenceReq("files"), first: fenceHalt, retry: { verdict: "proceed", profile: "full", ...fenceEnv(CLAIM_EPOCH) } }, "reject");
  replayCase("fence-halt-retry-says-reply-only", { kind: "fence", request: fenceReq("files"), first: fenceHalt, retry: { verdict: "halt", reason: "profile_reply_only", rerun: "none", ...fenceEnv(JOINED_EPOCH) } }, "reject");
  replayCase("fence-lagging-halt-same-result", { kind: "fence", request: fenceReq("files"), first: fenceLaggingStored, retry: fenceLaggingStored });
  replayCase("fence-lagging-halt-retry-proceeds-after-catch-up", { kind: "fence", request: fenceReq("files"), first: fenceLaggingStored, retry: fenceProceedLater }, "reject");
  replayCase("child-fence-halt-same-result", { kind: "fence", request: childFenceReq, first: fenceHalt, retry: fenceHalt });
  replayCase("child-fence-halt-retry-proceeds", { kind: "fence", request: childFenceReq, first: fenceHalt, retry: { verdict: "proceed", profile: "full", ...fenceEnv(CLAIM_EPOCH) } }, "reject");
  // atomic insert-if-absent: two concurrent first requests both missed; the loser computed a different decision and still returns the winner's
  replayCase("concurrent-publish-loser-gets-winner", { kind: "publish", request: publishReq, first: publishOkStored, loserComputed: publishDowngrade, retry: publishOkStored });
  replayCase("concurrent-publish-loser-gets-winner-downgrade", { kind: "publish", request: publishReq, first: publishDowngrade, loserComputed: publishOkStored, retry: publishDowngrade });
  replayCase("concurrent-claim-loser-gets-winner", { kind: "claim", request: claimReq, first: claimStored, loserComputed: { ...admitReply("mention"), ...ENVELOPE }, retry: claimStored });
  replayCase("concurrent-fence-loser-gets-winner", { kind: "fence", request: fenceReq("files"), first: fenceHalt, loserComputed: fenceLaggingStored, retry: fenceHalt });
  replayCase("concurrent-publish-loser-keeps-own", { kind: "publish", request: publishReq, first: publishOkStored, loserComputed: publishDowngrade, retry: publishDowngrade }, "reject");
  replayCase("concurrent-claim-loser-keeps-own", { kind: "claim", request: claimReq, first: claimStored, loserComputed: { ...admitReply("mention"), ...ENVELOPE }, retry: { ...admitReply("mention"), ...ENVELOPE } }, "reject");
  replayCase("concurrent-fence-loser-keeps-own", { kind: "fence", request: fenceReq("files"), first: fenceHalt, loserComputed: fenceLaggingStored, retry: fenceLaggingStored }, "reject");
  replayCase("kind-mismatch", { kind: "publish", request: publishReq, first: claimStored, retry: claimStored }, "reject", "variant");
  replayCase("retry-missing", { kind: "claim", request: claimReq, first: claimStored }, "reject", "variant");

  // ---- the turn as a trace: ONE invocation id per trigger event, the rerun keeps it --------------------
  const traceStep = (from, to, event, invocationId = INVOCATION) => ({ from, to, event, invocationId });
  const OTHER_INVOCATION = "a3c9e1f4-5b7d-4e2a-9c10-7d8e6f5a4b32";
  const traceCase = (file, steps, expect = "accept", violation = "invariant") =>
    add(`turn.trace.${file}.json`, "group.turn.trace", { invocationId: INVOCATION, eventId: EVENT, steps }, expect, expect === "reject" ? violation : undefined);
  traceCase("ignored", [traceStep("offered", "ignored", "gate_refused")]);
  traceCase("full-published", [traceStep("offered", "claimed_full", "claim_full"), traceStep("claimed_full", "published_full", "publish_full")]);
  traceCase("downgrade-rerun-same-invocation", [
    traceStep("offered", "claimed_full", "claim_full"), traceStep("claimed_full", "claimed_reply_only", "downgrade_rerun"),
    traceStep("claimed_reply_only", "published_reply_only", "publish_reply_only")]);
  traceCase("fence-downgrade-rerun-same-invocation", [
    traceStep("offered", "claimed_full", "claim_full"), traceStep("claimed_full", "claimed_reply_only", "fence_downgrade"),
    traceStep("claimed_reply_only", "published_reply_only", "publish_reply_only")]);
  traceCase("rerun-with-new-invocation", [
    traceStep("offered", "claimed_full", "claim_full"), traceStep("claimed_full", "claimed_reply_only", "downgrade_rerun"),
    traceStep("claimed_reply_only", "published_reply_only", "publish_reply_only", OTHER_INVOCATION)], "reject");
  traceCase("second-invocation-for-the-event", [
    traceStep("offered", "claimed_full", "claim_full"), traceStep("claimed_full", "claimed_reply_only", "fence_downgrade", OTHER_INVOCATION),
    traceStep("claimed_reply_only", "published_reply_only", "publish_reply_only", OTHER_INVOCATION)], "reject");
  traceCase("second-claim-by-other-invocation", [
    traceStep("offered", "claimed_full", "claim_full"), traceStep("claimed_full", "withheld", "withhold"),
    traceStep("withheld", "claimed_reply_only", "claim_reply_only", OTHER_INVOCATION)], "reject");
  traceCase("unknown-event", [traceStep("offered", "claimed_full", "upgrade")], "reject", "enum");

  // ---- billing: the owner pays for what was consumed, once per request id --------------------------------
  const billing = (abortedFull, rerun, identicalRetries = 0) => ({ invocationId: INVOCATION, abortedFull, rerun, identicalRetries });
  const aborted = { requestId: "req-full-0001", usedMicroProtons: 1200 };
  const rerunUsed = { requestId: "req-rerun-0001", usedMicroProtons: 300 };
  const billingCase = (file, facts, chargedMicroProtons, expect = "accept") =>
    add(`billing.scenario.${file}.json`, "group.billing.scenario", { facts, expected: { chargedMicroProtons } }, expect, expect === "reject" ? "invariant" : undefined);
  billingCase("aborted-plus-rerun", billing(aborted, rerunUsed), 1500);
  billingCase("identical-retries-add-nothing", billing(aborted, rerunUsed, 3), 1500);
  billingCase("aborted-before-any-usage", billing({ ...aborted, usedMicroProtons: 0 }, rerunUsed), 300);
  billingCase("rerun-unused", billing(aborted, { ...rerunUsed, usedMicroProtons: 0 }), 1200);
  billingCase("retry-charged-again", billing(aborted, rerunUsed, 1), 2700, "reject");
  billingCase("aborted-attempt-not-charged", billing(aborted, rerunUsed), 300, "reject");
  billingCase("rerun-not-charged", billing(aborted, rerunUsed), 1200, "reject");
  billingCase("charged-more-than-used", billing(aborted, rerunUsed), 1501, "reject");
  billingCase("same-request-id-twice", billing(aborted, { ...rerunUsed, requestId: aborted.requestId }), 1500, "reject");

  // ---- the turn's state machine -----------------------------------------------------------------------------
  const step = (from, to, event) => ({ from, to, event });
  sequence("turn.ignored.sequence.json", [step("offered", "ignored", "gate_refused")]);
  sequence("turn.full-published.sequence.json", [step("offered", "claimed_full", "claim_full"), step("claimed_full", "published_full", "publish_full")]);
  sequence("turn.reply-only-published.sequence.json", [step("offered", "claimed_reply_only", "claim_reply_only"), step("claimed_reply_only", "published_reply_only", "publish_reply_only")]);
  sequence("turn.downgrade-rerun.sequence.json", [
    step("offered", "claimed_full", "claim_full"), step("claimed_full", "claimed_reply_only", "downgrade_rerun"),
    step("claimed_reply_only", "published_reply_only", "publish_reply_only")]);
  sequence("turn.fence-downgrade-rerun.sequence.json", [
    step("offered", "claimed_full", "claim_full"), step("claimed_full", "claimed_reply_only", "fence_downgrade"),
    step("claimed_reply_only", "published_reply_only", "publish_reply_only")]);
  sequence("turn.full-withheld.sequence.json", [step("offered", "claimed_full", "claim_full"), step("claimed_full", "withheld", "withhold")]);
  sequence("turn.reply-only-withheld.sequence.json", [step("offered", "claimed_reply_only", "claim_reply_only"), step("claimed_reply_only", "withheld", "withhold")]);
  sequence("turn.upgrade.sequence.json", [
    step("offered", "claimed_reply_only", "claim_reply_only"), step("claimed_reply_only", "claimed_full", "upgrade")], "reject");
  sequence("turn.skip-claim.sequence.json", [step("offered", "published_full", "publish_full")], "reject");
  sequence("turn.ignored-then-claimed.sequence.json", [step("offered", "ignored", "gate_refused"), step("ignored", "claimed_full", "claim_full")], "reject");
  sequence("turn.full-run-published-as-reply-only.sequence.json", [
    step("offered", "claimed_full", "claim_full"), step("claimed_full", "published_reply_only", "publish_reply_only")], "reject");
  sequence("turn.withheld-then-published.sequence.json", [
    step("offered", "claimed_full", "claim_full"), step("claimed_full", "withheld", "withhold"), step("withheld", "published_full", "publish_full")], "reject");
  sequence("turn.published-then-downgraded.sequence.json", [
    step("offered", "claimed_full", "claim_full"), step("claimed_full", "published_full", "publish_full"),
    step("published_full", "claimed_reply_only", "downgrade_rerun")], "reject");
  sequence("turn.fence-downgrade-from-reply-only.sequence.json", [
    step("offered", "claimed_reply_only", "claim_reply_only"), step("claimed_reply_only", "claimed_reply_only", "fence_downgrade")], "reject");
  sequence("turn.fence-downgrade-then-full-publish.sequence.json", [
    step("offered", "claimed_full", "claim_full"), step("claimed_full", "claimed_reply_only", "fence_downgrade"),
    step("claimed_reply_only", "published_full", "publish_full")], "reject");
  sequence("turn.starts-claimed.sequence.json", [step("claimed_full", "published_full", "publish_full")], "reject");
  sequence("turn.reply-only-downgrade-again.sequence.json", [
    step("offered", "claimed_reply_only", "claim_reply_only"), step("claimed_reply_only", "claimed_reply_only", "downgrade_rerun")], "reject");

  return { dir: "spec/cloud-group/v1", contract, fixtures, readme: readme(contract) };
}

function ref_uuid() {
  return str(undefined, undefined, "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}");
}

function readme(c) {
  const P = c.parameters;
  return `# \`atum.cloud-group/1\`: a cloud assistant in a group chat

- **Row:** ${c.row}. Authored 2026-10-24 on the platform's \`feat/cloud-groups-contract\` branch.
- **Owner decision (2026-10-24, verbatim choice "Full while only you"):** a cloud assistant in a group has its
  usual memory, tools and Macs while the owner is the group's only human; as soon as another person is a member it
  answers reply-only (no private memory, files, Google, Macs or session search); adding a person shows a one-line
  warning that earlier replies stay visible. Still owner-only triggering, addressed-only (a mention or a reply),
  no agent-to-agent chains in the pilot, encrypted groups deferred.
- **Review:** round r1 (cross-family review, BLOCK) added the audience-epoch fence before every authority-bearing effect, monotonic taint, idempotent replay
  and billing, fail-closed overflow and one invocation per trigger event. Round r2 (targeted follow-up, BLOCK) added fence freshness
  (a stream-position comparison, \`membership_lagging\` / \`membership_unknown\`), delegated child work (§3.3) and atomic idempotency (§3.5).
  Round r3 (owner decision, 2026-10-24) made that freshness check **one rule on all three gates**: the claim and the publish gate take the same
  evidence as the fence (§3.2a); this is the contract as it will be frozen.
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. No route, migration, controller or client code is in this
  pack. The platform lane places the three request/response pairs (claim, fence, publish) on the controller executor routes; the controller lane calls
  them; the desktop and phone lanes use the warning flag.
- **Checked by** \`pnpm verify:cloud-group-contract\` and \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\`
  checkers), authored by \`spec/_tools/s1/author-packs.mjs\`, mirrored by \`@atum/protocol\` 0.7.37
  (\`src/cloud-group.ts\`, \`test/cloud-group.test.ts\`).
- **Related, unchanged packs** (digests in \`contract.json\` \`relates_to\`): \`atum.room-participation/1\`,
  \`atum.agent-turns/1.4\`, \`atum.agent-home/2.1\`, \`atum.agent-chats/1\`.

## What it is

A **gate** with two checks, run by the platform and called by the controller. It adds no claim ledger: a decision rides
the existing canonical invocation claim (\`invocationId\`) and the authority-enforcing Matrix relay of
\`atum.agent-home/2.1\`. The controller states only *which* invocation, room, event and agent; the platform reads the
room itself and derives the owner, the sender, the audience and the profile. A request that names any of them is
refused (\`forbidden_fields\`).

| Message | Direction | When |
|---|---|---|
| \`group.claim.request\` / \`.response\` | controller to platform / back | before the invocation claim is taken |
| \`group.fence.request\` / \`.response\` | controller to platform / back | before **every** authority-bearing tool or effect of a \`full\` run |
| \`group.publish.request\` / \`.response\` | controller to platform / back | immediately before the relay sends the reply |
| \`group.profile.scenario\`, \`group.claim.scenario\`, \`group.fence.scenario\`, \`group.publish.scenario\`, \`group.disclosure.scenario\` | conformance | verified-reader facts and the decision they must produce |
| \`group.replay.scenario\` | conformance | an identical retry returns the stored decision |
| \`group.turn.trace\` | conformance | a turn's steps, each carrying the one invocation id |
| \`group.billing.scenario\` | conformance | what the owner is charged for a downgraded turn |

## 1. Admission: who may start a group turn

A group turn is admitted only when **the sender is the agent's owner and the message addresses the agent**. Everything
else is **ignored silently**: no model call, hold, Proton spend, typing, read receipt, memory write, ledger notice or room
message, and the controller maps it to no action. The response still carries a closed \`reason\` for logs and metrics only.

The first failing stage wins, in this order (the ladder is written into the schema, so the checkers enforce the order):

0. \`event_already_invoked\`: **one invocation per trigger event.** A claim for an event that already holds an invocation, under a
   different \`invocationId\`, is refused before anything else. The downgrade rerun (§3) reuses the original id, so it is never a second
   invocation. An identical retry of the same claim is not a new claim: it returns the stored decision (§3.5).
1. \`encrypted_room\`: the room has \`m.room.encryption\`. **Encrypted groups are refused in the pilot**; the encryption state
   cannot be switched off once on, so a room that becomes encrypted mid-turn halts at the next fence and withholds at publish too.
   This matches \`atum.agent-chats/1\`, which is metadata-only for encrypted rooms. An owner-only end-to-end encrypted assistant room
   would need a **successor contract** (the platform cannot read an encrypted room to derive an audience or an epoch); it is not
   a gap in this pack.
2. \`agent_not_member\`: the answering agent's \`m.room.member\` is not \`join\`.
3. \`owner_not_member\`: the owner's membership is not \`join\`.
4. \`sender_unverified\`: the sender was not authenticated by the homeserver path the platform reads.
5. \`agent_sender\`: the sender is any agent (the owner's other agents, the answering agent's own echo, an app bot, or
   another person's agent). **An agent never answers an agent's message**; there are no chains. \`chain_depth_max\` is ${P.chain_depth_max}.
6. \`sender_not_owner\`: the sender is another person. Their mention or reply spends nothing and runs nothing.
7. \`not_text\`: only a top-level \`m.text\` starts a turn. Edits (\`m.replace\`), reactions, redactions, thread replies,
   files and \`m.notice\` do not.
8. \`not_addressed\`: see below.

**Addressed** is decided from Matrix primitives only, never from body text and never from \`@room\`:

- **mention**: \`m.mentions.user_ids\` contains the answering agent. A mention of the agent wins over everything.
- **reply**: no mention of the agent **and** no mention of another of the owner's agents **and** the event's
  \`m.relates_to["m.in_reply_to"]\` target was sent by the answering agent (\`replyTarget: "self"\`).
- A reply to another agent, to a person, to an app bot or to another of the owner's agents is **not addressed**; so is a
  message that mentions another of the owner's agents (the explicit mention takes precedence over a reply); so is
  \`m.mentions.room\`. Each of the owner's agents decides for itself.

The facts are produced by the platform's reader, never by the controller: \`senderKind\` is \`owner\` only when the sender is the
agent's enrolled owner; \`owner_agent\`, \`app_bot\` and \`other_agent\` come from the platform's agent and app-bot registries (never from a
display name, a user-id pattern or message content); everything else is \`human\`. An unclassifiable member is \`human\`.

## 2. The capability profile of a turn: \`full\` or \`reply_only\`

The **audience** is every room member other than the owner and the answering agent. A member counts as **another person** when
its membership is \`join\` or \`invite\` and its kind is \`human\` or \`other_agent\`. \`owner_agent\` and \`app_bot\` never count; \`leave\`,
\`ban\` and \`knock\` never count. (\`invite\` counts because a shared-history room shows the invitee everything the moment they
join, and another person's agent is treated as that person.)

| Another person present | Profile | room-participation roomMode | flags |
|---|---|---|---|
| no | \`full\` | \`meeting\` | all false |
| yes | \`reply_only\` | \`shared\` | \`shared_room\` and \`reply_only\` true |

- \`full\`: the agent's **usual** memory, tools and Macs. Each switch in \`capabilities_full\` is the agent's own usual policy; this
  pack never widens one (a Mac-less or Google-less agent stays so) and adds no approval change.
- \`reply_only\`: **every** switch in \`capabilities_reply_only\` is \`false\`: ${CLOUD_GROUP_CAPABILITIES.join(", ")}. That is no memory read or write,
  no files, no Google, no devices (Macs), no session search, and **no access to the owner's other chats** (\`ownerChats\`, the
  \`atum_chats\` tool of \`atum.agent-chats/1\`), nor terminal, code, web, browser, skills, cron, MCP, messaging or delegation. The
  reply is built from the room's own timeline and the agent's persona only.
- The profile is **derived, never stored**: recomputed from live membership at claim and again at publish. It is not sticky
  across turns; when the person leaves, the **next** turn is \`full\` again. Within one invocation it only ever goes down (§3).
- **Overflow fails closed.** The reader reports at most ${P.members_max} audience entries. More than that, a truncated or
  paginated page, a failed read or any unknown state is \`audienceComplete: false\`, and the profile is \`reply_only\` (result
  \`audienceComplete: false\`, \`others\` is only what was seen). A body with more than ${P.members_max} entries is refused by the schema.
- A conversation never changes profile. \`full\` and \`reply_only\` turns use the two room-participation conversation keys and are
  never resumed across, so the cached prompt prefix of either is never rebuilt.

This supersedes, for a **cloud** assistant only, the 2026-10-05 rule that kept Mac files and terminal in shared groups. The Mac
executor's shared profile (room-participation) is unchanged until its own decision.

## 3. Re-validation: the audience fence, the publish gate, taint and replay

The owner decision is that a cloud assistant keeps its full powers **only while the owner is the sole human**. A person who joins in
the middle of a turn must therefore stop the run's powers, not merely its publish. Three guards close that, in order.

### 3.1 The audience epoch (the fence's source)

The platform keeps a **monotonic per-room \`audienceEpoch\`**, bumped on every \`m.room.member\` **join or invite** event of any member
other than the owner and the answering agent. The source is the Synapse membership event itself; **the reader's ${P.membership_max_age_ms} ms
cache is not**, so a join the cache has not yet seen still advances the epoch. The joiner's classification is not consulted: a join of the
owner's own agent also advances it (fail closed; the next turn is \`full\` again).

At claim the platform **reads the epoch first, then the audience**, and records the epoch on the invocation as \`claimEpoch\`
(returned in the admitted claim response). A join landing between the two reads therefore always shows up as an advance.

### 3.2 The fence: before EVERY authority-bearing effect

Before any authority-bearing tool or effect of a \`full\` run the controller calls \`group.fence\` with the \`effect\` it is about to exercise.
Every capability in \`capabilities_full\` is fenced: files, terminal, the Mac or cloud computer (\`devices\`), browser, connectors
(\`google\`, \`mcp\`), messaging or sending outside the room, delegation, memory writes, scheduling (\`cron\`), and also reads of private
context (\`memoryRead\`, \`sessionSearch\`, \`ownerChats\`, \`skills\`, \`code\`, \`web\`), so a turn that is about to become \`reply_only\` pulls
no more private context in. The platform decides from its own state, never from a controller claim:

| Condition (first match wins) | verdict |
|---|---|
| the room is encrypted, or the agent or owner is no longer joined | \`halt\`, reason \`encrypted_room\` / \`agent_not_member\` / \`owner_not_member\`, \`rerun: none\` |
| the invocation is already \`reply_only\` (claimed so, or moved by an earlier halt) | \`halt\`, reason \`profile_reply_only\`, \`rerun: none\` (a reply_only turn has no effect to run) |
| \`audienceEpoch\` is greater than \`claimEpoch\` | \`halt\`, reason \`audience_changed\`, \`rerun: reply_only\` |
| the facts are not proven fresh (§3.2a), known and behind the room's stream position when the fence was called | \`halt\`, reason \`membership_lagging\`, \`rerun: reply_only\` |
| the same, with a position unknown (lag it cannot measure, a failed read) | \`halt\`, reason \`membership_unknown\`, \`rerun: reply_only\` |
| otherwise | \`proceed\` |

On any halt that reruns (\`audience_changed\`, \`membership_lagging\`, \`membership_unknown\`) the platform **moves the invocation to \`reply_only\` atomically with that answer** and the controller, at that boundary,
**runs nothing more at full power**: it discards the full run's output and context and reruns \`reply_only\` (§3.5). A platform may also
**push** a downgrade signal to the controller as an optimisation; the push never replaces the check, and a missed push is caught by the next
fence call.

**What is in scope.** Effects that **completed before the join** were made while the owner was alone, which is exactly the case the owner
decision allows; the fence decides only what comes next. A join **between** tool calls refuses the next tool. A join **during a long tool call**
lets that call finish and refuses the **following** effect and the publish. (Fixtures: \`fence.scenario.join-between-tool-calls-refuses-next-tool\`,
\`fence.scenario.join-during-long-tool-call-refuses-following-tool\`, \`publish.scenario.join-during-long-tool-call-withholds-publish\`.)

### 3.2a Freshness: one rule on the claim, the publish gate and the fence

The epoch and the audience are fed by a projector from the Synapse membership stream, and a projector can lag. Deciding on projected facts alone would
let a claim say \`full\`, a publish say \`publish\` and a fence say \`proceed\` on facts that predate a join that has already happened. So every gate proves the
freshness of the facts it decides on with **one** check, a monotonic position comparison, no new authority. The platform implements it once.

- When a gate (\`group.claim\`, \`group.publish\`, \`group.fence\`) is called, the platform reads the room's current stream position (the Synapse room
  current-state / stream token): \`observedStreamPosition\`. The membership facts it decides on carry the position they reflect: \`factsStreamPosition\`
  (\`null\` = not known). The evidence is the \`freshness\` object, on the facts and on every response of the three gates; the controller never supplies it
  (forbidden fields \`freshness\`, \`authoritativeRead\`, \`observedStreamPosition\`, \`factsStreamPosition\`).
- \`freshness\` is one of two shapes. **\`{ source: "projected", observedStreamPosition, factsStreamPosition }\`** is fresh only if both are known and
  \`factsStreamPosition >= observedStreamPosition\` (the projector has caught up); it is **lagging** when both are known and the facts are behind, and
  **unknown** when either is \`null\` (a lag it cannot measure, a failed read). **\`{ source: "authoritative" }\`** is a direct current-state read taken at or
  after the call, flagged as such; it carries no positions and is fresh by itself. The reference is \`groupFreshness\` (\`fresh\` / \`lagging\` / \`unknown\`).
- **Fails closed, the same way everywhere.** Freshness not proven (lagging or unknown) means the audience is not known, exactly like an incomplete audience:
  - **claim:** an otherwise admitted claim is \`reply_only\` (every switch off; the \`claimEpoch\` is still recorded). A full claim response must carry fresh evidence.
  - **publish:** a \`full\` run is withheld, \`profile_downgraded\`, \`rerun: reply_only\`, \`profileAtPublish: reply_only\`. A \`reply_only\` run still publishes (it
    holds no private context). A publish response that states \`profileAtPublish: full\` must carry fresh evidence.
  - **fence:** \`halt\`, \`membership_lagging\` (known and behind) or \`membership_unknown\` (a position unknown), \`rerun: reply_only\`; the invocation moves to
    \`reply_only\` like any other downgrade. \`proceed\` must carry fresh evidence.
- Freshness decides only the profile. It never reaches the ignore stages or the room checks (encrypted, agent or owner not joined), which keep their order,
  and an advanced epoch is conclusive even from stale facts (the epoch only grows), so it is reported first, as \`audience_changed\`. \`membership_lagging\` and
  \`membership_unknown\` are only ever reported with an unchanged epoch (a checker invariant).
- The claim and the publish gate keep the ${P.membership_max_age_ms} ms \`membershipReadAt\` bound (§3.5) **in addition**: a decision must be both within the bound
  of its read and proven fresh against the stream position.
- The checkers enforce what the numbers allow: \`claim-response-full-fresh\`, \`claim-scenario-full-fresh\`, \`publish-response-full-audience-fresh\`,
  \`publish-scenario-full-audience-fresh\` and the fence's \`proceed\` / \`membership_lagging\` invariants tie a \`full\` decision, a stated-full audience and a
  \`proceed\` to \`observedStreamPosition <= factsStreamPosition\`; a null position or a lagging pair fails them, an authoritative read has no positions to compare.

(Fixtures: \`claim.scenario.lagging-facts-reply-only\`, \`lagging-facts-admitted-full\` (reject), \`unknown-*-reply-only\`, \`authoritative-read-full\`;
\`publish.scenario.lagging-facts-withholds\`, \`lagging-facts-published\` (reject), \`lagging-facts-reply-only-run-publishes\`, \`authoritative-read-publishes\`;
\`fence.scenario.lagging-projector-halts-*\`, \`unknown-*-halts\`, \`authoritative-read-proceeds\`, \`facts-level-with-fence-proceeds\`, \`lagging-after-join-reports-changed\`;
responses \`claim.response.full-lagging\`, \`publish.response.publish-full-lagging\`, \`fence.response.proceed-authoritative\`.)

### 3.3 Delegated child work asks the same fence

A child or delegated run (a sub-agent, a \`delegation\` effect, any worker the run starts) is **the same invocation**:

- It **inherits** the parent's \`invocationId\`, profile and \`claimEpoch\`. It **never claims**: a claim for the trigger event is \`event_already_invoked\`.
- It **MUST** call \`group.fence\` with the parent's \`invocationId\` and its own \`childRunId\` (a request-id-shaped marker, optional on the request) before
  **each** of its own authority-bearing effects, exactly as the invocation's own run does, and again for its own children.
- The decision is the invocation's, so it is the same for parent and child: a child effect after a join is refused (\`audience_changed\`), a lagging or
  unknown position is refused, and a child of a \`reply_only\` (or already tainted) invocation is refused. A child of a \`reply_only\` invocation is
  \`reply_only\`.
- **A downgrade halts the parent and every child.** The invocation moved to \`reply_only\`, so every later fence of any run of it answers
  \`profile_reply_only\` even once the projector has caught up, and the controller stops the runs it holds; a child started after is \`reply_only\` from the
  start. A child's request is keyed separately from the parent's (\`childRunId\` is part of the request), so its answer is stored under its own request.

(Fixtures: \`fence.scenario.child-effect-after-join-refused-*\`, \`child-of-reply-only-refused*\`, \`child-effect-lagging-projector-refused\`,
\`claim.scenario.child-run-claims-the-event-again\`, \`replay.scenario.child-fence-halt-*\`, \`fence.request.child*\`. The reference \`guardGroupEffect\` has no child shortcut.)

### 3.4 Taint is monotonic

Any join or invite observed during the invocation (\`audienceEpoch > claimEpoch\`) **permanently** downgrades it, even if the person left
before the publish. Publish responses carry \`tainted\` (exactly \`audienceEpoch > claimEpoch\`, enforced by the checkers) and both epochs.
A tainted invocation never publishes a \`full\` run, never upgrades, and the taint is never cleared. A turn that joined-and-left inside one
turn is therefore **withheld and rerun reply_only**, not published (fixture \`publish.scenario.joined-and-left-mid-turn-publishes\` is a reject).

### 3.5 The publish gate, rerun and idempotency

The controller declares \`profileUsed\`; the platform holds the claimed profile (\`profileClaimed\`), the epochs and the live audience.

| profileUsed | state at publish | verdict |
|---|---|---|
| \`full\` | untainted and the live audience is \`full\` and complete | \`publish\` |
| \`full\` | tainted, or the live audience is \`reply_only\`, or not known to be complete, or the membership facts are not proven fresh (§3.2a) | \`withhold\`, reason \`profile_downgraded\`, \`rerun: reply_only\` |
| \`reply_only\` | any | \`publish\` (a turn never upgrades) |
| \`full\`, but \`profileClaimed\` is \`reply_only\` | any | \`withhold\`, reason \`profile_exceeds_claim\`, \`rerun: none\` |
| any | the room is encrypted, the agent or the owner is no longer joined | \`withhold\`, reason \`encrypted_room\` / \`agent_not_member\` / \`owner_not_member\`, \`rerun: none\` |

Membership is read live; a publish response carries \`membershipReadAt\`, \`decidedAt\` (platform clock) and the \`freshness\` evidence (§3.2a), and the read may be at most
${P.membership_max_age_ms} ms old.

A run under \`full\` is **private-context for the rest of its life**: its prompt carries memory, so no self-report of "no tools used" can make its
output safe. Nothing the \`full\` run produced is edited, filtered or published.

- **The rerun uses the SAME \`invocationId\`.** The controller starts a fresh \`reply_only\` run in the \`reply_only\` conversation under the
  invocation id it already holds and asks the publish gate again with \`profileUsed: reply_only\`. A **second invocation for the same trigger
  event is refused** (§1 stage 0). The state-machine trace (\`group.turn.trace\`) carries the invocation id on every step so conformance can
  see a second one; \`rerun-with-new-invocation\` and \`second-invocation-for-the-event\` are rejects.
- **Idempotent.** An identical retry of a claim, publish or fence request returns the **SAME stored decision**: a downgrade keeps its
  \`rerun: reply_only\` and its original epochs and \`decidedAt\`; it is never a different answer (\`group.replay.scenario\`). Only a fence
  \`proceed\` is not stored: each effect is a new question and is always asked afresh. A request with a different \`profileUsed\` or \`effect\` is a
  different request (a child's fence request carries \`childRunId\`). A replay of the first full publish request after the move is \`profile_exceeds_claim\`.
- **Atomic.** Every stored decision (claim, fence halt, publish, downgrade) is an **atomic insert-if-absent keyed by the request**: the first writer wins and a
  concurrent loser returns the winner's stored decision. Two requests can both miss the lookup and compute different decisions because the room changed in
  between (an epoch change); the second insert must not overwrite the first. The platform implements it as a **unique key on the request id with
  \`INSERT ... ON CONFLICT DO NOTHING\` followed by a read of the row**, never a lookup followed by a write. The reference (\`replayGroupDecision\` over a
  \`GroupDecisionStore\` with \`get\` and an atomic \`getOrCreate\`) models it; \`group.replay.scenario\` with \`loserComputed\` is the concurrent-miss fixture
  (\`concurrent-*-loser-gets-winner\` accept, \`concurrent-*-loser-keeps-own\` reject).

### 3.6 Billing

The owner pays for the model usage **actually consumed**: the aborted full attempt, up to the moment the fence or publish gate halted it,
plus the \`reply_only\` rerun. This is the same rule as Stop (owner decision 2026-10-17, "charge for what's used before stop"). A model
request id is charged **once**, however often a request or a downgrade is retried (\`group.billing.scenario\`: \`chargedMicroProtons\` equals
the aborted attempt's \`usedMicroProtons\` plus the rerun's; \`identicalRetries\` add nothing; the two attempts are two request ids). A downgrade
is not an undelivered turn and is not refunded; it also is not charged twice.

Residual race, accepted: Matrix has no send-if-membership atomic. A person who joins after the last fence and publish check and before the event
lands sees the reply as they would any earlier reply; that is exactly what the add-person warning (§4) tells the owner.

## 4. The add-person warning

When the owner adds a person to a room that holds the owner's assistant, the owner's client shows **one line** saying earlier replies
stay visible. The flag is \`group.disclosure.scenario\` \`expected.warn\`; the copy key is \`${P.add_person_warning_copy_key}\`. The pure rule, from Matrix
state the client already holds (\`m.room.member\`, \`m.room.history_visibility\`, \`m.room.encryption\`): **warn** when the added member is
another person (\`human\` or \`other_agent\`) with membership \`invite\` or \`join\`, an owner assistant is joined, the room is not encrypted,
and \`m.room.history_visibility\` is \`shared\` or \`world_readable\` (a new member reads earlier events). Adding the owner's own agent
or an app bot never warns; history visibility \`joined\` or \`invited\` does not warn. It warns on every person added, not only the first.

The line lives in the client copy files, not here. Suggested (non-normative): "Earlier replies from your assistant stay visible to people
you add." / "Người được thêm sẽ xem được các câu trả lời trước đó của trợ lý." There is no room message and no platform event: it is the
owner's own UI. The existing room-participation shared-audience notice (\`groupJoined\`, posted by the agent once before its first shared
answer) is unchanged and independent.

## 5. The turn's state machine

\`group_turn\`: \`offered\` to \`ignored\` (\`gate_refused\`); to \`claimed_full\` or \`claimed_reply_only\`; \`claimed_full\` to \`published_full\`, to
\`claimed_reply_only\` (\`downgrade_rerun\` from the publish gate, \`fence_downgrade\` from any fence halt that reruns: an advanced epoch or a lagging or unknown position), or to \`withheld\`; \`claimed_reply_only\` to \`published_reply_only\` or \`withheld\`. No turn upgrades,
no terminal state leaves, a \`full\` run never publishes as \`reply_only\`, and a claim cannot be skipped.

## 6. What the generic checkers do and do not prove

The ladders for admission, fence, publish and disclosure are schema variants, so the Python and Node checkers both refuse a decision that
disagrees with the facts at any stage, and epoch invariants (\`le\` / \`eq\` with a \`when\` on \`tainted\` or the verdict) tie every \`tainted\`, \`proceed\` and
\`audience_changed\` to the epochs. They cannot count audience members: the \`group.profile.scenario\` expected value is tied to the
member list by the \`@atum/protocol\` reference functions (\`deriveGroupProfile\`, \`decideGroupClaim\`, \`decideGroupFence\`, \`decideGroupPublish\`,
\`invocationProfileAfterFence\`, \`guardGroupEffect\`, \`createGroupDecisionStore\`, \`replayGroupDecision\`, \`settleGroupTurn\`, \`evaluateGroupDisclosure\`), which the protocol test runs over every accept and reject fixture here. A consumer runs the same fixtures
through its own gate. Fixtures are synthetic.

## Not in this pack

Routes and storage (platform lane), the controller call sites (controller lane), the member picker, mention UI and the warning line
(desktop and phone lanes), encrypted groups, agent-to-agent chains, anyone other than the owner triggering an assistant, and any change to
the local Mac executor's shared profile.
`;
}

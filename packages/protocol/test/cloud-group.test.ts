import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import { describe, expect, it } from "vitest";
import { z } from "zod";

import {
  CLOUD_GROUP_ADD_PERSON_WARNING_COPY_KEY,
  CLOUD_GROUP_CAPABILITIES,
  CLOUD_GROUP_CHAIN_DEPTH_MAX,
  CLOUD_GROUP_MEMBERS_MAX,
  CLOUD_GROUP_MEMBERSHIP_MAX_AGE_MS,
  CLOUD_GROUP_TURN_TRANSITIONS,
  GroupAudienceMemberSchema,
  GroupBillingFactsSchema,
  GroupBillingResultSchema,
  GroupCapabilitySchema,
  GroupClaimDecisionSchema,
  GroupClaimFactsSchema,
  GroupClaimRequestSchema,
  GroupClaimResponseSchema,
  GroupDisclosureFactsSchema,
  GroupDisclosureResultSchema,
  GroupFenceDecisionSchema,
  GroupFenceFactsSchema,
  GroupFenceRequestSchema,
  GroupFenceResponseSchema,
  GroupFreshnessSchema,
  GroupProfileFactsSchema,
  GroupProfileResultSchema,
  GroupPublishDecisionSchema,
  GroupPublishFactsSchema,
  GroupPublishRequestSchema,
  GroupPublishResponseSchema,
  GroupTurnStepsSchema,
  GroupTurnTraceSchema,
  countsAsAnotherPerson,
  createGroupDecisionStore,
  decideGroupClaim,
  decideGroupFence,
  decideGroupPublish,
  deriveGroupProfile,
  evaluateGroupDisclosure,
  groupCapabilities,
  groupClaimDecision,
  groupFreshness,
  groupFenceRequest,
  groupRequestKey,
  guardGroupEffect,
  invocationProfileAfterFence,
  isLegalGroupTurn,
  isLegalGroupTurnTrace,
  replayGroupDecision,
  settleGroupTurn,
  startGroupChildRun,
  startGroupRun,
  type GroupAudienceMember,
  type GroupClaimFacts,
  type GroupDecisionStore,
  type GroupFenceDecision,
  type GroupFenceFacts,
  type GroupFreshness,
  type GroupProfile,
  type GroupPublishFacts,
} from "../src/cloud-group.js";

interface Fixture { file: string; message?: string; machine?: string; expect: "accept" | "reject" }
const specRoot = new URL("../../../spec/", import.meta.url);
const packRoot = new URL("cloud-group/v1/", specRoot);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, packRoot), "utf8")) as unknown;
const contract = load("contract.json") as {
  contract_id: string;
  version: number;
  parameters: Record<string, unknown>;
  state_machines: { group_turn: { transitions: string[][] } };
  relates_to: { path: string; sha256: string }[];
  fixtures: Fixture[];
};

type Parser = { safeParse(value: unknown): { success: boolean } };
const wire: Record<string, Parser> = {
  "group.claim.request": GroupClaimRequestSchema,
  "group.claim.response": GroupClaimResponseSchema,
  "group.publish.request": GroupPublishRequestSchema,
  "group.publish.response": GroupPublishResponseSchema,
  "group.fence.request": GroupFenceRequestSchema,
  "group.fence.response": GroupFenceResponseSchema,
};

const profileScenario = z.object({ facts: z.unknown(), expected: z.unknown() }).strict();

// A scenario passes when its facts parse, the reference decision over them is exactly the expected
// value, and the expected value is itself well-formed. A reject fixture must make this false.
const replayShapes = {
  claim: [GroupClaimRequestSchema, GroupClaimResponseSchema],
  publish: [GroupPublishRequestSchema, GroupPublishResponseSchema],
  fence: [GroupFenceRequestSchema, GroupFenceResponseSchema],
} as const;
const replayScenario = z.object({
  kind: z.enum(["claim", "publish", "fence"]), request: z.unknown(), first: z.unknown(), retry: z.unknown(),
  loserComputed: z.unknown().optional(),
}).strict();

// Replay: the platform stores the first decision under the identical request; the retry must get it back.
// With loserComputed the request is a concurrent miss: two racers both missed the lookup, the loser computed a
// different decision (the room changed in between) and must still get the winner's (atomic insert-if-absent).
function replayHolds(value: unknown): boolean {
  const parsed = replayScenario.safeParse(value);
  if (!parsed.success) return false;
  const { kind, request, first, retry, loserComputed } = parsed.data;
  const [requestSchema, responseSchema] = replayShapes[kind];
  const body = requestSchema.safeParse(request);
  const one = responseSchema.safeParse(first);
  const two = responseSchema.safeParse(retry);
  const lost = loserComputed === undefined ? null : responseSchema.safeParse(loserComputed);
  if (!body.success || !one.success || !two.success || (lost !== null && !lost.success)) return false;
  const store = createGroupDecisionStore<object>();
  const key = groupRequestKey(kind, body.data as Record<string, unknown>);
  if (lost !== null) {
    const winner = one.data as object;
    const returned = raceTwoMisses(store, key, winner, lost.data as object);
    return isDeepStrictEqual(returned.winner, winner) && isDeepStrictEqual(returned.loser, two.data);
  }
  replayGroupDecision(store, key, () => one.data as object);
  return isDeepStrictEqual(replayGroupDecision(store, key, () => two.data as object), two.data);
}

// Two requests for one key that BOTH miss the lookup: the loser has not computed yet when the winner runs its
// whole replay (the room changes between their reads), so the loser's insert finds the winner's row.
function raceTwoMisses<T extends object>(store: GroupDecisionStore<T>, key: string, winnerDecision: T, loserDecision: T): { winner: T; loser: T } {
  let winner: T | undefined;
  const loser = replayGroupDecision(store, key, () => {
    winner = replayGroupDecision(store, key, () => winnerDecision);
    return loserDecision;
  });
  return { winner: winner as T, loser };
}

function scenarioHolds(message: string, value: unknown): boolean {
  if (message === "group.replay.scenario") return replayHolds(value);
  if (message === "group.turn.trace") {
    const trace = GroupTurnTraceSchema.safeParse(value);
    return trace.success && isLegalGroupTurnTrace(trace.data);
  }
  const envelope = profileScenario.safeParse(value);
  if (!envelope.success) return false;
  const { facts, expected } = envelope.data;
  switch (message) {
    case "group.profile.scenario": {
      const f = GroupProfileFactsSchema.safeParse(facts);
      const e = GroupProfileResultSchema.safeParse(expected);
      return f.success && e.success && isDeepStrictEqual(deriveGroupProfile(f.data), e.data);
    }
    case "group.claim.scenario": {
      const f = GroupClaimFactsSchema.safeParse(facts);
      const e = GroupClaimDecisionSchema.safeParse(expected);
      if (!f.success || !e.success) return false;
      const usual = e.data.admitted && e.data.profile === "full" ? e.data.capabilities : groupCapabilities(true);
      return isDeepStrictEqual(groupClaimDecision(decideGroupClaim(f.data), usual), e.data);
    }
    case "group.publish.scenario": {
      const f = GroupPublishFactsSchema.safeParse(facts);
      const e = GroupPublishDecisionSchema.safeParse(expected);
      return f.success && e.success && isDeepStrictEqual(decideGroupPublish(f.data), e.data);
    }
    case "group.fence.scenario": {
      const f = GroupFenceFactsSchema.safeParse(facts);
      const e = GroupFenceDecisionSchema.safeParse(expected);
      return f.success && e.success && isDeepStrictEqual(decideGroupFence(f.data), e.data);
    }
    case "group.billing.scenario": {
      const f = GroupBillingFactsSchema.safeParse(facts);
      const e = GroupBillingResultSchema.safeParse(expected);
      return f.success && e.success && isDeepStrictEqual(settleGroupTurn(f.data), e.data);
    }
    case "group.disclosure.scenario": {
      const f = GroupDisclosureFactsSchema.safeParse(facts);
      const e = GroupDisclosureResultSchema.safeParse(expected);
      return f.success && e.success && isDeepStrictEqual(evaluateGroupDisclosure(f.data), e.data);
    }
    default:
      throw new Error(`no scenario handler for ${message}`);
  }
}

describe("atum.cloud-group/1 pack", () => {
  it("names the pack and mirrors its parameters", () => {
    expect(contract.contract_id).toBe("atum.cloud-group");
    expect(contract.version).toBe(1);
    expect(contract.parameters.members_max).toBe(CLOUD_GROUP_MEMBERS_MAX);
    expect(contract.parameters.membership_max_age_ms).toBe(CLOUD_GROUP_MEMBERSHIP_MAX_AGE_MS);
    expect(contract.parameters.chain_depth_max).toBe(CLOUD_GROUP_CHAIN_DEPTH_MAX);
    expect(contract.parameters.add_person_warning_copy_key).toBe(CLOUD_GROUP_ADD_PERSON_WARNING_COPY_KEY);
    expect(contract.parameters.capabilities).toEqual([...CLOUD_GROUP_CAPABILITIES]);
    expect(contract.state_machines.group_turn.transitions).toEqual(CLOUD_GROUP_TURN_TRANSITIONS.map((edge) => [...edge]));
  });

  it("is lineage-pinned to the unchanged packs it builds on", () => {
    expect(contract.relates_to.map((item) => item.path).sort()).toEqual([
      "spec/agent-chats/v1", "spec/agent-home/v2.1", "spec/agent-turns/v1.4", "spec/room-participation/v1",
    ]);
    for (const item of contract.relates_to) {
      const pin = readFileSync(new URL(`${item.path.replace(/^spec\//u, "")}/PINNED-SHA256`, specRoot), "utf8").trim();
      expect(item.sha256, item.path).toBe(pin);
    }
  });

  it("executes every fixture through the reference schemas and decisions", () => {
    expect(contract.fixtures.length).toBeGreaterThan(0);
    for (const fixture of contract.fixtures) {
      const value = load(fixture.file);
      let holds: boolean;
      if (fixture.machine) {
        const parsed = GroupTurnStepsSchema.safeParse(value);
        holds = parsed.success && isLegalGroupTurn(parsed.data.steps);
      } else if (fixture.message && wire[fixture.message]) {
        holds = wire[fixture.message]!.safeParse(value).success;
      } else if (fixture.message) {
        holds = scenarioHolds(fixture.message, value);
      } else {
        throw new Error(`${fixture.file} names neither a message nor a machine`);
      }
      expect(holds, `${fixture.file} (${fixture.expect})`).toBe(fixture.expect === "accept");
    }
  });
});

// ---- properties over the whole fact space -----------------------------------------------------------
// The sweeps compare plain values and report every mismatch at once: one `expect` per sweep, not one per
// case, which keeps the 168,000-case admission sweep around a second instead of tripping a timeout.

const MEMBERSHIPS = ["join", "invite", "leave", "ban", "knock"] as const;
const SENDER_KINDS = ["owner", "owner_agent", "app_bot", "other_agent", "human"] as const;
const EVENT_KINDS = ["text", "edit", "reaction", "redaction", "thread", "file", "notice"] as const;
const REPLY_TARGETS = ["none", "self", "own_agent", "other_agent", "app_bot", "person"] as const;
const KINDS = ["owner_agent", "app_bot", "other_agent", "human"] as const;
const bools = [false, true] as const;
const CLAIM_EPOCH = 7;

const member = (kind: GroupAudienceMember["kind"], membership: GroupAudienceMember["membership"], n = 1): GroupAudienceMember => ({
  userId: `@m${n}:atumplatform.com`, membership, kind,
});
const projected = (observedStreamPosition: number | null, factsStreamPosition: number | null): GroupFreshness =>
  ({ source: "projected", observedStreamPosition, factsStreamPosition });
const AUTHORITATIVE: GroupFreshness = { source: "authoritative" };
const PROVEN = projected(5_000, 5_000);
const claimBase: GroupClaimFacts = {
  roomId: "!room:atumplatform.com", eventId: "$event", agentUserId: "@agent:atumplatform.com",
  encrypted: false, agentMembership: "join", ownerMembership: "join",
  senderKind: "owner", senderVerified: true, eventKind: "text",
  mentionsAgent: true, mentionsOtherOwnAgent: false, mentionsRoom: false, replyTarget: "none",
  eventAlreadyInvoked: false, members: [], audienceComplete: true, audienceEpoch: CLAIM_EPOCH, freshness: PROVEN,
};
const publishBase: GroupPublishFacts = {
  roomId: "!room:atumplatform.com", eventId: "$event", agentUserId: "@agent:atumplatform.com",
  encrypted: false, agentMembership: "join", ownerMembership: "join",
  profileClaimed: "full", profileUsed: "full", members: [], audienceComplete: true,
  claimEpoch: CLAIM_EPOCH, audienceEpoch: CLAIM_EPOCH, freshness: PROVEN,
};
const fenceBase: GroupFenceFacts = {
  roomId: "!room:atumplatform.com", eventId: "$event", agentUserId: "@agent:atumplatform.com",
  encrypted: false, agentMembership: "join", ownerMembership: "join",
  effect: "files", invocationProfile: "full", claimEpoch: CLAIM_EPOCH, audienceEpoch: CLAIM_EPOCH,
  freshness: PROVEN,
};
const complete = (members: GroupAudienceMember[]) => ({ members, audienceComplete: true });

describe("profile derivation", () => {
  it("counts only a joined or invited human or other person's agent", () => {
    for (const kind of KINDS) {
      for (const membership of MEMBERSHIPS) {
        const person = (kind === "human" || kind === "other_agent") && (membership === "join" || membership === "invite");
        expect(countsAsAnotherPerson({ kind, membership })).toBe(person);
        expect(deriveGroupProfile(complete([member(kind, membership)])).profile).toBe(person ? "reply_only" : "full");
      }
    }
  });

  it("is a function of the live audience only: one person among many agents is enough", () => {
    const crowd = [member("owner_agent", "join", 1), member("app_bot", "join", 2), member("human", "leave", 3)];
    expect(deriveGroupProfile(complete(crowd))).toEqual({ profile: "full", others: 0, roomMode: "meeting", audienceComplete: true });
    expect(deriveGroupProfile(complete([...crowd, member("human", "invite", 4)])))
      .toEqual({ profile: "reply_only", others: 1, roomMode: "shared", audienceComplete: true });
    expect(deriveGroupProfile(complete([...crowd, member("human", "join", 4), member("other_agent", "join", 5)])).others).toBe(2);
  });

  it("rejects an audience entry that names the owner or exceeds the room bound", () => {
    expect(GroupAudienceMemberSchema.safeParse({ ...member("human", "join"), kind: "owner" }).success).toBe(false);
    const tooMany = Array.from({ length: CLOUD_GROUP_MEMBERS_MAX + 1 }, (_, index) => member("owner_agent", "join", index));
    expect(GroupProfileFactsSchema.safeParse({ roomId: claimBase.roomId, members: tooMany, audienceComplete: false }).success).toBe(false);
  });

  it("fails closed when the audience is not known to be complete: overflow, truncation, failed read", () => {
    for (const members of [[], [member("owner_agent", "join")], [member("human", "leave")], [member("human", "join")]]) {
      const result = deriveGroupProfile({ members, audienceComplete: false });
      expect(result).toMatchObject({ profile: "reply_only", roomMode: "shared", audienceComplete: false });
      expect(GroupProfileResultSchema.safeParse(result).success).toBe(true);
    }
    // the reader reports at most CLOUD_GROUP_MEMBERS_MAX entries: a full page with a person past it is incomplete
    const fullPage = Array.from({ length: CLOUD_GROUP_MEMBERS_MAX }, (_, index) => member("owner_agent", "join", index));
    expect(GroupProfileFactsSchema.safeParse({ roomId: claimBase.roomId, members: fullPage, audienceComplete: true }).success).toBe(true);
    expect(deriveGroupProfile({ members: fullPage, audienceComplete: false }).profile).toBe("reply_only");
    expect(deriveGroupProfile({ members: fullPage, audienceComplete: true }).profile).toBe("full");
  });
});

describe("admission over the whole fact space", () => {
  // 168,000 plain comparisons; the explicit timeout is headroom for a loaded CI runner, not a need.
  it("admits exactly a verified owner top-level text that mentions or replies to the agent, in a joined plain room, once per event", { timeout: 30_000 }, () => {
    const bad: string[] = [];
    let admitted = 0;
    let cases = 0;
    for (const eventAlreadyInvoked of bools) for (const encrypted of bools) for (const agentMembership of MEMBERSHIPS) for (const ownerMembership of MEMBERSHIPS)
      for (const senderKind of SENDER_KINDS) for (const senderVerified of bools) for (const eventKind of EVENT_KINDS)
        for (const mentionsAgent of bools) for (const mentionsOtherOwnAgent of bools) for (const replyTarget of REPLY_TARGETS) {
          const facts: GroupClaimFacts = {
            ...claimBase, eventAlreadyInvoked, encrypted, agentMembership, ownerMembership, senderKind, senderVerified, eventKind,
            mentionsAgent, mentionsOtherOwnAgent, replyTarget, mentionsRoom: !mentionsAgent && !mentionsOtherOwnAgent,
          };
          const outcome = decideGroupClaim(facts);
          const addressed = mentionsAgent || (!mentionsOtherOwnAgent && replyTarget === "self");
          const shouldAdmit = !eventAlreadyInvoked && !encrypted && agentMembership === "join" && ownerMembership === "join"
            && senderVerified && senderKind === "owner" && eventKind === "text" && addressed;
          const label = JSON.stringify(facts);
          if (outcome.admitted !== shouldAdmit) bad.push(`admitted ${outcome.admitted} for ${label}`);
          if (outcome.admitted) {
            admitted += 1;
            if (outcome.addressedBy !== (mentionsAgent ? "mention" : "reply")) bad.push(`addressedBy for ${label}`);
            if (outcome.claimEpoch !== CLAIM_EPOCH) bad.push(`claimEpoch for ${label}`);
          } else if (!outcome.silent) bad.push(`not silent for ${label}`);
          if (eventAlreadyInvoked && (outcome.admitted || outcome.reason !== "event_already_invoked")) bad.push(`second invocation for ${label}`);
          cases += 1;
        }
    expect(bad.slice(0, 5)).toEqual([]);
    expect(cases).toBe(2 * 2 * 5 * 5 * 5 * 2 * 7 * 2 * 2 * 6);
    expect(admitted).toBeGreaterThan(0);
  });

  it("never admits an agent sender, in any room, with any addressing", () => {
    for (const senderKind of ["owner_agent", "app_bot", "other_agent"] as const) {
      for (const members of [[], [member("human", "join")]]) {
        const outcome = decideGroupClaim({ ...claimBase, senderKind, members });
        expect(outcome).toEqual({ admitted: false, silent: true, reason: "agent_sender" });
      }
    }
  });

  it("derives the profile of an admitted turn from the live audience and records the epoch it read first", () => {
    expect(decideGroupClaim(claimBase)).toEqual({ admitted: true, addressedBy: "mention", profile: "full", claimEpoch: CLAIM_EPOCH });
    expect(decideGroupClaim({ ...claimBase, audienceEpoch: 12, members: [member("human", "invite")] }))
      .toEqual({ admitted: true, addressedBy: "mention", profile: "reply_only", claimEpoch: 12 });
  });

  it("refuses a second invocation for the same trigger event before anything else", () => {
    const outcome = decideGroupClaim({ ...claimBase, eventAlreadyInvoked: true, encrypted: true, senderKind: "human" });
    expect(outcome).toEqual({ admitted: false, silent: true, reason: "event_already_invoked" });
  });

  it("is reply_only for any admitted turn whose audience is not known to be complete (overflow)", () => {
    for (const members of [[], [member("owner_agent", "join")], [member("human", "leave")]]) {
      expect(decideGroupClaim({ ...claimBase, members, audienceComplete: false })).toMatchObject({ admitted: true, profile: "reply_only" });
    }
  });

  it("refuses an encrypted room at claim, whatever else holds", () => {
    expect(decideGroupClaim({ ...claimBase, encrypted: true })).toEqual({ admitted: false, silent: true, reason: "encrypted_room" });
  });

  it("gives a reply_only turn no capability and a full turn only its own usual ones", () => {
    const outcome = decideGroupClaim({ ...claimBase, members: [member("human", "join")] });
    const decision = groupClaimDecision(outcome, groupCapabilities(true));
    expect(GroupClaimDecisionSchema.safeParse(decision).success).toBe(true);
    if (!decision.admitted) throw new Error("expected an admitted turn");
    expect(Object.values(decision.capabilities).every((value) => value === false)).toBe(true);
    expect(decision.capabilities).toEqual(groupCapabilities(false));
    const usual = { ...groupCapabilities(true), google: false, devices: false };
    const full = groupClaimDecision(decideGroupClaim(claimBase), usual);
    if (!full.admitted) throw new Error("expected an admitted turn");
    expect(full.capabilities).toEqual(usual);
  });
});

describe("publish over the whole fact space", () => {
  const audiences: Record<string, GroupAudienceMember[]> = {
    alone: [],
    ownAgents: [member("owner_agent", "join", 1), member("app_bot", "join", 2)],
    person: [member("human", "join")],
    invitee: [member("human", "invite")],
    leftAgain: [member("human", "leave")],
  };

  it("never publishes a full run into a room that now holds another person, a tainted invocation or an unusable room", () => {
    const bad: string[] = [];
    for (const encrypted of bools) for (const agentMembership of MEMBERSHIPS) for (const ownerMembership of MEMBERSHIPS)
      for (const profileClaimed of ["full", "reply_only"] as const) for (const profileUsed of ["full", "reply_only"] as const)
        for (const audienceComplete of bools) for (const audienceEpoch of [CLAIM_EPOCH, CLAIM_EPOCH + 1, CLAIM_EPOCH + 40])
          for (const [name, members] of Object.entries(audiences)) {
            const facts: GroupPublishFacts = {
              ...publishBase, encrypted, agentMembership, ownerMembership, profileClaimed, profileUsed, members, audienceComplete, audienceEpoch,
            };
            const label = `${name} ${JSON.stringify({ encrypted, agentMembership, ownerMembership, profileClaimed, profileUsed, audienceComplete, audienceEpoch })}`;
            const decision = decideGroupPublish(facts);
            if (!GroupPublishDecisionSchema.safeParse(decision).success) bad.push(`schema ${label}`);
            if (decision.profileClaimed !== profileClaimed || decision.profileUsed !== profileUsed) bad.push(`echo ${label}`);
            const tainted = audienceEpoch > CLAIM_EPOCH;
            if (decision.tainted !== tainted) bad.push(`tainted ${label}`);
            const usable = !encrypted && agentMembership === "join" && ownerMembership === "join";
            if (!usable) { if (decision.verdict !== "withhold") bad.push(`unusable room published ${label}`); continue; }
            const shared = deriveGroupProfile({ members, audienceComplete }).profile === "reply_only";
            if (decision.verdict === "publish" && profileUsed === "full" && (shared || tainted || !audienceComplete)) bad.push(`full run published ${label}`);
            if (profileUsed === "reply_only" && decision.verdict !== "publish") bad.push(`reply_only withheld ${label}`);
            if (profileUsed === "full" && profileClaimed === "full" && !shared && !tainted && decision.verdict !== "publish") bad.push(`clean full run withheld ${label}`);
            if (profileUsed === "full" && profileClaimed === "reply_only") {
              if (decision.verdict !== "withhold" || decision.reason !== "profile_exceeds_claim" || decision.rerun !== "none") bad.push(`upgrade ${label}`);
            }
            if (decision.verdict === "withhold" && decision.reason === "profile_downgraded" && decision.rerun !== "reply_only") bad.push(`no rerun ${label}`);
          }
    expect(bad.slice(0, 5)).toEqual([]);
  });

  it("walks a person joining mid-turn: withhold, move to reply_only, rerun publishes, a replay is refused", () => {
    const claimed = decideGroupClaim(claimBase);
    expect(claimed).toMatchObject({ admitted: true, profile: "full" });
    const joined = { members: [member("human", "join")], audienceEpoch: CLAIM_EPOCH + 1 };
    const first = decideGroupPublish({ ...publishBase, ...joined });
    expect(first).toMatchObject({ verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", tainted: true });
    const rerun = decideGroupPublish({ ...publishBase, profileClaimed: "reply_only", profileUsed: "reply_only", ...joined });
    expect(rerun).toMatchObject({ verdict: "publish", profileUsed: "reply_only", profileAtPublish: "reply_only" });
    const replay = decideGroupPublish({ ...publishBase, profileClaimed: "reply_only", profileUsed: "full", ...joined });
    expect(replay).toMatchObject({ verdict: "withhold", reason: "profile_exceeds_claim", rerun: "none" });
  });

  it("taint is monotonic: a person who joined and left inside the turn still withholds the full run", () => {
    const left = { members: [member("human", "leave")], audienceEpoch: CLAIM_EPOCH + 1 };
    const decision = decideGroupPublish({ ...publishBase, ...left });
    expect(decision).toMatchObject({
      verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileAtPublish: "full", tainted: true,
    });
    // an owner's own agent joining also advances the epoch: fail closed, no classification consulted
    expect(decideGroupPublish({ ...publishBase, members: [member("owner_agent", "join")], audienceEpoch: CLAIM_EPOCH + 1 }))
      .toMatchObject({ verdict: "withhold", reason: "profile_downgraded" });
  });

  it("never upgrades a reply_only turn when the person leaves", () => {
    const decision = decideGroupPublish({ ...publishBase, profileClaimed: "reply_only", profileUsed: "reply_only", members: [] });
    expect(decision).toMatchObject({ verdict: "publish", profileUsed: "reply_only", profileAtPublish: "full" });
    const sneaky = decideGroupPublish({ ...publishBase, profileClaimed: "reply_only", profileUsed: "full", members: [] });
    expect(sneaky).toMatchObject({ verdict: "withhold", reason: "profile_exceeds_claim" });
  });

  it("withholds a full run whose audience is not known to be complete, and still lets reply_only publish", () => {
    expect(decideGroupPublish({ ...publishBase, audienceComplete: false }))
      .toMatchObject({ verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileAtPublish: "reply_only", tainted: false });
    expect(decideGroupPublish({ ...publishBase, audienceComplete: false, profileClaimed: "reply_only", profileUsed: "reply_only" }))
      .toMatchObject({ verdict: "publish" });
  });

  it("refuses facts whose epoch went backwards", () => {
    expect(GroupPublishFactsSchema.safeParse({ ...publishBase, claimEpoch: 9, audienceEpoch: 8 }).success).toBe(false);
    expect(GroupFenceFactsSchema.safeParse({ ...fenceBase, claimEpoch: 9, audienceEpoch: 8 }).success).toBe(false);
  });
});

describe("the audience fence before every authority-bearing effect", () => {
  // An independent oracle, written the long way round, to compare the reference against.
  const oracle = (f: GroupFenceFacts) => {
    if (f.encrypted) return "halt:encrypted_room";
    if (f.agentMembership !== "join") return "halt:agent_not_member";
    if (f.ownerMembership !== "join") return "halt:owner_not_member";
    if (f.invocationProfile === "reply_only") return "halt:profile_reply_only";
    if (f.audienceEpoch !== f.claimEpoch) return "halt:audience_changed";
    if (f.freshness.source === "authoritative") return "proceed";
    if (f.freshness.observedStreamPosition === null || f.freshness.factsStreamPosition === null) return "halt:membership_unknown";
    return f.freshness.factsStreamPosition >= f.freshness.observedStreamPosition ? "proceed" : "halt:membership_lagging";
  };
  const name = (d: ReturnType<typeof decideGroupFence>) => (d.verdict === "proceed" ? "proceed" : `halt:${d.reason}`);

  // freshness evidence: level, facts ahead, one behind, far behind, each side unknown, both unknown, the first position, an authoritative read
  const FRESHNESS: readonly GroupFreshness[] = [
    projected(5_000, 5_000), projected(5_000, 5_200), projected(5_000, 4_999), projected(5_000, 0), projected(null, 5_000),
    projected(5_000, null), projected(null, null), projected(0, 0), AUTHORITATIVE,
  ];
  const RERUN_REPLY_ONLY = new Set(["audience_changed", "membership_lagging", "membership_unknown"]);

  it("matches the oracle over rooms, invocation profiles, epochs, stream positions, child runs and every capability", () => {
    const bad: string[] = [];
    let cases = 0;
    for (const encrypted of bools) for (const agentMembership of MEMBERSHIPS) for (const ownerMembership of MEMBERSHIPS)
      for (const invocationProfile of ["full", "reply_only"] as const) for (const audienceEpoch of [CLAIM_EPOCH, CLAIM_EPOCH + 1, CLAIM_EPOCH + 9])
        for (const freshness of FRESHNESS) for (const childRunId of [undefined, "child-0001"])
          for (const effect of CLOUD_GROUP_CAPABILITIES) {
            const facts: GroupFenceFacts = {
              ...fenceBase, encrypted, agentMembership, ownerMembership, invocationProfile, audienceEpoch, effect,
              freshness, ...(childRunId === undefined ? {} : { childRunId }),
            };
            const decision = decideGroupFence(facts);
            if (!GroupFenceDecisionSchema.safeParse(decision).success) bad.push(`schema ${JSON.stringify(facts)}`);
            if (name(decision) !== oracle(facts)) bad.push(`${name(decision)} != ${oracle(facts)} for ${JSON.stringify(facts)}`);
            if (decision.verdict === "halt" && decision.rerun !== (RERUN_REPLY_ONLY.has(decision.reason) ? "reply_only" : "none")) bad.push(`rerun ${JSON.stringify(facts)}`);
            // the decision is the invocation's: a child's request is answered exactly as the parent's would be
            if (!isDeepStrictEqual(decision, decideGroupFence({ ...facts, childRunId: undefined }))) bad.push(`child differs ${JSON.stringify(facts)}`);
            cases += 1;
          }
    expect(bad.slice(0, 5)).toEqual([]);
    expect(cases).toBe(2 * 5 * 5 * 2 * 3 * FRESHNESS.length * 2 * CLOUD_GROUP_CAPABILITIES.length);
  });

  it("never proceeds unless the facts are provably at or after the fence request's stream position", () => {
    for (const freshness of FRESHNESS) {
      const decision = decideGroupFence({ ...fenceBase, freshness });
      const fresh = freshness.source === "authoritative"
        || (freshness.observedStreamPosition !== null && freshness.factsStreamPosition !== null && freshness.factsStreamPosition >= freshness.observedStreamPosition);
      expect(decision.verdict === "proceed", JSON.stringify(freshness)).toBe(fresh);
      if (!fresh) expect(decision).toMatchObject({ verdict: "halt", rerun: "reply_only" });
    }
    expect(decideGroupFence({ ...fenceBase, freshness: projected(5_000, 4_999) })).toEqual({ verdict: "halt", reason: "membership_lagging", rerun: "reply_only" });
    expect(decideGroupFence({ ...fenceBase, freshness: projected(null, 5_000) })).toEqual({ verdict: "halt", reason: "membership_unknown", rerun: "reply_only" });
    // a join the lagging projector already shows is conclusive: the epoch only grows
    expect(decideGroupFence({ ...fenceBase, audienceEpoch: CLAIM_EPOCH + 1, freshness: projected(5_000, 4_000) }))
      .toEqual({ verdict: "halt", reason: "audience_changed", rerun: "reply_only" });
  });

  it("fences every capability, reads of private context included, and the pack carries a fixture for each", () => {
    expect(GroupCapabilitySchema.options).toEqual([...CLOUD_GROUP_CAPABILITIES]);
    const files = new Set(contract.fixtures.map((fixture) => fixture.file));
    for (const effect of CLOUD_GROUP_CAPABILITIES) {
      expect(files.has(`fixtures/fence.request.${effect}.json`), effect).toBe(true);
      expect(files.has(`fixtures/fence.scenario.halt-${effect}-after-join.json`), effect).toBe(true);
    }
  });

  // The controller loop the contract describes, modelled over the pure decisions: ask the fence before
  // each effect, halt and rerun reply_only on a downgrade, ask the publish gate at the end.
  function runTurn(plan: { effects: GroupFenceFacts["effect"][]; joinsBefore: number | null; leavesBeforePublish: boolean }) {
    let epoch = CLAIM_EPOCH;
    let profile: "full" | "reply_only" = "full";
    const ran: string[] = [];
    const refused: string[] = [];
    for (const [index, effect] of plan.effects.entries()) {
      if (plan.joinsBefore === index) epoch += 1;
      const fence = decideGroupFence({ ...fenceBase, effect, invocationProfile: profile, audienceEpoch: epoch });
      if (fence.verdict === "proceed") { ran.push(effect); continue; }
      refused.push(effect);
      profile = invocationProfileAfterFence(profile, fence); // the platform moves the invocation atomically
      break; // runs nothing more at full power
    }
    if (plan.joinsBefore !== null && plan.joinsBefore >= plan.effects.length) epoch += 1; // join after the last effect
    const members = plan.joinsBefore === null ? [] : [member("human", plan.leavesBeforePublish ? "leave" : "join")];
    const publish = decideGroupPublish({ ...publishBase, profileClaimed: "full", profileUsed: "full", members, audienceEpoch: epoch });
    return { ran, refused, profile, publish };
  }

  it("a join between tool calls refuses the next tool and nothing after it runs", () => {
    const result = runTurn({ effects: ["files", "terminal", "messaging"], joinsBefore: 1, leavesBeforePublish: false });
    expect(result.ran).toEqual(["files"]);
    expect(result.refused).toEqual(["terminal"]);
    expect(result.profile).toBe("reply_only");
    expect(result.publish).toMatchObject({ verdict: "withhold", rerun: "reply_only" });
  });

  it("a join during a long tool call lets that call finish, refuses the following one and the publish", () => {
    // the join lands while the terminal call runs; the next effect, a message to another room, is refused
    const result = runTurn({ effects: ["files", "terminal", "messaging"], joinsBefore: 2, leavesBeforePublish: false });
    expect(result.ran).toEqual(["files", "terminal"]);
    expect(result.refused).toEqual(["messaging"]);
    expect(result.publish).toMatchObject({ verdict: "withhold", reason: "profile_downgraded" });
  });

  it("a join after the last effect is still caught at publish, joined-and-left included", () => {
    const stays = runTurn({ effects: ["files"], joinsBefore: 5, leavesBeforePublish: false });
    expect(stays.refused).toEqual([]);
    expect(stays.publish).toMatchObject({ verdict: "withhold", reason: "profile_downgraded" });
    const leaves = runTurn({ effects: ["files"], joinsBefore: 5, leavesBeforePublish: true });
    expect(leaves.publish).toMatchObject({ verdict: "withhold", reason: "profile_downgraded", profileAtPublish: "full", tainted: true });
  });

  it("an undisturbed turn runs every effect and publishes", () => {
    const result = runTurn({ effects: ["memoryRead", "files", "terminal"], joinsBefore: null, leavesBeforePublish: false });
    expect(result.ran).toEqual(["memoryRead", "files", "terminal"]);
    expect(result.publish).toMatchObject({ verdict: "publish", profileUsed: "full", tainted: false });
  });

  it("effects that completed before the join stay in scope: the fence decides only what comes next", () => {
    const result = runTurn({ effects: ["devices", "terminal", "google"], joinsBefore: 2, leavesBeforePublish: false });
    expect(result.ran).toEqual(["devices", "terminal"]);
  });

  it("a reply_only invocation has no effect to fence", () => {
    for (const effect of CLOUD_GROUP_CAPABILITIES) {
      expect(decideGroupFence({ ...fenceBase, effect, invocationProfile: "reply_only" }))
        .toEqual({ verdict: "halt", reason: "profile_reply_only", rerun: "none" });
    }
  });
});

describe("fence freshness: a lagging projector cannot let a run proceed", () => {
  it("a projector that has not caught up halts the fence instead of proceeding on stale facts", () => {
    // the room is at position 5000 when the fence is called; the projector has only applied up to 4990 and shows no join
    const lagging = decideGroupFence({ ...fenceBase, freshness: projected(5_000, 4_990) });
    expect(lagging).toEqual({ verdict: "halt", reason: "membership_lagging", rerun: "reply_only" });
    // once it has caught up it either shows the join (audience_changed) or proves nothing happened (proceed)
    expect(decideGroupFence({ ...fenceBase, freshness: projected(5_000, 5_000) })).toMatchObject({ verdict: "proceed" });
    expect(decideGroupFence({ ...fenceBase, freshness: projected(5_000, 5_000), audienceEpoch: CLAIM_EPOCH + 1 }))
      .toMatchObject({ verdict: "halt", reason: "audience_changed" });
  });

  it("an unknown position halts: lag it cannot measure, a failed read, no position at all", () => {
    for (const freshness of [projected(null, 5_000), projected(5_000, null), projected(null, null)]) {
      expect(decideGroupFence({ ...fenceBase, freshness })).toEqual({ verdict: "halt", reason: "membership_unknown", rerun: "reply_only" });
    }
  });

  it("the halt moves the invocation to reply_only, so a later fence with fresh facts still halts", () => {
    const halt = decideGroupFence({ ...fenceBase, freshness: projected(5_000, 4_000) });
    const profile = invocationProfileAfterFence("full", halt);
    expect(profile).toBe("reply_only");
    expect(decideGroupFence({ ...fenceBase, invocationProfile: profile })).toEqual({ verdict: "halt", reason: "profile_reply_only", rerun: "none" });
    expect(invocationProfileAfterFence("full", { verdict: "proceed", profile: "full" })).toBe("full");
    expect(invocationProfileAfterFence("reply_only", { verdict: "proceed", profile: "full" })).toBe("reply_only");
  });
});

describe("one freshness rule for the claim, the publish gate and the fence", () => {
  const CASES: ReadonlyArray<{ freshness: GroupFreshness; verdict: "fresh" | "lagging" | "unknown" }> = [
    { freshness: projected(5_000, 5_000), verdict: "fresh" },
    { freshness: projected(5_000, 5_200), verdict: "fresh" },
    { freshness: projected(0, 0), verdict: "fresh" },
    { freshness: AUTHORITATIVE, verdict: "fresh" },
    { freshness: projected(5_000, 4_999), verdict: "lagging" },
    { freshness: projected(5_000, 0), verdict: "lagging" },
    { freshness: projected(null, 5_000), verdict: "unknown" },
    { freshness: projected(5_000, null), verdict: "unknown" },
    { freshness: projected(null, null), verdict: "unknown" },
  ];
  const clean = (freshness: GroupFreshness) => ({
    claim: groupClaimDecision(decideGroupClaim({ ...claimBase, freshness }), groupCapabilities(true)),
    publish: decideGroupPublish({ ...publishBase, freshness }),
    fence: decideGroupFence({ ...fenceBase, freshness }),
  });

  it("classifies the evidence once: an authoritative read or caught-up positions are fresh, behind is lagging, a null position is unknown", () => {
    for (const { freshness, verdict } of CASES) {
      expect(GroupFreshnessSchema.safeParse(freshness).success).toBe(true);
      expect(groupFreshness(freshness), JSON.stringify(freshness)).toBe(verdict);
    }
    expect(GroupFreshnessSchema.safeParse({ source: "authoritative", observedStreamPosition: 1, factsStreamPosition: 1 }).success).toBe(false);
    expect(GroupFreshnessSchema.safeParse({ source: "cache", observedStreamPosition: 1, factsStreamPosition: 1 }).success).toBe(false);
    expect(GroupFreshnessSchema.safeParse(projected(1, -1)).success).toBe(false);
  });

  it("all three gates agree: on an otherwise empty room, full powers iff the facts are proven fresh", () => {
    for (const { freshness, verdict } of CASES) {
      const fresh = verdict === "fresh";
      const { claim, publish, fence } = clean(freshness);
      expect(claim.admitted && claim.profile === "full", `claim ${JSON.stringify(freshness)}`).toBe(fresh);
      expect(publish.verdict === "publish", `publish ${JSON.stringify(freshness)}`).toBe(fresh);
      expect(fence.verdict === "proceed", `fence ${JSON.stringify(freshness)}`).toBe(fresh);
    }
  });

  it("a claim on lagging or unknown facts is admitted reply_only with every switch off, and still records the epoch", () => {
    for (const { freshness, verdict } of CASES.filter((item) => item.verdict !== "fresh")) {
      const outcome = decideGroupClaim({ ...claimBase, freshness, audienceEpoch: 12 });
      expect(outcome, verdict).toEqual({ admitted: true, addressedBy: "mention", profile: "reply_only", claimEpoch: 12 });
      const wire = groupClaimDecision(outcome, groupCapabilities(true));
      expect(wire).toMatchObject({ profile: "reply_only", flags: { shared_room: true, reply_only: true }, capabilities: groupCapabilities(false) });
    }
    // freshness never reaches the ignore stages: an unaddressed message stays silent either way
    expect(decideGroupClaim({ ...claimBase, freshness: projected(5_000, 4_000), mentionsAgent: false }))
      .toEqual({ admitted: false, silent: true, reason: "not_addressed" });
  });

  it("a publish on lagging or unknown facts withholds the full run and reruns reply_only, but a reply_only run still publishes", () => {
    for (const { freshness, verdict } of CASES.filter((item) => item.verdict !== "fresh")) {
      expect(decideGroupPublish({ ...publishBase, freshness }), verdict)
        .toEqual({ verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileClaimed: "full", profileUsed: "full", profileAtPublish: "reply_only", tainted: false });
      expect(decideGroupPublish({ ...publishBase, freshness, profileClaimed: "reply_only", profileUsed: "reply_only" }), verdict)
        .toMatchObject({ verdict: "publish", profileUsed: "reply_only", profileAtPublish: "reply_only" });
    }
  });

  it("an authoritative read proves freshness without positions, and cannot hide a person or an incomplete audience", () => {
    expect(clean(AUTHORITATIVE).claim).toMatchObject({ admitted: true, profile: "full" });
    expect(clean(AUTHORITATIVE).publish).toMatchObject({ verdict: "publish", profileAtPublish: "full" });
    const person = [member("human", "join")];
    expect(decideGroupClaim({ ...claimBase, freshness: AUTHORITATIVE, members: person })).toMatchObject({ profile: "reply_only" });
    expect(decideGroupClaim({ ...claimBase, freshness: AUTHORITATIVE, audienceComplete: false })).toMatchObject({ profile: "reply_only" });
    expect(decideGroupPublish({ ...publishBase, freshness: AUTHORITATIVE, members: person, audienceEpoch: CLAIM_EPOCH + 1 }))
      .toMatchObject({ verdict: "withhold", reason: "profile_downgraded", tainted: true });
  });

  it("freshness decides only the profile: the room and the epoch rules keep their order", () => {
    const lagging = projected(5_000, 4_000);
    expect(decideGroupPublish({ ...publishBase, freshness: lagging, encrypted: true })).toMatchObject({ verdict: "withhold", reason: "encrypted_room", rerun: "none" });
    expect(decideGroupFence({ ...fenceBase, freshness: lagging, audienceEpoch: CLAIM_EPOCH + 1 })).toMatchObject({ reason: "audience_changed" });
    expect(decideGroupFence({ ...fenceBase, freshness: lagging, invocationProfile: "reply_only" })).toMatchObject({ reason: "profile_reply_only" });
  });

  it("the facts of every gate carry the evidence, and the responses refuse a full decision on unproven freshness", () => {
    for (const facts of [claimBase, publishBase, fenceBase]) {
      expect(GroupFreshnessSchema.safeParse(facts.freshness).success).toBe(true);
    }
    const { freshness: _c, ...claimNoFreshness } = claimBase;
    const { freshness: _p, ...publishNoFreshness } = publishBase;
    const { freshness: _f, ...fenceNoFreshness } = fenceBase;
    expect(GroupClaimFactsSchema.safeParse(claimNoFreshness).success).toBe(false);
    expect(GroupPublishFactsSchema.safeParse(publishNoFreshness).success).toBe(false);
    expect(GroupFenceFactsSchema.safeParse(fenceNoFreshness).success).toBe(false);

    const envelope = { invocationId: "6f1d0a52-9a3c-4b7e-8d21-0c4e5f7a9b13", membershipReadAt: 1_000, decidedAt: 1_040 };
    const full = groupClaimDecision({ admitted: true, addressedBy: "mention", profile: "full", claimEpoch: CLAIM_EPOCH }, groupCapabilities(true));
    for (const { freshness, verdict } of CASES) {
      const accepted = GroupClaimResponseSchema.safeParse({ ...full, ...envelope, freshness }).success;
      expect(accepted, `claim response ${verdict} ${JSON.stringify(freshness)}`).toBe(verdict === "fresh");
    }
    const publishFull = decideGroupPublish(publishBase);
    for (const { freshness, verdict } of CASES) {
      const body = { ...publishFull, ...envelope, claimEpoch: CLAIM_EPOCH, audienceEpoch: CLAIM_EPOCH, freshness };
      expect(GroupPublishResponseSchema.safeParse(body).success, `publish response ${verdict}`).toBe(verdict === "fresh");
    }
  });
});

describe("delegated child work asks the same fence", () => {
  const scope = { roomId: "!room:atumplatform.com", eventId: "$event", agentUserId: "@agent:atumplatform.com" };
  const INVOCATION = "6f1d0a52-9a3c-4b7e-8d21-0c4e5f7a9b13";

  // The platform side of the model: one invocation state, answered by decideGroupFence, moved atomically on a downgrade.
  function platform(initial: { epoch: number; profile: GroupProfile; observed: number | null; facts: number | null }) {
    const state = { ...initial };
    const asked: string[] = [];
    const ask = (request: ReturnType<typeof groupFenceRequest>): GroupFenceDecision => {
      expect(request.invocationId, "a child asks under the parent's invocation").toBe(INVOCATION);
      asked.push(request.childRunId === undefined ? "parent" : request.childRunId);
      const decision = decideGroupFence({
        ...fenceBase, effect: request.effect, invocationProfile: state.profile, audienceEpoch: state.epoch,
        freshness: projected(state.observed, state.facts),
      });
      state.profile = invocationProfileAfterFence(state.profile, decision);
      return decision;
    };
    return { state, asked, ask };
  }

  it("a child inherits the parent's invocation, profile and claim epoch and marks its requests", () => {
    const parent = startGroupRun(INVOCATION, "full", CLAIM_EPOCH);
    const child = startGroupChildRun(parent, "child-0001");
    expect(child).toMatchObject({ invocationId: INVOCATION, profile: "full", claimEpoch: CLAIM_EPOCH, childRunId: "child-0001", halted: false });
    expect(groupFenceRequest(parent, scope, "files")).toEqual({ invocationId: INVOCATION, ...scope, effect: "files" });
    expect(groupFenceRequest(child, scope, "files")).toEqual({ invocationId: INVOCATION, ...scope, effect: "files", childRunId: "child-0001" });
    expect(GroupFenceRequestSchema.safeParse(groupFenceRequest(child, scope, "terminal")).success).toBe(true);
    // a child of a reply_only (or already halted) run is reply_only
    expect(startGroupChildRun(startGroupRun(INVOCATION, "reply_only", CLAIM_EPOCH), "child-0002").profile).toBe("reply_only");
    expect(startGroupChildRun({ ...parent, halted: true }, "child-0003")).toMatchObject({ profile: "reply_only", halted: true });
  });

  it("a child effect after a join is refused, whichever capability it uses", () => {
    for (const effect of CLOUD_GROUP_CAPABILITIES) {
      const { ask } = platform({ epoch: CLAIM_EPOCH + 1, profile: "full", observed: 5_000, facts: 5_000 });
      const child = startGroupChildRun(startGroupRun(INVOCATION, "full", CLAIM_EPOCH), "child-0001");
      const result = guardGroupEffect(child, scope, effect, ask);
      expect(result.allowed, effect).toBe(false);
      expect(result.decision).toEqual({ verdict: "halt", reason: "audience_changed", rerun: "reply_only" });
      expect(result.run.halted).toBe(true);
    }
  });

  it("a child of a reply_only invocation is refused", () => {
    for (const effect of CLOUD_GROUP_CAPABILITIES) {
      const { ask } = platform({ epoch: CLAIM_EPOCH, profile: "reply_only", observed: 5_000, facts: 5_000 });
      const child = startGroupChildRun(startGroupRun(INVOCATION, "reply_only", CLAIM_EPOCH), "child-0001");
      expect(guardGroupEffect(child, scope, effect, ask)).toMatchObject({ allowed: false, decision: { verdict: "halt", reason: "profile_reply_only" } });
    }
  });

  it("an undisturbed child runs; it asks the fence every time, and so does its own child", () => {
    const { ask, asked } = platform({ epoch: CLAIM_EPOCH, profile: "full", observed: 5_000, facts: 5_000 });
    const child = startGroupChildRun(startGroupRun(INVOCATION, "full", CLAIM_EPOCH), "child-0001");
    const grandchild = startGroupChildRun(child, "child-0002");
    expect(guardGroupEffect(child, scope, "files", ask).allowed).toBe(true);
    expect(guardGroupEffect(child, scope, "terminal", ask).allowed).toBe(true);
    expect(guardGroupEffect(grandchild, scope, "web", ask).allowed).toBe(true);
    expect(asked).toEqual(["child-0001", "child-0001", "child-0002"]);
  });

  it("a downgrade halts the parent and every child, even after the projector catches up", () => {
    // the parent's fence lags the room: halt, and the invocation moves to reply_only
    const world = platform({ epoch: CLAIM_EPOCH, profile: "full", observed: 5_000, facts: 4_000 });
    const parent = startGroupRun(INVOCATION, "full", CLAIM_EPOCH);
    const first = startGroupChildRun(parent, "child-0001");
    const second = startGroupChildRun(parent, "child-0002");
    const halted = guardGroupEffect(parent, scope, "files", world.ask);
    expect(halted).toMatchObject({ allowed: false, decision: { reason: "membership_lagging", rerun: "reply_only" } });
    expect(halted.run.halted).toBe(true);
    // the projector now reads fresh and shows nothing, but every other run of the invocation is refused
    world.state.facts = 5_000;
    for (const run of [first, second]) {
      expect(guardGroupEffect(run, scope, "terminal", world.ask)).toMatchObject({ allowed: false, decision: { verdict: "halt", reason: "profile_reply_only" } });
    }
    // a child spawned after the halt is reply_only from the start, and the halted parent asks nothing
    expect(startGroupChildRun(halted.run, "child-0003").profile).toBe("reply_only");
    expect(guardGroupEffect(halted.run, scope, "files", world.ask).decision).toBeNull();
    // the rerun is a reply_only run under the same invocation: its children are refused too
    const rerunChild = startGroupChildRun(startGroupRun(INVOCATION, "reply_only", CLAIM_EPOCH), "child-0004");
    expect(guardGroupEffect(rerunChild, scope, "delegation", world.ask).allowed).toBe(false);
  });

  it("a tainted invocation's child is refused even after the person left", () => {
    // taint is the epoch: the person has left, but the epoch stays advanced, so the child halts
    const { ask } = platform({ epoch: CLAIM_EPOCH + 1, profile: "full", observed: 5_000, facts: 5_000 });
    const child = startGroupChildRun(startGroupRun(INVOCATION, "full", CLAIM_EPOCH), "child-0001");
    expect(guardGroupEffect(child, scope, "messaging", ask)).toMatchObject({ allowed: false, decision: { reason: "audience_changed" } });
  });

  it("a child never claims: the trigger event already holds the parent's invocation", () => {
    expect(decideGroupClaim({ ...claimBase, eventAlreadyInvoked: true })).toEqual({ admitted: false, silent: true, reason: "event_already_invoked" });
  });
});

describe("idempotent replay", () => {
  const room = "!room:atumplatform.com";
  const request = { invocationId: "6f1d0a52-9a3c-4b7e-8d21-0c4e5f7a9b13", roomId: room, eventId: "$event", agentUserId: "@agent:atumplatform.com", profileUsed: "full" };

  it("returns the SAME stored downgrade, rerun instruction included, even after the room changed again", () => {
    const store = createGroupDecisionStore<ReturnType<typeof decideGroupPublish>>();
    const key = groupRequestKey("publish", request);
    const first = replayGroupDecision(store, key, () => decideGroupPublish({ ...publishBase, members: [member("human", "join")], audienceEpoch: CLAIM_EPOCH + 1 }));
    expect(first).toMatchObject({ verdict: "withhold", reason: "profile_downgraded", rerun: "reply_only", profileAtPublish: "reply_only" });
    // the person leaves; a fresh computation would now say profileAtPublish: "full"
    const recomputed = decideGroupPublish({ ...publishBase, members: [], audienceEpoch: CLAIM_EPOCH + 1 });
    expect(recomputed).not.toEqual(first);
    const retry = replayGroupDecision(store, key, () => recomputed);
    expect(retry).toBe(first);
    expect(retry).toMatchObject({ rerun: "reply_only" });
  });

  it("keys a request by its own fields: a different profileUsed is a different request", () => {
    expect(groupRequestKey("publish", request)).toBe(groupRequestKey("publish", { ...request }));
    expect(groupRequestKey("publish", request)).not.toBe(groupRequestKey("publish", { ...request, profileUsed: "reply_only" }));
    expect(groupRequestKey("publish", request)).not.toBe(groupRequestKey("fence", request));
  });

  it("stores a halt but asks the fence afresh after a proceed", () => {
    const store = createGroupDecisionStore<ReturnType<typeof decideGroupFence>>();
    const key = groupRequestKey("fence", { ...request, effect: "files" });
    expect(replayGroupDecision(store, key, () => decideGroupFence(fenceBase))).toMatchObject({ verdict: "proceed" });
    // the same request again after a join: the previous proceed must NOT be replayed
    const halted = replayGroupDecision(store, key, () => decideGroupFence({ ...fenceBase, audienceEpoch: CLAIM_EPOCH + 1 }));
    expect(halted).toMatchObject({ verdict: "halt", reason: "audience_changed" });
    expect(replayGroupDecision(store, key, () => decideGroupFence(fenceBase))).toBe(halted);
  });

  it("stores a claim: a retry after the room changed cannot upgrade it", () => {
    const store = createGroupDecisionStore<ReturnType<typeof groupClaimDecision>>();
    const key = groupRequestKey("claim", { invocationId: request.invocationId, roomId: room, eventId: "$event", agentUserId: request.agentUserId });
    const usual = groupCapabilities(true);
    const first = replayGroupDecision(store, key, () => groupClaimDecision(decideGroupClaim({ ...claimBase, members: [member("human", "join")] }), usual));
    const retry = replayGroupDecision(store, key, () => groupClaimDecision(decideGroupClaim(claimBase), usual));
    expect(retry).toBe(first);
    expect(retry).toMatchObject({ profile: "reply_only" });
  });

  it("keys a child's fence request separately from the parent's", () => {
    const parentKey = groupRequestKey("fence", { ...request, effect: "files" });
    expect(groupRequestKey("fence", { ...request, effect: "files", childRunId: "child-0001" })).not.toBe(parentKey);
    expect(groupRequestKey("fence", { ...request, effect: "files", childRunId: "child-0001" }))
      .not.toBe(groupRequestKey("fence", { ...request, effect: "files", childRunId: "child-0002" }));
  });

  describe("atomic insert-if-absent", () => {
    const claimedPublish = () => decideGroupPublish(publishBase); // computed at epoch 7: publishes
    const downgradedPublish = () => decideGroupPublish({ ...publishBase, members: [member("human", "join")], audienceEpoch: CLAIM_EPOCH + 1 }); // epoch 8: withhold
    const key = groupRequestKey("publish", request);

    // Everything a racing pair must satisfy, for any store: both miss, compute across an epoch change, and agree.
    function racersAgree(store: GroupDecisionStore<ReturnType<typeof decideGroupPublish>>): boolean {
      let first: ReturnType<typeof decideGroupPublish> | undefined;
      const second = replayGroupDecision(store, key, () => {
        // the first request ran its whole replay between the second one's lookup (a miss) and its compute
        first = replayGroupDecision(store, key, claimedPublish);
        return downgradedPublish(); // the epoch has changed since: the second request computes a different decision
      });
      return first !== undefined && first === second && store.get(key) === first;
    }

    it("two concurrent misses across an epoch change return the same decision: the first writer's", () => {
      const store = createGroupDecisionStore<ReturnType<typeof decideGroupPublish>>();
      expect(claimedPublish()).not.toEqual(downgradedPublish());
      expect(racersAgree(store)).toBe(true);
      expect(store.get(key)).toMatchObject({ verdict: "publish", tainted: false });
    });

    it("the loser's stored row is the winner's whichever kind of decision wins", () => {
      const store = createGroupDecisionStore<ReturnType<typeof decideGroupPublish>>();
      let winner: ReturnType<typeof decideGroupPublish> | undefined;
      const loser = replayGroupDecision(store, key, () => {
        winner = replayGroupDecision(store, key, downgradedPublish);
        return claimedPublish();
      });
      expect(loser).toBe(winner);
      expect(loser).toMatchObject({ verdict: "withhold", rerun: "reply_only" });
    });

    it("a last-writer-wins store fails the same check (the check can tell)", () => {
      const rows = new Map<string, ReturnType<typeof decideGroupPublish>>();
      const lastWriterWins: GroupDecisionStore<ReturnType<typeof decideGroupPublish>> = {
        get: (k) => rows.get(k),
        getOrCreate(k, candidate) { rows.set(k, candidate); return candidate; },
      };
      expect(racersAgree(lastWriterWins)).toBe(false);
    });

    it("never stores a fence proceed, but stores every halt the same atomic way", () => {
      const store = createGroupDecisionStore<GroupFenceDecision>();
      const fenceKey = groupRequestKey("fence", { ...request, effect: "files" });
      expect(replayGroupDecision(store, fenceKey, () => decideGroupFence(fenceBase))).toMatchObject({ verdict: "proceed" });
      expect(store.get(fenceKey)).toBeUndefined();
      let winner: GroupFenceDecision | undefined;
      const loser = replayGroupDecision(store, fenceKey, () => {
        winner = replayGroupDecision(store, fenceKey, () => decideGroupFence({ ...fenceBase, freshness: projected(5_000, 1) }));
        return decideGroupFence({ ...fenceBase, audienceEpoch: CLAIM_EPOCH + 1 });
      });
      expect(loser).toBe(winner);
      expect(loser).toMatchObject({ reason: "membership_lagging" });
    });
  });
});

describe("one invocation per trigger event, and billing", () => {
  const A = "6f1d0a52-9a3c-4b7e-8d21-0c4e5f7a9b13";
  const B = "a3c9e1f4-5b7d-4e2a-9c10-7d8e6f5a4b32";
  const step = (from: string, to: string, event: string, invocationId = A) => ({ from, to, event, invocationId });
  const trace = (steps: ReturnType<typeof step>[]) => GroupTurnTraceSchema.parse({ invocationId: A, eventId: "$event", steps });

  it("the rerun keeps the invocation id; a second invocation is an illegal trace", () => {
    const rerun = [step("offered", "claimed_full", "claim_full"), step("claimed_full", "claimed_reply_only", "fence_downgrade"), step("claimed_reply_only", "published_reply_only", "publish_reply_only")];
    expect(isLegalGroupTurnTrace(trace(rerun))).toBe(true);
    expect(isLegalGroupTurnTrace(trace(rerun.map((item, index) => (index === 2 ? { ...item, invocationId: B } : item))))).toBe(false);
    expect(isLegalGroupTurnTrace(trace([step("offered", "claimed_full", "claim_full"), step("claimed_full", "claimed_reply_only", "fence_downgrade", B)]))).toBe(false);
    // even with a legal chain of edges, the ids decide
    expect(isLegalGroupTurn(rerun)).toBe(true);
  });

  it("charges what was consumed: the aborted full attempt plus the rerun, once per request id", () => {
    const facts = GroupBillingFactsSchema.parse({
      invocationId: A, abortedFull: { requestId: "req-full-0001", usedMicroProtons: 1200 },
      rerun: { requestId: "req-rerun-0001", usedMicroProtons: 300 }, identicalRetries: 4,
    });
    expect(settleGroupTurn(facts)).toEqual({ chargedMicroProtons: 1500 });
    expect(settleGroupTurn({ ...facts, identicalRetries: 0 })).toEqual({ chargedMicroProtons: 1500 });
    expect(GroupBillingFactsSchema.safeParse({ ...facts, rerun: { ...facts.rerun, requestId: facts.abortedFull.requestId } }).success).toBe(false);
  });
});

describe("encrypted rooms stay refused at every gate", () => {
  it("claim, fence and publish all refuse an encrypted room", () => {
    expect(decideGroupClaim({ ...claimBase, encrypted: true })).toMatchObject({ admitted: false, reason: "encrypted_room" });
    expect(decideGroupFence({ ...fenceBase, encrypted: true })).toMatchObject({ verdict: "halt", reason: "encrypted_room", rerun: "none" });
    expect(decideGroupPublish({ ...publishBase, encrypted: true })).toMatchObject({ verdict: "withhold", reason: "encrypted_room" });
  });
});

describe("the add-person warning", () => {
  it("warns exactly for a joined/invited person or another person's agent when earlier replies are readable", () => {
    for (const encrypted of bools) for (const ownerAgentJoined of bools)
      for (const historyVisibility of ["shared", "invited", "joined", "world_readable"] as const)
        for (const kind of KINDS) for (const membership of MEMBERSHIPS) {
          const added = member(kind, membership);
          const facts = { roomId: claimBase.roomId, historyVisibility, encrypted, ownerAgentJoined, added };
          const readable = historyVisibility === "shared" || historyVisibility === "world_readable";
          const person = (kind === "human" || kind === "other_agent") && (membership === "join" || membership === "invite");
          const result = evaluateGroupDisclosure(facts);
          expect(result.warn).toBe(!encrypted && ownerAgentJoined && readable && person);
          if (result.warn) expect(result.copyKey).toBe(CLOUD_GROUP_ADD_PERSON_WARNING_COPY_KEY);
        }
  });

  it("is consistent with the profile: a person who flips the room to reply_only always warns in a shared-history room", () => {
    const facts = { roomId: claimBase.roomId, historyVisibility: "shared" as const, encrypted: false, ownerAgentJoined: true };
    for (const kind of ["human", "other_agent"] as const) {
      const added = member(kind, "invite");
      expect(deriveGroupProfile(complete([added])).profile).toBe("reply_only");
      expect(evaluateGroupDisclosure({ ...facts, added }).warn).toBe(true);
    }
  });
});

describe("the turn state machine", () => {
  it("lets a full run be rerun as reply_only but never upgrades or publishes a full run as reply_only", () => {
    const run = (...edges: number[]) => isLegalGroupTurn(edges.map((index) => {
      const [from, to, event] = CLOUD_GROUP_TURN_TRANSITIONS[index]!;
      return { from, to, event };
    }));
    expect(run(1, 4, 7)).toBe(true); // claim full, downgrade_rerun, publish reply_only
    expect(run(1, 5, 7)).toBe(true); // claim full, fence_downgrade, publish reply_only
    expect(run(2, 8)).toBe(true); // reply_only withheld
    expect(isLegalGroupTurn([{ from: "offered", to: "claimed_reply_only", event: "claim_reply_only" }, { from: "claimed_reply_only", to: "claimed_full", event: "upgrade" }])).toBe(false);
    expect(isLegalGroupTurn([{ from: "offered", to: "claimed_full", event: "claim_full" }, { from: "claimed_full", to: "published_reply_only", event: "publish_reply_only" }])).toBe(false);
    expect(isLegalGroupTurn([{ from: "offered", to: "claimed_reply_only", event: "claim_reply_only" }, { from: "claimed_reply_only", to: "claimed_reply_only", event: "fence_downgrade" }])).toBe(false);
    expect(isLegalGroupTurn([])).toBe(false);
  });
});

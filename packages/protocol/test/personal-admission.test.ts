import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { AgentHomeAuthorityCaseSchema, AgentHomePlacementRecordSchema } from "../src/agent-home-placement.js";
import { AgentHomeOwnerPlacementSnapshotSchema } from "../src/agent-placement-connection.js";
import { HelloSchema, LEDGER_STATES } from "../src/device-service.js";
import { ScopedWorkRequest } from "../src/scoped-work.js";
import { WorkPhoneCapabilityEntrySchema } from "../src/work-phone.js";
import {
  PERSONAL_ADMISSION_PROFILE, PersonalHostSchema, PersonalCheckSchema, PersonalDecisionSchema,
  PersonalAdmissionFactsSchema, decidePersonalAdmission,
} from "../src/personal-admission.js";

const root = new URL("../../../spec/", import.meta.url);
const read = (path: string) => readFileSync(new URL(path, root), "utf8");
const json = (path: string): unknown => JSON.parse(read(path));
const pack = "personal-admission/v1/";
const vector = (name: string) => json(pack + "fixtures/" + name + ".json");
const home = (name: string) => json("agent-home/v2.5/fixtures/" + name + ".json");
const hash = (bytes: string) => createHash("sha256").update(bytes).digest("hex");
const schemas = { host: PersonalHostSchema, check: PersonalCheckSchema, decision: PersonalDecisionSchema };
const contract = json(pack + "contract.json") as {
  dependencies: { path: string; sha256: string }[];
  fixtures: { message: keyof typeof schemas; file: string; expect: string }[];
};

function example(phase = "launch") {
  const host = PersonalHostSchema.parse(vector("host"));
  const check = PersonalCheckSchema.parse(vector(phase));
  const placement = AgentHomePlacementRecordSchema.parse(home("placement.record.mac"));
  if (placement.location.kind !== "mac") throw new Error("expected Mac");
  const { presented, trusted } = AgentHomeAuthorityCaseSchema.parse(home("authority.work_admission.cloud-signer-on-mac"));
  // Adapt the old negative fixture to the selected Mac. Signature verification is a
  // receiver fact, never a field the submitting Mac gets to supply.
  const device = placement.location.deviceServiceId;
  const meta = { ...presented.meta, signer: "mac_executor", deviceServiceId: device, signerKeyId: trusted.pinnedSignerKeyId };
  const fence = { ...presented.fence, homeEpoch: placement.homeEpoch };
  const current = {
    host, homeId: placement.homeId, homeEpoch: placement.homeEpoch, selectedGeneration: placement.selectedGeneration,
    ownerUserId: placement.ownerUserId, agentPrincipal: placement.agentPrincipal, executorTerm: fence.executorTerm,
    grantId: "11111111-1111-4111-8111-111111111112", enrollmentEpoch: 3, accountEpoch: 7,
    connectionId: "11111111-1111-4111-8111-111111111113", targetDeviceServiceId: device,
    issuedAt: meta.issuedAt, expiresAt: meta.expiresAt, roomId: "!dm:example.invalid", eventId: "$input",
    audienceRevision: 3, recipient: placement.ownerUserId, providerBindingSha256: hash("approved selection"),
    workspaceId: "11111111-1111-4111-8111-111111111114", documentId: "11111111-1111-4111-8111-111111111115",
  };
  const facts = PersonalAdmissionFactsSchema.parse({
    profile: PERSONAL_ADMISSION_PROFILE, enabled: true, placement, trusted: { ...trusted, homeEpoch: placement.homeEpoch },
    current, enrollment: "active", lease: "active", grant: "active", stopped: false, isolated: true,
    source: "encrypted_owner_dm", provider: "approved_personal_unattended",
    receipt: {
      bound: current, requestId: check.requestId, inputDigest: check.inputDigest,
      launch: phase === "launch" ? "not_started" : "completed",
      approved: check.phase === "launch" ? null : {
        threadId: check.threadId, runId: check.runId, documentSha256: check.documentSha256,
        document: phase === "publish" ? "completed" : "not_started", publish: "not_started",
      },
    },
  });
  return { request: { meta, fence, host, check }, facts };
}

describe("personal admission", () => {
  it("passes both independent pack checkers", () => {
    for (const [binary, checker] of [[process.execPath, "contract_pack.mjs"], ["python3", "contract_pack.py"]] as const)
      expect(execFileSync(binary, ["_tools/" + checker, pack], { cwd: root, encoding: "utf8" }))
        .toContain("OK " + PERSONAL_ADMISSION_PROFILE);
  });

  it("replays every pinned vector with the protocol mirror and checks its parent", () => {
    for (const { path, sha256 } of contract.dependencies)
      expect(read(path.slice(5) + "/PINNED-SHA256").trim()).toBe(sha256);
    for (const { message, file, expect: result } of contract.fixtures)
      expect(schemas[message].safeParse(json(pack + file)).success, file).toBe(result === "accept");
  });

  it("keeps old placement readers and rejects legacy capabilities before any input", () => {
    const { request, facts } = example();
    const hello = HelloSchema.parse((json("device-service/v1.8/fixtures/hello.frame.json") as { body: unknown }).body);
    const phone = WorkPhoneCapabilityEntrySchema.parse({ contract: "atum.work-phone/1", entitled: true });
    const legacy = ["owner.placement.snapshot", "owner.placement.snapshot.v25"].map(name =>
      AgentHomeOwnerPlacementSnapshotSchema.parse(home(name)));
    for (const host of [...legacy, hello, phone, undefined, ...["old-host", "unknown-host", "missing-capability"].map(vector)]) {
      expect(decidePersonalAdmission({ host }, facts)).toEqual(vector("denied"));
    }
    for (const schema of [HelloSchema, WorkPhoneCapabilityEntrySchema, AgentHomeOwnerPlacementSnapshotSchema, ScopedWorkRequest])
      expect(schema.safeParse(request.host).success).toBe(false);
    for (const profile of [undefined, "atum.agent-home/2.5", "atum.personal-admission/2"])
      expect(decidePersonalAdmission(request, { ...facts, profile }).outcome).toBe("refused");
  });

  it("binds launch, document and delivery to the same input, run and exact bytes", () => {
    const launch = example();
    const document = example("document");
    const publish = example("publish");
    expect(launch.request.check.inputDigest).toBe(hash("Create one document\n"));
    expect(document.request.check).toMatchObject({
      ...launch.request.check, phase: "document", documentSha256: hash("One document\n"),
    });
    expect(publish.request.check).toEqual({ ...document.request.check, phase: "publish" });
    expect(decidePersonalAdmission(publish.request, document.facts)).toEqual({ outcome: "refused", reason: "conflict" });
    expect(decidePersonalAdmission(document.request, launch.facts).outcome).toBe("refused");
    expect(decidePersonalAdmission(launch.request, publish.facts)).toEqual(vector("lookup"));
    for (const { request, facts } of [launch, document, publish]) {
      expect(decidePersonalAdmission(request, facts)).toEqual(vector("admit"));
      // The same authoritative slot survives lost ACK, reconnect and local journal loss.
      for (const state of LEDGER_STATES.filter(state => state !== "not_started")) {
        if (request.check.phase === "launch") facts.receipt.launch = state;
        else facts.receipt.approved![request.check.phase] = state;
        expect(decidePersonalAdmission(structuredClone(request), structuredClone(facts))).toEqual(vector("lookup"));
      }
      for (const patch of [{ inputDigest: hash("changed") }, { requestId: facts.current.documentId },
        { documentSha256: hash("changed") }, { threadId: "other" }, { runId: "other" }]) {
        expect(decidePersonalAdmission({ ...request, check: { ...request.check, ...patch } }, facts).outcome).toBe("refused");
      }
    }
    document.facts.receipt.launch = "unknown";
    expect(decidePersonalAdmission(document.request, document.facts).outcome).toBe("refused");
  });

  it("rejects a second host even with a valid new placement, and refuses old or widened envelopes", () => {
    const { request, facts } = example();
    const deviceServiceId = facts.current.workspaceId;
    const location = { kind: "mac", deviceServiceId };
    const moved = {
      ...facts, placement: { ...facts.placement, location }, trusted: { ...facts.trusted, placement: location },
      current: { ...facts.current, targetDeviceServiceId: deviceServiceId },
    };
    const second = { ...request, meta: { ...request.meta, deviceServiceId } };
    expect(decidePersonalAdmission(second, moved)).toEqual({ outcome: "refused", reason: "stale_authority" });
    for (const patch of [
      { meta: { ...request.meta, signer: "cloud_workload" } }, { meta: { ...request.meta, signer: "owner_client" } },
      { fence: { ...request.fence, operation: { ...request.fence.operation, kind: "job" } } },
      { fence: { ...request.fence, homeEpoch: 1 } }, { fence: { ...request.fence, leaseId: deviceServiceId } },
      { credentials: {} }, { trusted: facts.trusted }, { message: "content" }, { ownerUserId: facts.current.ownerUserId },
    ]) expect(decidePersonalAdmission({ ...request, ...patch }, facts).outcome).toBe("refused");
  });

  it.each(["launch", "document", "publish"])("fences %s on live facts, scope change, revocation and rollback", phase => {
    const { request, facts } = example(phase);
    for (const patch of [
      { enabled: false }, { stopped: true }, { isolated: false }, { lease: "expired" }, { grant: "revoked" },
      { enrollment: "linked" }, { provider: "wallet" }, { provider: "owner_schedule" },
      { source: "company_dm" }, { source: "callback" }, { source: "plain_owner_dm" }, { receipt: null },
    ]) expect(decidePersonalAdmission(request, { ...facts, ...patch }).outcome).toBe("refused");
    expect(decidePersonalAdmission(request, null).outcome).toBe("refused");
    const { current, trusted } = facts;
    for (const patch of [
      { audienceRevision: 4 }, { grantId: current.workspaceId }, { recipient: "@other:example.invalid" },
      { workspaceId: current.documentId }, { documentId: current.workspaceId }, { roomId: "!other:example.invalid" },
      { eventId: "$other" }, { enrollmentEpoch: 4 }, { accountEpoch: 8 }, { connectionId: current.workspaceId },
      { selectedGeneration: 11 }, { providerBindingSha256: hash("other account") },
      { issuedAt: trusted.nowPlatform + 1 }, { expiresAt: trusted.nowPlatform },
    ]) expect(decidePersonalAdmission(request, { ...facts, current: { ...current, ...patch } }).outcome).toBe("refused");
    for (const patch of [{ processGeneration: 4 }, { environmentKeySha256: hash("other") }, { environmentId: current.workspaceId }]) {
      const host = { ...request.host, ...patch };
      expect(decidePersonalAdmission({ ...request, host }, facts).outcome).toBe("refused");
      expect(decidePersonalAdmission({ ...request, host }, { ...facts, current: { ...current, host } }).outcome).toBe("refused");
    }
    for (const patch of [
      { signatureValid: false }, { pinnedSignerKeyId: "x".repeat(43) }, { leaseId: current.workspaceId },
      { homeEpoch: trusted.homeEpoch + 1 }, { executorTerm: trusted.executorTerm + 1 },
      { placement: { kind: "cloud" } }, { nowPlatform: trusted.leaseExpiresAtPlatform },
    ]) expect(decidePersonalAdmission(request, { ...facts, trusted: { ...trusted, ...patch } }).outcome).toBe("refused");
    for (const patch of [
      { recipient: current.recipient }, { workspaceId: current.workspaceId }, { path: "../other" }, { mcpServers: [] },
      { grant: "active" }, { tools: ["files"] }, { source: "company" }, { inheritCredentials: true }, { payer: "wallet" },
    ]) expect(decidePersonalAdmission({ ...request, check: { ...request.check, ...patch } }, facts).outcome).toBe("refused");
  });
});

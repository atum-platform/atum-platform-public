import { execFileSync } from "node:child_process";
import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import * as peer from "../src/work-desktop-peer-1.1.js";
import { WorkDesktopPeerAssertionClaimsSchema, WorkDesktopPeerRequestSchema } from "../src/work-desktop-peer.js";
import * as priority from "../src/work-relay-priority.js";
import { evaluateMobileMeResponse } from "../src/work-phone.js";

const root = new URL("../../../", import.meta.url);
const bytes = (path: string) => readFileSync(new URL(path, root));
const load = (path: string) => JSON.parse(bytes(path).toString("utf8"));
const sha256 = (path: string) => createHash("sha256").update(bytes(path)).digest("hex");
const run = (command: string, ...args: string[]) =>
  execFileSync(command, args, { cwd: fileURLToPath(root), encoding: "utf8" });

const packs = { "spec/work-route/v1.9": "work.1.9.", "spec/work-desktop-peer/v1.1": "peer.1.1." };

describe("the additive contract packs", () => {
  it("pass both independent checkers", () => {
    expect(run("python3", "spec/_tools/contract_pack.py", ...Object.keys(packs))).toMatch(/^OK .*\nOK /u);
    expect(run("node", "spec/_tools/contract_pack.mjs", ...Object.keys(packs))).toMatch(/^OK .*\nOK /u);
  }, 60_000);

  it("agree with the Zod schemas on every shape", () => {
    const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
      "work.1.9.relay_priority_read.request": priority.WorkRelayPriorityReadRequestSchema,
      "work.1.9.relay_priority_read.response": priority.WorkRelayPrioritySchema,
      "work.1.9.relay_priority_set.request": priority.WorkRelayPrioritySetRequestSchema,
      "work.1.9.relay_priority_set.response": priority.WorkRelayPrioritySchema,
      "peer.1.1.host_set.request": peer.WorkDesktopPeerHostSetRequest11Schema,
      "peer.1.1.host_clear.request": peer.WorkDesktopPeerHostClearRequest11Schema,
      "peer.1.1.assertion_mint.request": peer.WorkDesktopPeerAssertionMintRequest11Schema,
      "peer.1.1.check.request": peer.WorkDesktopPeerCheckRequestSchema,
      "peer.1.1.check.response": peer.WorkDesktopPeerCheckResponseSchema,
      "peer.1.1.assertion.claims": peer.WorkDesktopPeerAssertionClaims11Schema,
    };
    let compared = 0;
    for (const [pack, prefix] of Object.entries(packs)) {
      for (const fixture of load(`${pack}/contract.json`).fixtures) {
        const schema = schemas[fixture.message];
        // Request relations (the proof names this operation and Mac) are the platform's check, not a shape.
        if (!fixture.message?.startsWith(prefix) || !schema || (fixture.violation === "invariant" && fixture.message.endsWith(".request"))) continue;
        expect(schema.safeParse(load(`${pack}/${fixture.file}`)).success, fixture.file).toBe(fixture.expect === "accept");
        compared += 1;
      }
    }
    expect(compared).toBe(19 + 21);
  });

  it("carries every 1.8 shape, rule and fixture into 1.9 unchanged", () => {
    const [before, after] = [load("spec/work-route/v1.8/contract.json"), load("spec/work-route/v1.9/contract.json")];
    expect(after.base.sha256).toBe(bytes("spec/work-route/v1.8/PINNED-SHA256").toString("utf8").trim());
    for (const part of ["types", "messages", "directions", "parameters", "routes", "decisions"]) expect(after[part]).toMatchObject(before[part]);
    for (const part of ["invariants", "state_machines", "admission_order", "admission_errors", "launch_order", "outcome_map"]) expect(after[part]).toEqual(before[part]);
    expect(after.fixtures).toEqual(expect.arrayContaining(before.fixtures));
    for (const { file } of before.fixtures) {
      expect(bytes(`spec/work-route/v1.9/${file}`).equals(bytes(`spec/work-route/v1.8/${file}`)), file).toBe(true);
    }
  });
});

describe("the possession proof", () => {
  it("reproduces the signed bytes and verdict of every vector", () => {
    const { identityKey, vectors } = load("spec/work-desktop-peer/v1.1/proof-vectors.json");
    const key = createPublicKey({ key: Buffer.from(identityKey, "base64url"), format: "der", type: "spki" });
    for (const { name, valid, request, signedBytesHex } of vectors) {
      const { payload, signature } = peer.WorkDesktopPeerRequest11Schema.parse(request).proof;
      const signed = peer.workDesktopPeerProofBytes(payload);
      if (valid) expect(Buffer.from(signed).toString("hex"), name).toBe(signedBytesHex);
      expect(payload.bodyDigest === peer.workDesktopPeerBodyDigest(request)
        && verify("sha256", signed, { key, dsaEncoding: "ieee-p1363" }, Buffer.from(signature, "base64url")), name).toBe(valid);
    }
  });

  it("keeps version 1 closed to version 1.1 fields", () => {
    const { vectors } = load("spec/work-desktop-peer/v1.1/proof-vectors.json");
    for (const { request } of vectors) expect(WorkDesktopPeerRequestSchema.safeParse(request).success).toBe(false);
    const claims = load("spec/work-desktop-peer/v1.1/fixtures/claims-desktop.accept.json");
    expect(WorkDesktopPeerAssertionClaimsSchema.safeParse(claims).success).toBe(false);
    const { kind: _kind, ...caller } = claims.caller;
    expect(WorkDesktopPeerAssertionClaimsSchema.safeParse({ ...claims, caller }).success).toBe(true);
  });
});

// iPhone 1.0.12 is in App Review and parses these with closed keys. A failure here means a released phone breaks.
describe("shapes the frozen iPhone 1.0.12 reads", () => {
  it("have not moved a byte", () => {
    expect(Object.fromEntries(Object.keys(FROZEN).map(path => [path, sha256(path)]))).toEqual(FROZEN);
  });

  it("answers x-atum-capabilities: 1 with the same closed keys", () => {
    const input = { caller: "native", flagEnabled: true, audience: "internal", targetAudience: "internal",
      issuer: "https://auth.test/", subject: "s", principal: "06730000-0000-4000-8000-000000000001", revision: "r" } as const;
    const answer = evaluateMobileMeResponse({ ...input, capabilitiesHeaderPresent: true });
    expect(Object.keys(answer).sort()).toEqual(["betaFeatures", "capabilities", "issuer", "principal", "subject"]);
    expect("capabilities" in answer && answer.capabilities).toEqual({
      revision: "r", account: { work_relay: { contract: "atum.work-phone/1", entitled: true } }, companies: {} });
    expect(evaluateMobileMeResponse({ ...input, capabilitiesHeaderPresent: false })).not.toHaveProperty("capabilities");
  });

  it("reads a fallback line only with exactly plan, reason and servedBy", () => {
    // The phone's own rules (ios/Sources/AtumChat/SubscriptionFallback.swift at d7ed43e5). The runtime writes this
    // line, not this repository, so this records what no Mac order or served-by fact may be added to.
    const plans = ["chatgpt", "claude", "antigravity", "opencode_go"];
    const reasons = ["consent_off", "switch_off", "offline", "refused", "rate_limited", "timeout", "grant_invalid", "unattended"];
    const reads = (args: Record<string, unknown>) => Object.keys(args).sort().join() === "plan,reason,servedBy"
      && plans.includes(args.plan as string) && reasons.includes(args.reason as string)
      && /^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/u.test(args.servedBy as string);
    const line = { plan: "claude", reason: "offline", servedBy: "atum/managed" };
    for (const plan of plans) for (const reason of reasons) expect(reads({ ...line, plan, reason })).toBe(true);
    for (const extra of [{ deviceServiceId: "x" }, { deviceOrder: [] }, { reason: "priority_exhausted" }]) expect(reads({ ...line, ...extra })).toBe(false);
  });
});

const FROZEN: Record<string, string> = {
  "spec/work-route/plan-eligibility/request.json": "1f19e387c090a41c5747b1bc8c1a635cea9e14049a42d733a8687f6614475aa3",
  "spec/work-route/plan-eligibility/response.json": "d26bdab0af53cbc1777f4c3b907629d8b619e561f4a9aeb35097d7416eb1a30a",
  "spec/account-connections/v1/contract.json": "18860e344fada44a87f169035f5ebd6921d81352e4804a29b9dc2aef64038ef6",
  "spec/agent-turns/v1.7/PINNED-SHA256": "1f15e0ac9a98bc68d0c215f58c0cc5b689edfa1d625b048f7b3fa9e8b86d62d2",
  "spec/mobile-native-api/v1.6/PINNED-SHA256": "7126fd0cb74828864e80809291da741384bb3c9ff28a7e3ed0c89d0aefcdb808",
  "spec/mobile-native-api/v1.7/PINNED-SHA256": "36b476354dcc85abe1df8e4484d603b0f6fd1e6c695a2394845426943588e974",
  "spec/work-route/v1.1/PINNED-SHA256": "242860fe3db4ae8b82c2cf1dc094e45569db31767214dcf4365f7ee873920a83",
  "spec/work-route/v1.2/PINNED-SHA256": "f694c927a4e59832f89eda3e71de4080660567cff25eaab156ebc84a1eb5d528",
  "spec/work-route/v1.3/PINNED-SHA256": "cd3c5bad0b9b1d4c65b214b3cd3500aaeb6da16d0d1dd301b8722cb4b2702152",
  "spec/work-route/v1.4/PINNED-SHA256": "abe49dbd02299856b78a804c845738d7178372ad8c6ee66c739b6e3aae558185",
  "spec/work-route/v1.5/PINNED-SHA256": "93f115730eba2b824f6b9b7d760ec0ca5e43a4fa70ab911acd18ac79d657c1f2",
  "spec/work-route/v1.6/PINNED-SHA256": "c32f0189a670653e58be9126da94765b78861b2b0004890000d6027d9d535d9c",
  "spec/work-route/v1.7/PINNED-SHA256": "2f5a6e5ccb5911e4b112c55a61d1b575c394b8de98858632852ceeab4adbf74e",
  "spec/work-route/v1.8/PINNED-SHA256": "d4947f6ac8cccba025e59d8ea6575db1c3112f2055404e1fff6c1a2c39ae7a83",
  "spec/work-route/v1/PINNED-SHA256": "f8847d53ff3fc5abf8bcf5f20ecf829f696b33988a4974acc4a36c3888875fe8",
};

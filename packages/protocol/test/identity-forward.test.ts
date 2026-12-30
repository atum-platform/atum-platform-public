import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import type { ZodType } from "zod";

import {
  DRIVE_SHARE_ERROR_REASONS,
  DRIVE_SHARE_STREAM_GRANT_TTL_MS,
  DriveShareConfirmRequestSchema,
  DriveShareConfirmResponseSchema,
  DriveShareErrorSchema,
  DriveShareEventContentSchema,
  DriveShareIngressCheckSchema,
  DriveShareListResponseSchema,
  DriveShareOpenRequestSchema,
  DriveShareOpenResponseSchema,
  DriveSharePrepareRequestSchema,
  DriveSharePrepareResponseSchema,
  DriveShareReceiptSchema,
  DriveShareRevokeRequestSchema,
  DriveShareRevokeResponseSchema,
  driveShareCanTransition,
  driveShareEventContent,
  driveShareOpenOutcome,
  driveShareTransactionId,
  type DriveShareState,
} from "../src/identity-forward.js";

const pack = new URL("../../../spec/identity-forward/v1/", import.meta.url);
const load = (file: string): any => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = load("contract.json");

// One Zod schema per pack message. A pack fixture the contract accepts must parse; one it rejects must not.
const SCHEMAS: Record<string, ZodType> = {
  "share.prepare.request": DriveSharePrepareRequestSchema,
  "share.event.content": DriveShareEventContentSchema,
  "share.prepare.response": DriveSharePrepareResponseSchema,
  "share.confirm.request": DriveShareConfirmRequestSchema,
  "share.confirm.response": DriveShareConfirmResponseSchema,
  "share.open.request": DriveShareOpenRequestSchema,
  "share.open.response": DriveShareOpenResponseSchema,
  "share.revoke.request": DriveShareRevokeRequestSchema,
  "share.revoke.response": DriveShareRevokeResponseSchema,
  "share.receipt": DriveShareReceiptSchema,
  "share.list.response": DriveShareListResponseSchema,
  "share.error.response": DriveShareErrorSchema,
  "share.ingress_check.response": DriveShareIngressCheckSchema,
};

describe("identity-forward pack and its Zod mirror", () => {
  it("mirrors every message the pack declares, and no other", () => {
    expect(Object.keys(SCHEMAS).sort()).toEqual(Object.keys(contract.messages).sort());
  });

  for (const entry of contract.fixtures.filter((item: any) => item.message)) {
    it(`${entry.expect === "accept" ? "accepts" : "refuses"} ${entry.file}`, () => {
      const parsed = SCHEMAS[entry.message]!.safeParse(load(entry.file));
      expect(parsed.success).toBe(entry.expect === "accept");
    });
  }

  it("error reasons match the pack's vocabulary", () => {
    expect([...DRIVE_SHARE_ERROR_REASONS].sort()).toEqual([...contract.types.error_reason.enum].sort());
  });

  it("its state machine agrees with the pack", () => {
    const machine = contract.state_machines.drive_share_grant;
    const states: DriveShareState[] = machine.states;
    for (const from of states) {
      for (const to of states) {
        const inPack = machine.transitions.some(([a, b]: string[]) => a === from && b === to);
        expect(driveShareCanTransition(from, to), `${from} -> ${to}`).toBe(inPack);
      }
    }
  });
});

describe("the cross-client vector", () => {
  const vector = load("vectors/forward-share.vector.json");

  it("embeds messages that pass the same schemas the fixtures do", () => {
    const m = vector.messages;
    expect(DriveSharePrepareRequestSchema.parse(m["share.prepare.request"])).toEqual(m["share.prepare.request"]);
    expect(DriveSharePrepareResponseSchema.parse(m["share.prepare.response"])).toEqual(m["share.prepare.response"]);
    expect(DriveShareEventContentSchema.parse(m["share.event.content"])).toEqual(m["share.event.content"]);
    expect(DriveShareConfirmRequestSchema.parse(m["share.confirm.request"])).toEqual(m["share.confirm.request"]);
    expect(DriveShareConfirmResponseSchema.parse(m["share.confirm.response"])).toEqual(m["share.confirm.response"]);
    expect(DriveShareOpenRequestSchema.parse(m["share.open.request"])).toEqual(m["share.open.request"]);
    expect(DriveShareOpenResponseSchema.parse(m["share.open.response"])).toEqual(m["share.open.response"]);
    expect(DriveShareRevokeRequestSchema.parse(m["share.revoke.request"])).toEqual(m["share.revoke.request"]);
    expect(DriveShareRevokeResponseSchema.parse(m["share.revoke.response"])).toEqual(m["share.revoke.response"]);
    expect(DriveShareReceiptSchema.parse(m["share.receipt.recipient"])).toEqual(m["share.receipt.recipient"]);
    expect(DriveShareReceiptSchema.parse(m["share.receipt.grantor"])).toEqual(m["share.receipt.grantor"]);
    expect(DriveShareErrorSchema.parse(m["share.error.response"])).toEqual(m["share.error.response"]);
  });

  it("derives the transaction ID and the event the way every client must", () => {
    const { ids, messages } = vector;
    expect(driveShareTransactionId(ids.request)).toBe(ids.txn);
    expect(driveShareEventContent(ids.grant)).toEqual(messages["share.event.content"]);
    expect(vector.clock.streamGrantTtlMs).toBe(DRIVE_SHARE_STREAM_GRANT_TTL_MS);
  });

  it("carries the five acceptance scenarios of the audit's Phase 2 row", () => {
    const ids = vector.scenarios.map((scenario: any) => scenario.id);
    for (const required of [
      "b_opens", "c_copied_event_cannot_open", "retry_creates_one_share",
      "revoke_prevents_next_open", "prior_independent_access_survives",
    ]) expect(ids).toContain(required);
  });

  it("only uses reasons from the vocabulary", () => {
    const reasons: string[] = [];
    for (const scenario of vector.scenarios) for (const step of scenario.steps) {
      if (step.expect.reason) reasons.push(step.expect.reason);
    }
    for (const reason of reasons) expect(DRIVE_SHARE_ERROR_REASONS as readonly string[]).toContain(reason);
  });

  it("the open rule gives a copied event and an unknown grant the same answer", () => {
    expect(driveShareOpenOutcome({ state: "active" }, "other")).toEqual(driveShareOpenOutcome(null, "recipient"));
    expect(driveShareOpenOutcome({ state: "active" }, "recipient")).toEqual({ status: 200 });
    expect(driveShareOpenOutcome({ state: "prepared" }, "recipient")).toEqual({ status: 404, reason: "share_unavailable" });
    expect(driveShareOpenOutcome({ state: "revoked" }, "recipient")).toEqual({ status: 410, reason: "share_revoked" });
    expect(driveShareOpenOutcome({ state: "revoked" }, "other")).toEqual({ status: 404, reason: "share_unavailable" });
  });
});

describe("what the room event may carry", () => {
  const grantId = "91000000-0000-4000-8000-000000000001";
  it("refuses a name, a URL, a file reference or a credential", () => {
    const base = driveShareEventContent(grantId);
    for (const extra of [{ url: "mxc://x/y" }, { file: {} }, { info: { size: 1 } }, { filename: "a.pdf" }, { name: "a" }]) {
      expect(DriveShareEventContentSchema.safeParse({ ...base, ...extra }).success).toBe(false);
    }
    const marker = base["io.atum.drive_share"];
    for (const extra of [{ title: "a" }, { downloadToken: "x" }, { path: "/a" }]) {
      expect(DriveShareEventContentSchema.safeParse({ ...base, "io.atum.drive_share": { ...marker, ...extra } }).success).toBe(false);
    }
    expect(JSON.stringify(base)).not.toMatch(/mxc:|https?:|\.pdf/u);
  });
});

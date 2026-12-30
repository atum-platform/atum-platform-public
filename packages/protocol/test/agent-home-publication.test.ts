import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  AGENT_HOME_UNLEDGERED_PUBLICATION_KINDS,
  AGENT_HOME_UNLEDGERED_PUBLICATION_MAX_CLIENT_KEY_BYTES,
  AGENT_HOME_UNLEDGERED_PUBLICATION_MAX_PAYLOAD_BYTES,
  AGENT_HOME_UNLEDGERED_PUBLICATION_PROFILE,
  MatrixHomeUnledgeredPublicationEnqueueSchema,
  MatrixHomeUnledgeredPublicationReceiptSchema,
  decideAgentHomeUnledgeredPublicationKeyReuse,
  decideAgentHomeUnledgeredPublicationReplay,
} from "../src/agent-home-placement.js";

const root = new URL("../../../spec/agent-home/v2.3/", import.meta.url);
const baseRoot = new URL("../../../spec/agent-home/v2.2/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8")) as unknown;

describe("agent-home unledgered publication contract", () => {
  it("pins the additive profile, closed kinds, bounds, and exact replay rule", () => {
    const contract = load("contract.json") as {
      contract_id: string;
      version: string;
      base: { contract: string; sha256: string };
      unledgeredPublication: {
        kinds: string[];
        operationIdentity: string;
        idempotencyScope: string[];
        epochReuseRule: string;
        replayAdmissionRule: string;
        sizeBounds: { clientKeyAsciiBytes: { max: number }; payloadDecodedBytes: { max: number }; parts: number };
      };
    };
    expect(`${contract.contract_id}/${contract.version}`).toBe(AGENT_HOME_UNLEDGERED_PUBLICATION_PROFILE);
    expect(contract.base.contract).toBe("atum.agent-home/2.2");
    expect(contract.base.sha256).toBe(readFileSync(new URL("PINNED-SHA256", baseRoot), "utf8").trim());
    expect(contract.unledgeredPublication.kinds).toEqual([...AGENT_HOME_UNLEDGERED_PUBLICATION_KINDS]);
    expect(contract.unledgeredPublication.operationIdentity).toBe("absent");
    expect(contract.unledgeredPublication.idempotencyScope).toEqual(["homeId", "publicationKind", "clientKey"]);
    expect(contract.unledgeredPublication.epochReuseRule).toContain("refused row with no event from an older home epoch");
    expect(contract.unledgeredPublication.replayAdmissionRule).toContain("persists no outbox row");
    expect(contract.unledgeredPublication.sizeBounds).toEqual({
      clientKeyAsciiBytes: { min: 1, max: AGENT_HOME_UNLEDGERED_PUBLICATION_MAX_CLIENT_KEY_BYTES },
      payloadDecodedBytes: { min: 2, max: AGENT_HOME_UNLEDGERED_PUBLICATION_MAX_PAYLOAD_BYTES },
      parts: 1,
    });
  });

  it("carries every frozen 2.2 fixture byte-for-byte", () => {
    const base = JSON.parse(readFileSync(new URL("contract.json", baseRoot), "utf8")) as { fixtures: { file: string }[] };
    for (const { file } of base.fixtures) expect(readFileSync(new URL(file, root))).toEqual(readFileSync(new URL(file, baseRoot)));
  });

  it("accepts only the five closed kinds and no operation identity", () => {
    for (const kind of AGENT_HOME_UNLEDGERED_PUBLICATION_KINDS) {
      expect(MatrixHomeUnledgeredPublicationEnqueueSchema.safeParse(load(`fixtures/matrix.unledgered-publication.${kind}.enqueue.json`)).success, kind).toBe(true);
    }
    for (const file of [
      "reject-unledgered-publication-kind.json",
      "reject-unledgered-publication-operation.json",
      "reject-unledgered-publication-client-key.json",
      "reject-unledgered-publication-payload-small.json",
      "reject-unledgered-publication-payload-large.json",
      "reject-unledgered-publication-direct-token.json",
    ]) expect(MatrixHomeUnledgeredPublicationEnqueueSchema.safeParse(load(`fixtures/${file}`)).success, file).toBe(false);
    const accepted = load("fixtures/matrix.unledgered-publication.notice.enqueue.json") as Record<string, unknown>;
    expect(MatrixHomeUnledgeredPublicationEnqueueSchema.safeParse({ ...accepted, moveSerializationRevision: 8 }).success).toBe(false);
  });

  it("mirrors exact replay versus changed immutable bytes", () => {
    for (const [file, outcome] of [
      ["unledgered-publication.replay.exact.json", "exact_replay"],
      ["unledgered-publication.replay.changed.json", "idempotency_conflict"],
    ] as const) {
      const value = load(`fixtures/${file}`) as { stored: unknown; replay: unknown; expect: { outcome: string } };
      const stored = MatrixHomeUnledgeredPublicationEnqueueSchema.parse(value.stored);
      const replay = MatrixHomeUnledgeredPublicationEnqueueSchema.parse(value.replay);
      expect(decideAgentHomeUnledgeredPublicationReplay(stored, replay)).toEqual({ outcome });
      expect(value.expect).toEqual({ outcome });
    }
  });

  it("supersedes only older-epoch refused/no-event keys", () => {
    for (const [file, outcome] of [
      ["unledgered-publication.epoch-key.supersede-refused.json", "supersede_refused"],
      ["unledgered-publication.epoch-key.retain-published.json", "retain_key"],
      ["unledgered-publication.epoch-key.retain-current-refusal.json", "retain_key"],
    ] as const) {
      const value = load(`fixtures/${file}`) as {
        prior: Parameters<typeof decideAgentHomeUnledgeredPublicationKeyReuse>[0];
        currentHomeEpoch: number;
        expect: { outcome: string };
      };
      expect(decideAgentHomeUnledgeredPublicationKeyReuse(value.prior, value.currentHomeEpoch)).toEqual({ outcome });
      expect(value.expect).toEqual({ outcome });
    }
  });

  it("validates the stored receipt shape", () => {
    expect(MatrixHomeUnledgeredPublicationReceiptSchema.safeParse(load("fixtures/matrix.unledgered-publication.receipt.json")).success).toBe(true);
  });
});

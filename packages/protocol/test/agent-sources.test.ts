import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AGENT_SOURCE_LIMITS,
  AGENT_SOURCES_PROFILE,
  FOLLOWUP_SWEEP_EVIDENCE_PROFILE_V2,
  AgentSourceAccessSnapshotSchema,
  AgentSourceCursorBindingDecisionSchema,
  AgentSourceCursorsSchema,
  AgentSourceIntegrationRegistrationSchema,
  AgentSourceReadRequestSchema,
  AgentSourceReadResultSchema,
  AgentSourceTaggedDerivationSchema,
  applyAgentSourceCursorDeltas,
  decideAgentSourceCursorBinding,
} from "../src/agent-sources.js";

const root = new URL("../../../spec/agent-sources/v1/", import.meta.url);
const fixture = (relative: string): unknown => JSON.parse(readFileSync(new URL(relative, root), "utf8"));

describe("agent sources v1 protocol", () => {
  it("freezes the open registry profiles and hard capacity bounds", () => {
    expect(AGENT_SOURCES_PROFILE).toBe("atum.agent-sources/1");
    expect(FOLLOWUP_SWEEP_EVIDENCE_PROFILE_V2).toBe("atum.followup-sweep-evidence/2");
    expect(AGENT_SOURCE_LIMITS).toEqual({
      sources: 64,
      sourceIdCharacters: 160,
      cursorBytes: 2_048,
      cursorMapBytes: 65_536,
      descriptorBytes: 65_536,
      tagsPerList: 16,
      tagBytes: 64,
      completeRouteBytes: 262_144,
    });
  });

  it("agrees with every pinned pack fixture", () => {
    const schemas = {
      "integration.registration": AgentSourceIntegrationRegistrationSchema,
      "access.snapshot": AgentSourceAccessSnapshotSchema,
      "read.request": AgentSourceReadRequestSchema,
      "read.result": AgentSourceReadResultSchema,
      "cursor.map": AgentSourceCursorsSchema,
      "cursor.binding-decision": AgentSourceCursorBindingDecisionSchema,
      "derived.output": AgentSourceTaggedDerivationSchema,
    } as const;
    const contract = fixture("contract.json") as { fixtures: Array<{
      file: string; message: keyof typeof schemas; expect: "accept" | "reject";
    }> };
    for (const entry of contract.fixtures) {
      const body = fixture(entry.file);
      expect(schemas[entry.message].safeParse(body).success, `${entry.file} ${entry.expect}`)
        .toBe(entry.expect === "accept");
    }
  });

  it("round-trips an unknown source ID, kind, evidence identity, cursor and inherited tags", () => {
    const registration = AgentSourceIntegrationRegistrationSchema.parse(
      fixture("fixtures/registration-unknown-source-kind.json"),
    );
    const result = AgentSourceReadResultSchema.parse(fixture("fixtures/read-result-unknown-ok.json"));
    const sourceId = "app:550e8400-e29b-41d4-a716-446655440000:chat";
    expect(registration.sources[0]).toMatchObject({ id: sourceId, kind: "matrix.bot-room" });
    expect(result).toMatchObject({
      sourceId,
      status: "ok",
      cursor: "opaque:room:event_01",
      evidence: [{
        profile: FOLLOWUP_SWEEP_EVIDENCE_PROFILE_V2,
        sourceId,
        provenanceTags: ["app-declared", "matrix-derived"],
        policyTags: ["owner-only"],
      }],
    });
    expect(JSON.parse(JSON.stringify(result))).toEqual(result);
  });

  it("resets only a cursor whose connection, scope or revision binding changed", () => {
    const reset = AgentSourceCursorBindingDecisionSchema.parse(fixture("fixtures/cursor-binding-reset.json"));
    expect(reset.decision).toBe("reset");
    expect(decideAgentSourceCursorBinding(reset.sourceId, reset.storedCursor,
      reset.storedBinding, reset.currentBinding)).toEqual(reset);
    expect(decideAgentSourceCursorBinding(reset.sourceId, reset.storedCursor,
      reset.storedBinding, reset.storedBinding).decision).toBe("reuse");
  });

  it("does not turn a failed source into empty success or advance its cursor", () => {
    const failed = fixture("fixtures/read-result-failed.json") as Record<string, unknown>;
    expect(AgentSourceReadResultSchema.safeParse({ ...failed, cursor: "advanced" }).success).toBe(false);
    expect(AgentSourceReadResultSchema.safeParse({ ...failed, evidence: [
      (fixture("fixtures/read-result-unknown-ok.json") as { evidence: unknown[] }).evidence[0],
    ] }).success).toBe(false);
    expect(AgentSourceReadResultSchema.parse(fixture("fixtures/read-result-empty-success.json")))
      .toMatchObject({ status: "ok", evidence: [], cursor: "opaque:room:event_02" });
  });

  it("patches generic cursor deltas without erasing Drive or an unknown stored source", () => {
    expect(applyAgentSourceCursorDeltas({
      google_drive: "drive:old",
      "plugin:future:source": "future:old",
      google_calendar: "calendar:old",
    }, {
      google_calendar: "calendar:new",
    })).toEqual({
      google_drive: "drive:old",
      "plugin:future:source": "future:old",
      google_calendar: "calendar:new",
    });
  });
});

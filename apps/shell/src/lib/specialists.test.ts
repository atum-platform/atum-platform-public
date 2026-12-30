import assert from "node:assert/strict";
import test from "node:test";
import { getLiveIntroductionTarget, specialistRoster, specialistRosterForEnvironment } from "./specialists/config.ts";
import {
  createWorkspaceCapabilitySnapshot,
  negotiateSpecialistCapabilities,
  workspaceToolsForSnapshot,
} from "./specialists/capabilities.ts";

test("specialist roster has the demo order and identity contract", () => {
  assert.deepEqual(specialistRoster.map((specialist) => specialist.id), ["troly", "moon", "andy", "ben", "taylor", "skinexa", "nobitax"]);

  const assistant = specialistRoster[0]!;
  assert.equal(assistant.name, "Trợ lý");
  assert.equal(assistant.status, "live");
  assert.equal(assistant.accent, null);
  assert.equal(assistant.verified, false);
  assert.equal(assistant.subtitle, null);
  assert.deepEqual(assistant.protocolCapabilities, ["response.streaming", "actions.confirm"]);

  for (const specialist of specialistRoster.slice(1).filter(item => item.id !== "skinexa")) {
    assert.equal(specialist.verified, true);
    assert.ok(specialist.accent);
    assert.ok(specialist.subtitle?.vi);
    assert.ok(specialist.subtitle?.en);
  }
  for (const id of ["skinexa", "taylor", "nobitax"] as const) {
    const entry = specialistRoster.find(specialist => specialist.id === id);
    assert.equal(entry?.verified, true);
    assert.equal(entry?.status, "live");
  }
});

test("specialist manifests do not define custom action-panel tabs", () => {
  for (const specialist of specialistRoster) assert.equal("panelTabs" in specialist, false);
});

test("capabilities are the server-owned intersection of shell powers and the specialist declaration", () => {
  assert.deepEqual(negotiateSpecialistCapabilities(specialistRoster[1]!), {
    version: 1,
    enabled: ["intake.modal", "panel.artifact", "panel.embed", "response.streaming"],
  });
  assert.deepEqual(negotiateSpecialistCapabilities(specialistRoster[2]!), { version: 1, enabled: ["response.streaming"] });
  const actionSpecialist = { protocolCapabilities: ["actions.confirm"] as const };
  assert.deepEqual(negotiateSpecialistCapabilities(actionSpecialist), { version: 1, enabled: [] });
  assert.deepEqual(negotiateSpecialistCapabilities(actionSpecialist, { actionsEnabled: true }), {
    version: 1,
    enabled: ["actions.confirm"],
  });
  assert.deepEqual(negotiateSpecialistCapabilities(specialistRoster[0]!, { actionsEnabled: true }), {
    version: 1,
    enabled: ["response.streaming", "actions.confirm"],
  });
});

test("server snapshots preserve exact negotiation output and derive standardized tools", () => {
  const moon = createWorkspaceCapabilitySnapshot(specialistRoster[1]!);
  assert.deepEqual(moon.capabilities, negotiateSpecialistCapabilities(specialistRoster[1]!));
  assert.equal(moon.specialist_id, "moon");
  assert.equal(moon.surface, "web");
  assert.deepEqual(workspaceToolsForSnapshot(moon), ["viewer", "files"]);
  assert.deepEqual(workspaceToolsForSnapshot(createWorkspaceCapabilitySnapshot(specialistRoster[0]!)), []);
});

test("introduction targets must be a different live specialist", () => {
  assert.equal(getLiveIntroductionTarget("troly", "moon")?.id, "moon");
  assert.equal(getLiveIntroductionTarget("troly", "andy")?.id, "andy");
  assert.equal(getLiveIntroductionTarget("troly", "troly"), null);
  assert.equal(getLiveIntroductionTarget("troly", "unknown"), null);
});

test("display declarations do not encode owner or rollout authority", () => {
  assert.deepEqual(specialistRosterForEnvironment({}), specialistRoster);
  assert.deepEqual(specialistRosterForEnvironment({ NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED: "false" }, "owner"), specialistRoster);
});

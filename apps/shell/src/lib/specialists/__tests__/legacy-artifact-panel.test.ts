// @vitest-environment node
/**
 * Plug-and-Play A3 (P-a10): the legacy artifact panel is kept, not generalized.
 * `panel.artifact` grants the workspace tools; it never expresses the last-resource
 * auto-open heuristic, which stays Moon's protocol-v0 compatibility. Typed
 * `presentation.intent` is the only generic way to open the workspace, and it wins.
 */
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { ATUM_CAPABILITIES, type ResourceRef } from "@atum/protocol";
import { describe, expect, it } from "vitest";

import { createWorkspaceCapabilitySnapshot, workspaceToolsForSnapshot } from "../capabilities";
import { platformSpecialistRegistry } from "../config";
import { allowsMoonLegacyArtifactFallback } from "../panel-intent";
import { selectWorkspacePresentationResource } from "../workspace-presentation";

const OPEN_REQUESTS = ["Open my chart in the panel", "Mở bản đọc giúp mình", "Show the reading"];

const first: ResourceRef = { kind: "artifact", resource_id: "report-1", type: "report", title: "First", status: "ready" };
const second: ResourceRef = { ...first, resource_id: "report-2", title: "Second" };

/** A second app that declares exactly Moon's panel capabilities under its own slug. */
const secondApp = {
  ...platformSpecialistRegistry.moon!,
  id: "second-panel-app",
  name: "Second panel app",
};

/** The selection the hosted shell performs when a foreground turn's reply lands. */
function autoOpened(specialistId: string, draft: string, resources: readonly ResourceRef[]) {
  return selectWorkspacePresentationResource(resources, allowsMoonLegacyArtifactFallback(specialistId, draft));
}

describe("legacy artifact panel is Moon-only compatibility", () => {
  it("the second app really declares panel.artifact and gets the workspace tools", () => {
    expect(secondApp.protocolCapabilities).toContain(ATUM_CAPABILITIES.panelArtifact);
    expect(workspaceToolsForSnapshot(createWorkspaceCapabilitySnapshot(secondApp))).toEqual(["viewer", "files"]);
  });

  it.each(OPEN_REQUESTS)("a second app declaring panel.artifact does not auto-open on %j", (draft) => {
    expect(allowsMoonLegacyArtifactFallback(secondApp.id, draft)).toBe(false);
    expect(autoOpened(secondApp.id, draft, [first, second])).toBeNull();
  });

  it.each(Object.keys(platformSpecialistRegistry).filter((id) => id !== "moon"))(
    "registered app %s never takes the last-resource heuristic",
    (id) => {
      for (const draft of OPEN_REQUESTS) {
        expect(allowsMoonLegacyArtifactFallback(id, draft)).toBe(false);
        expect(autoOpened(id, draft, [first, second])).toBeNull();
      }
    },
  );

  it("an absent or unknown selection never takes the heuristic", () => {
    expect(allowsMoonLegacyArtifactFallback(undefined, OPEN_REQUESTS[0]!)).toBe(false);
    expect(allowsMoonLegacyArtifactFallback(null, OPEN_REQUESTS[0]!)).toBe(false);
    expect(allowsMoonLegacyArtifactFallback("Moon", OPEN_REQUESTS[0]!)).toBe(false);
  });

  it("typed intent still opens the exact resource for the second app", () => {
    expect(autoOpened(secondApp.id, "anything at all", [
      { ...first, presentation: { intent: "open" } },
      second,
    ])?.resource_id).toBe("report-1");
    expect(autoOpened(secondApp.id, "anything", [
      { ...first, presentation: { intent: "open" } },
      { ...second, presentation: { intent: "open" } },
    ])?.resource_id).toBe("report-2");
  });

  it("Moon keeps the heuristic, and typed intent still wins over it", () => {
    expect(allowsMoonLegacyArtifactFallback("moon", "Open my chart in the panel")).toBe(true);
    expect(autoOpened("moon", "Open my chart in the panel", [first, second])?.resource_id).toBe("report-2");
    expect(autoOpened("moon", "Open my chart in the panel", [
      { ...first, presentation: { intent: "open" } },
      second,
    ])?.resource_id).toBe("report-1");
    expect(autoOpened("moon", "Don't open the chart", [first, second])).toBeNull();
    expect(autoOpened("moon", "Tell me what my chart means", [first, second])).toBeNull();
  });

  it("the heuristic does not depend on negotiated capabilities", () => {
    const moonWithoutPanel = { ...platformSpecialistRegistry.moon!, protocolCapabilities: [] };
    expect(workspaceToolsForSnapshot(createWorkspaceCapabilitySnapshot(moonWithoutPanel))).toEqual([]);
    // The gate takes only the slug and the draft: there is no capability input to overload.
    expect(allowsMoonLegacyArtifactFallback.length).toBe(2);
  });

  it("the hosted shell does not arm the legacy fallback", () => {
    const source = readFileSync(
      fileURLToPath(new URL("../../../components/shell-layout.tsx", import.meta.url)),
      "utf8",
    );
    // Legacy workspace auto-open was retired from the hosted shell; verify zero armings remain.
    const armings = (source.match(/allowMoonLegacyFallback:\s*[^\n]+/gu) ?? [])
      .filter((line) => line !== "allowMoonLegacyFallback: boolean;");
    expect(armings).toEqual([]);
    expect(source).not.toMatch(/requestsMoonArtifactPanel/u);
  });
});

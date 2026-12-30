import {
  ATUM_CAPABILITIES,
  type AtumCapability,
  type NegotiatedCapabilities,
} from "@atum/protocol";

import type { SpecialistConfig } from "./config";

export const WORKSPACE_MANIFEST_VERSION = "2026-08-02.1";
export type WorkspaceToolId = "viewer" | "files";
export type WorkspaceCapabilitySnapshot = {
  specialist_id: string;
  surface: "web";
  manifest_version: typeof WORKSPACE_MANIFEST_VERSION;
  capabilities: NegotiatedCapabilities;
};

// These are powers implemented by the currently deployed shell itself. They
// are server-owned facts; a browser never sends a capability claim upstream.
export const SHELL_CAPABILITIES = Object.freeze<readonly AtumCapability[]>([
  ATUM_CAPABILITIES.actionsConfirm,
  ATUM_CAPABILITIES.intakeModal,
  ATUM_CAPABILITIES.panelArtifact,
  ATUM_CAPABILITIES.panelEmbed,
  ATUM_CAPABILITIES.streaming,
]);

export function negotiateSpecialistCapabilities(
  specialist: Pick<SpecialistConfig, "protocolCapabilities">,
  options: { actionsEnabled?: boolean } = {},
): NegotiatedCapabilities {
  const shell = new Set<AtumCapability>(SHELL_CAPABILITIES);
  return {
    version: 1,
    enabled: specialist.protocolCapabilities.filter((capability) =>
      shell.has(capability)
      && (capability !== ATUM_CAPABILITIES.actionsConfirm || options.actionsEnabled === true)),
  };
}

export function createWorkspaceCapabilitySnapshot(
  specialist: Pick<SpecialistConfig, "id" | "protocolCapabilities">,
  options: { actionsEnabled?: boolean } = {},
): WorkspaceCapabilitySnapshot {
  return {
    specialist_id: specialist.id,
    surface: "web",
    manifest_version: WORKSPACE_MANIFEST_VERSION,
    capabilities: negotiateSpecialistCapabilities(specialist, options),
  };
}

export function workspaceToolsForSnapshot(
  snapshot: WorkspaceCapabilitySnapshot | null | undefined,
): readonly WorkspaceToolId[] {
  if (!snapshot?.capabilities.enabled.includes(ATUM_CAPABILITIES.panelArtifact)) return [];
  return ["viewer", "files"];
}

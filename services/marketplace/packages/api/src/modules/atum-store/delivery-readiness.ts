/**
 * Whether a paid offer of a given kind can be delivered, checked before it is published
 * (deploy/marketplace/check-shelf-manifest.ts, scripts/publish-atum-store-shelf.ts) and before
 * anyone is charged for it (service.ts `purchase`). A paid skill or assistant must never be
 * sold while the buyer would silently get the generic model instead.
 *
 * A paid skill pack or assistant reaches the buyer in two parts, and both must exist:
 *
 *  1. Installation (code, below), per kind. `ASSISTANT_INSTALL_DELIVERY` says, for each kind,
 *     whether the desktop that buyers run delivers it:
 *     - `skill: true` — a skill pack needs nothing installed beyond the protected prefix the
 *       gateway injects, which the released 0.18.1 desktop already drives (its turns carry the
 *       X-Atum-Store-* binding; atum-app electron/matrix/store-context.ts).
 *     - `agent: true` — an assistant also needs its schedules installed on the hired assistant
 *       and its scheduled runs bound to the paid content (atum-app store-schedules.ts), which
 *       the released 0.18.2 desktop does (P11: flipped for 0.18.3, after 0.18.2 shipped). The
 *       version fence is the Shell's: it refuses an agent purchase (offer_unavailable, before
 *       this service is asked to sell) unless the desktop sends X-Atum-Desktop-Version 0.18.3
 *       or later (apps/shell/src/lib/matrix-store.ts `deliversAssistants`); 0.18.2 and
 *       earlier send none.
 *     It is code, never a runtime switch.
 *  2. The protected body (runtime). The gateway injects the offer's protected revision only in
 *     Store mode (services/gateway/atum_gateway/store.py), i.e. after
 *     /atum/prod/gateway_store_enabled=true has been deployed with deploy/gateway/aws/deploy.sh
 *     --apply. host-operator.sh checks that on the host before a skill or agent is published.
 *
 * Pets are delivered by the desktop bundle or the hatch credit and are not affected.
 *
 * This module has no imports so that Node can run it directly (--experimental-strip-types).
 */
/** Per kind: whether the released desktop delivers a paid offer of that kind (code). */
export type InstallReadiness = Readonly<Record<"skill" | "agent", boolean>>;

export const ASSISTANT_INSTALL_DELIVERY: InstallReadiness = Object.freeze({ skill: true, agent: true });

export interface DeliveryCapabilities {
  /** Per kind: the paid content is installed on the hired assistant (code). */
  assistantInstall: InstallReadiness;
  /** The production gateway runs in Store mode and injects protected revisions (runtime). */
  gatewayStore: boolean;
}

/** Why a paid offer of `kind` cannot be sold with these capabilities, or null when it can. */
export function deliveryRefusal(kind: unknown, capabilities: DeliveryCapabilities): string | null {
  if (kind === "pet") return null;
  if (kind !== "skill" && kind !== "agent") return "only skill, agent and pet offers exist";
  if (capabilities.assistantInstall[kind] !== true)
    return kind === "agent"
      ? "a paid agent needs its schedules installed on the hired assistant and its scheduled runs bound to it (Atum 0.18.2 or later)"
      : "a paid skill needs its packaged skills installed on the hired assistant, which is not built yet";
  if (!capabilities.gatewayStore)
    return `a paid ${kind} needs the gateway in Store mode first (/atum/prod/gateway_store_enabled=true, deployed)`;
  return null;
}

/** The code-level half alone: what the Marketplace can decide without the gateway's state. */
export function installRefusal(
  kind: unknown,
  assistantInstall: InstallReadiness = ASSISTANT_INSTALL_DELIVERY,
): string | null {
  return deliveryRefusal(kind, { assistantInstall, gatewayStore: true });
}

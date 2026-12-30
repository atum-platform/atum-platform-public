import "server-only";
import { isMissingPgWrapperRpcError } from "./http-guards";

import type { SupabaseClient } from "@supabase/supabase-js";
import { ParticipantRefSchema, type ParticipantRef } from "@atum/protocol";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

export type AppLinkPublicState = "never_linked" | "linked" | "unlinked";
export type AppLinkStateError = "membership_inactive" | "link_state_unavailable";

export interface AppConnectionState {
  state: AppLinkPublicState;
  connectionRequired: boolean;
  cleanup?: "pending" | "complete" | "unconfirmed";
  available: boolean;
  readiness: "not_linked" | "pending" | "ready" | "unavailable";
}

/** Shared public projection for browser and native callers; never expose RPC identity material. */
export function projectAppConnectionState(data: unknown): AppConnectionState | { error: "link_state_unavailable" } {
  if (!object(data) || (data.state !== "never_linked" && data.state !== "linked" && data.state !== "unlinked")
    || typeof data.connection_required !== "boolean" || typeof data.available !== "boolean"
    || !["not_linked", "pending", "ready", "unavailable"].includes(String(data.readiness))
    || (data.state === "linked") === (data.readiness === "not_linked")) {
    return { error: "link_state_unavailable" };
  }
  return {
    state: data.state, connectionRequired: data.connection_required, available: data.available,
    readiness: data.readiness as AppConnectionState["readiness"],
    ...(data.state === "unlinked" ? { cleanup: ["pending", "complete", "unconfirmed"].includes(String(data.cleanup))
      ? data.cleanup as NonNullable<AppConnectionState["cleanup"]> : "unconfirmed" as const } : {}),
  };
}

/** Read-only fallback for a disabled app. It cannot confer launch eligibility. */
export function inactiveAppConnection(rows: unknown, appId: string): AppConnectionState | { error: AppLinkStateError } {
  if (object(rows) && rows.reason === "membership_inactive") return { error: "membership_inactive" };
  if (!Array.isArray(rows) || rows.length !== 1 || rows[0]?.app_id !== appId) return { error: "link_state_unavailable" };
  const state = rows[0].state;
  return projectAppConnectionState({
    state, available: false, connection_required: false, readiness: state === "linked" ? "unavailable" : "not_linked",
  });
}

/** Public projection only; the RPC's identity material stays inside this boundary. */
export async function readAppConnectionState(
  userId: string,
  service: SupabaseClient,
  appId: string,
): Promise<AppConnectionState | { error: AppLinkStateError }> {
  if (!UUID_PATTERN.test(userId) || !UUID_PATTERN.test(appId)) return { error: "link_state_unavailable" };
  try {
    const { data, error } = await service.schema("atum").rpc("app_connection_state", {
      target_user_id: userId, target_app_id: appId,
    });
    if (error || !object(data)) return { error: "link_state_unavailable" };
    if (data.state === "unavailable" && data.reason === "membership_inactive") return { error: "membership_inactive" };
    if (data.state === "unavailable" && data.reason === "app_inactive") {
      const result = await service.schema("atum").rpc("app_owner_link_states", { target_user_id: userId, target_app_id: appId });
      return inactiveAppConnection(result.error ? null : result.data, appId);
    }
    return projectAppConnectionState(data);
  } catch { return { error: "link_state_unavailable" }; }
}

/** MAS principal lane over the same authority, not a GoTrue user or shadow account. */
export async function readMatrixAppConnectionState(principal: string, service: SupabaseClient, appId: string) {
  if (!UUID_PATTERN.test(principal) || !UUID_PATTERN.test(appId)) return { error: "link_state_unavailable" as const };
  try {
    const { data, error } = await service.schema("atum").rpc("matrix_app_connection_state", {
      target_principal: principal, target_app_id: appId,
    });
    return error ? { error: "link_state_unavailable" as const } : projectAppConnectionState(data);
  } catch { return { error: "link_state_unavailable" as const }; }
}

export type MatrixAppConnectionStateEntry = AppConnectionState | { error: "link_state_unavailable" };

export type MatrixAppConnectionStatesBatchResult =
  | { status: "ready"; states: ReadonlyMap<string, MatrixAppConnectionStateEntry> }
  | { status: "missing_rpc" }
  | { status: "unavailable" };

/**
 * 0680 single-RPC preload for all listed apps' Matrix connection states.
 * Returns `missing_rpc` ONLY when PostgREST/Postgres confirms `matrix_app_connection_states_batch`
 * itself is not yet installed (wrapper-scoped 42883/PGRST202); inner missing-function errors or
 * real database outages return `unavailable` and never silently trigger a per-app fallback.
 */
export async function readMatrixAppConnectionStatesBatch(
  principal: string,
  service: SupabaseClient,
  appIds: readonly string[],
): Promise<MatrixAppConnectionStatesBatchResult> {
  if (!UUID_PATTERN.test(principal)) return { status: "unavailable" };
  const uniqueIds = [...new Set(appIds.filter(id => UUID_PATTERN.test(id)))].sort();
  if (uniqueIds.length === 0) return { status: "ready", states: new Map() };
  if (uniqueIds.length > 100) return { status: "unavailable" };
  try {
    const { data, error } = await service.schema("atum").rpc("matrix_app_connection_states_batch", {
      target_principal: principal,
      target_app_ids: uniqueIds,
    });
    if (error) {
      return isMissingPgWrapperRpcError("matrix_app_connection_states_batch", error) ? { status: "missing_rpc" } : { status: "unavailable" };
    }
    if (!object(data)) return { status: "unavailable" };
    const states = new Map<string, MatrixAppConnectionStateEntry>();
    for (const appId of uniqueIds) {
      states.set(appId, projectAppConnectionState(data[appId]));
    }
    return { status: "ready", states };
  } catch {
    return { status: "unavailable" };
  }
}

type AppLinkStateResult =
  | { state: AppLinkPublicState }
  | { error: AppLinkStateError };

export type AppLinkInventoryStateResult =
  | { state: AppLinkPublicState }
  | { state: "app_inactive" }
  | { error: AppLinkStateError };

function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

/**
 * Read the database-owned app-link lifecycle while distinguishing SQL's explicit
 * `{ state: "unavailable", reason: "app_inactive" }` (absent or disabled app row)
 * from genuine lookup failures and `membership_inactive`.
 */
export async function readAppLinkStateWithAppAvailability(
  userId: string,
  service: SupabaseClient,
  appId: string,
): Promise<AppLinkInventoryStateResult> {
  if (!UUID_PATTERN.test(userId) || !UUID_PATTERN.test(appId)) {
    return { error: "link_state_unavailable" };
  }

  try {
    const { data, error } = await service.schema("atum").rpc("app_link_state", {
      target_user_id: userId,
      target_app_id: appId,
    });
    if (error || !object(data) || typeof data.state !== "string") {
      return { error: "link_state_unavailable" };
    }
    if (data.state === "never_linked" || data.state === "linked" || data.state === "unlinked") {
      return { state: data.state };
    }
    if (data.state === "unavailable" && data.reason === "app_inactive") {
      return { state: "app_inactive" };
    }
    if (data.state === "unavailable" && data.reason === "membership_inactive") {
      return { error: "membership_inactive" };
    }
    return { error: "link_state_unavailable" };
  } catch {
    return { error: "link_state_unavailable" };
  }
}

/**
 * Read the database-owned app-link lifecycle without projecting pairwise
 * subjects, installation ids, epochs, or internal inconsistency reasons to a
 * client. Ordinary absence and a deliberate unlink remain distinct so the UI
 * can say Connect versus Reconnect without treating either as an error.
 */
export async function readAppLinkState(
  userId: string,
  service: SupabaseClient,
  appId: string,
): Promise<AppLinkStateResult> {
  const result = await readAppLinkStateWithAppAvailability(userId, service, appId);
  if ("state" in result && result.state === "app_inactive") {
    return { error: "link_state_unavailable" };
  }
  return result as AppLinkStateResult;
}

/** Trusted-only projection of the same lifecycle RPC. Never create a link on read. */
export async function readOwnedAppParticipant(
  userId: string,
  service: SupabaseClient,
  appId: string,
  expectedRef?: ParticipantRef,
): Promise<{ state: AppLinkPublicState; ref: ParticipantRef | null } | { error: AppLinkStateError | "participant_unavailable" }> {
  if (!UUID_PATTERN.test(userId) || !UUID_PATTERN.test(appId)) return { error: "participant_unavailable" };
  const expected = expectedRef === undefined ? null : ParticipantRefSchema.safeParse(expectedRef);
  if (expected && (!expected.success || expected.data.kind !== "app" || expected.data.id !== appId.toLowerCase())) {
    return { error: "participant_unavailable" };
  }
  try {
    const { data, error } = await service.schema("atum").rpc("app_link_state", {
      target_user_id: userId, target_app_id: appId,
    });
    if (error || !object(data)) return { error: "link_state_unavailable" };
    if (data.state === "unavailable" && data.reason === "membership_inactive") return { error: "membership_inactive" };
    if (data.state === "never_linked" || data.state === "unlinked") {
      return expectedRef ? { error: "participant_unavailable" } : { state: data.state, ref: null };
    }
    if (data.state !== "linked" || !Number.isSafeInteger(data.link_epoch) || Number(data.link_epoch) < 1) {
      return { error: "link_state_unavailable" };
    }
    const parsed = ParticipantRefSchema.safeParse({ kind: "app", id: appId, app_installation_id: data.installation_id });
    if (!parsed.success || parsed.data.kind !== "app") return { error: "link_state_unavailable" };
    if (expected?.success && expected.data.kind === "app" && expected.data.app_installation_id !== parsed.data.app_installation_id) {
      return { error: "participant_unavailable" };
    }
    return { state: "linked", ref: parsed.data };
  } catch { return { error: "link_state_unavailable" }; }
}

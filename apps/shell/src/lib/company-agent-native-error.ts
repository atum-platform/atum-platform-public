/** Bounded recovery reasons; never return arbitrary SQL messages. */
export const NATIVE_REASONS = ["busy", "generation_conflict", "request_conflict", "coordinate_conflict",
  "stale_writer", "stopped", "denied", "invalid", "unavailable"] as const;
export type NativeReason = typeof NATIVE_REASONS[number];
export function nativeReason(message: unknown): NativeReason | undefined {
  const reasons: Record<string, NativeReason> = {
    company_agent_home_busy: "busy", company_agent_home_generation_conflict: "generation_conflict",
    company_agent_home_request_conflict: "request_conflict", company_agent_native_conflict: "coordinate_conflict",
    company_agent_home_fenced: "stale_writer", company_agent_task_stopped: "stopped",
    matrix_denied: "denied", matrix_invalid: "invalid", matrix_unavailable: "unavailable",
  };
  return typeof message === "string" && Object.hasOwn(reasons, message) ? reasons[message] : undefined;
}

export function nativeRpcError(name: string, error: { code?: string | null; message?: string | null }): Error | undefined {
  if (!["company_agent_home", "company_agent_native_dispatch", "company_agent_native_recovery", "company_agent_presentation_cleanup"].includes(name)) return undefined;
  const status = error.code === "22023" ? 400 : error.code === "42501" ? 403
    : error.code === "PT409" ? 409 : 503;
  return Object.assign(new Error("company_agent_authority"), { status,
    reason: nativeReason(error.message) ?? (status === 400 ? "invalid" : status === 403 ? "denied" : "unavailable") });
}

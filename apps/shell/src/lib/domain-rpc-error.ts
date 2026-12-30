import { nativeRpcError } from "./company-agent-native-error.ts";
import { CloudAuthorityError, cloudRpcError } from "./cloud-execution-authority.ts";
import { MatrixAuthorityError, hireRefusalDetails, matrixRpcError } from "./matrix-authority.ts";

// How a SQL error from an atum.* RPC becomes the domain's redacted error. One mapping for the
// Shell's PostgREST adapter (matrix-domain-server.ts), the S1 seam and the H2 realm DA host
// (deploy/s1-realm/da-host.mjs): cloud, Drive and S1 functions keep their frozen contract reasons
// (DETAIL, SQLSTATE PT409 for a conflict); everything else is a bare status. No SQL text escapes.
export interface RpcErrorShape { code?: string | null; message?: string | null; details?: string | null; hint?: string | null }

export class DeviceSshKeysShapeError extends CloudAuthorityError {
  constructor() { super(400, "invalid"); }
}

export function reasonedRpc(name: string): boolean {
  return name.startsWith("cloud_") || name.startsWith("drive_") || name.startsWith("device_service") || name.startsWith("device_ssh_")
    || name.startsWith("matrix_execution_")
    || name.startsWith("matrix_model_choice_")
    || name === "matrix_agents_model_bootstrap"
    || name.startsWith("google_")
    || name.startsWith("provider_connection_")
    || name === "matrix_agent_set_answering_mode";
}

export function domainRpcError(name: string, error: RpcErrorShape): Error {
  // The bot editor distinguishes CAS conflicts and handle collisions. Keep only
  // these closed codes and the 30-day delay before the generic one-day cap.
  if (name === "company_bot_profile_write" || name === "company_bot_handle") {
    if (error.code === "PT409" && (error.message === "revision_conflict"
      || error.message === "alias_reserved" || error.message === "alias_unavailable")) {
      return Object.assign(new Error(error.message), { code: "PT409", status: 409 });
    }
    if (error.code === "PT429" && error.message === "alias_rename_too_soon") {
      const seconds = Number(error.details);
      if (Number.isSafeInteger(seconds) && seconds >= 1 && seconds <= 2592000)
        return Object.assign(new Error("alias_rename_too_soon"), { code: "PT429", status: 429, details: String(seconds) });
      return new MatrixAuthorityError(503);
    }
    if (error.code === "22023") {
      if (error.message === "assistant_name_reserved")
        return Object.assign(new Error("assistant_name_reserved"), { code: "22023", status: 400 });
      return new MatrixAuthorityError(400);
    }
  }
  if (name === "device_ssh_authorized_keys" && error.code === "P0001"
    && error.message === "matrix_invalid" && error.details === "invalid") return new DeviceSshKeysShapeError();
  if (name.startsWith("chat_memory_")) {
    if (error.code === "22023" || error.message === "chat_memory_invalid") return new MatrixAuthorityError(400);
    if (error.code === "42501" || error.message === "chat_memory_denied") return new MatrixAuthorityError(403);
    return new MatrixAuthorityError(503);
  }
  if (name.startsWith("audience_")) {
    switch (error.code) {
      case "22023": return new MatrixAuthorityError(400);
      case "42501": return new MatrixAuthorityError(403);
      case "PT409": return new MatrixAuthorityError(409);
      case "PT429": return new MatrixAuthorityError(429);
      default: return new MatrixAuthorityError(503);
    }
  }
  if (name.startsWith("google_mcp_")) {
    if (error.message === "owner_turn_required" && error.code === "P0001")
      return new CloudAuthorityError(403, "owner_turn_required");
    if (error.message === "matrix_denied" || error.message === "google_route_unavailable") {
      const disconnected = ["google_mcp_prepare", "google_mcp_human_prepare"].includes(name)
        && error.message === "matrix_denied" && error.details === "not_connected";
      return new CloudAuthorityError(403, disconnected ? "not_connected" : "not_eligible");
    }
    return new CloudAuthorityError(503, "unavailable");
  }
  if (name === "owner_chats_agent_binding")
    return new MatrixAuthorityError(error.code === "42501" && error.message === "matrix_denied" ? 403 : 503);
  if (name === "agent_runtime_chats_binding" && ["P0001", "55000", "42501"].includes(error.code ?? "")
    && ["runtime_credential_denied", "runtime_stale", "runtime_ineligible", "matrix_denied"].includes(error.message ?? ""))
    return new MatrixAuthorityError(403);
  // G14's host backends (0473): the bearer's G12 denials are 403; invalid shape 400; anything else stays bare.
  if (["agent_runtime_file_operation", "agent_runtime_google_prepare", "agent_runtime_google_confirm",
    "agent_runtime_agent_profiles", "agent_runtime_host_contacts", "agent_runtime_t3_mcp_servers", "agent_runtime_work_enrollments", "agent_runtime_work_settlements", "agent_runtime_work_subscriptions", "agent_runtime_work_selection"].includes(name)) {
    if (["P0001", "55000", "42501"].includes(error.code ?? "")
      && ["runtime_credential_denied", "runtime_stale", "runtime_ineligible", "matrix_denied"].includes(error.message ?? ""))
      return name.startsWith("agent_runtime_google_") && error.message === "matrix_denied"
        ? new CloudAuthorityError(403, error.details === "not_connected" ? "not_connected" : "not_eligible")
        : new MatrixAuthorityError(403);
    if (error.message === "matrix_invalid") return new MatrixAuthorityError(400);
    return new MatrixAuthorityError(503);
  }
  if(name.startsWith("mac_route_")) {
    if(error.message === "matrix_not_found")return new MatrixAuthorityError(404);
    if(error.message === "matrix_denied")return new CloudAuthorityError(403,"revoked");
    return new CloudAuthorityError(503,"mac_route_unavailable");
  }
  const native = nativeRpcError(name, error);
  if (native) return native;
  if (["matrix_agent_create_begin", "matrix_agent_create_finish", "matrix_open_agent_hire", "agent_hire_renew"].includes(name)
      && error.message === "ledger_insufficient_protons") {
    return new MatrixAuthorityError(409, undefined, undefined, undefined, "hire_insufficient_protons",
      hireRefusalDetails(error.details));
  }
  // company-funding/2.1: the actor's own wallet cannot cover a transfer to the company.
  if (name === "company_wallet_fund_from_member" && error.message === "ledger_insufficient_protons")
    return new MatrixAuthorityError(409, undefined, undefined, undefined, "insufficient_protons");
  if (name.startsWith("browser_")) {
    const reason = typeof error.details === "string" && [
      "invalid", "binding_invalid", "unknown_signer", "forged_controller_signature", "hpke_key_id_mismatch",
      "stale_attachment_epoch", "forged_sender", "wrong_owner", "wrong_agent", "wrong_recipient",
      "erase_pending_offline", "request_conflict", "wrong_state", "signature_expired", "replayed_import_id",
    ].includes(error.details) ? error.details : undefined;
    if (reason) return new CloudAuthorityError(error.code === "PT409" || reason === "request_conflict" || reason === "replayed_import_id" ? 409
      : reason === "binding_invalid" ? 503
      : ["invalid", "hpke_key_id_mismatch", "wrong_state"].includes(reason) ? 400 : 403, reason);
  }
  if (name.startsWith("agent_home_") || name === "matrix_agent_home_read") {
    if (error.code === "22023") return new MatrixAuthorityError(400);
    if (error.code === "42501") return new MatrixAuthorityError(403);
    if (error.code === "PT404") return new MatrixAuthorityError(404);
    if (name === "agent_home_model_application_report" && error.code === "PT409"
      && ["wrong_device", "stale_home", "active_move_changed", "stale_choice_revision",
        "stale_catalog_revision", "choice_mismatch", "idempotency_conflict"].includes(error.message ?? "")) {
      return new CloudAuthorityError(409, error.message!);
    }
    if (name === "agent_home_owner_bearer_replay_admit" && error.code === "PT409"
      && error.message === "agent_home_idempotency_conflict") {
      return new CloudAuthorityError(409, "idempotency_conflict");
    }
    // Global move IDs and per-agent Matrix transaction IDs are database uniqueness fences.
    // A reuse race is a domain conflict, not an internal error.
    if (error.code === "PT409" && error.message === "agent_home_publication_in_flight") {
      return new MatrixAuthorityError(409, undefined, 1, undefined, "agent_home_publication_in_flight");
    }
    if (error.code === "PT409" && error.message?.startsWith("agent_home_archive_")) {
      return new MatrixAuthorityError(409, undefined, 1, undefined, error.message as never);
    }
    if (["agent_home_publication_enqueue", "agent_home_unledgered_publication_enqueue"].includes(name) && error.code === "PT409"
      && error.message === "agent_home_idempotency_conflict") {
      return new MatrixAuthorityError(409, undefined, undefined, undefined, "agent_home_publication_changed_replay");
    }
    if (["agent_home_publication_enqueue", "agent_home_unledgered_publication_enqueue"].includes(name) && error.code === "PT429"
      && error.message === "agent_home_publication_queue_full") {
      return new MatrixAuthorityError(429, undefined, 60, undefined, "agent_home_publication_queue_full");
    }
    if (error.code === "PT409" || (error.code === "23505"
      && (name === "agent_home_move_request" || name === "agent_home_publication_enqueue"
        || name === "agent_home_unledgered_publication_enqueue"))) {
      return new MatrixAuthorityError(409);
    }
    if (error.code === "PT503") return new MatrixAuthorityError(503);
  }
  // The legacy owner-user pair and the principal-aware Matrix pair (0245) share one contract. The Matrix pair's
  // not-found is matrix_not_found (404 below); both families refuse a bad snapshot as 400, a stale CAS is PT409.
  if (name === "desktop_read_assistant_memory" || name === "desktop_write_assistant_memory"
    || name === "matrix_read_agent_memory" || name === "matrix_write_agent_memory") {
    if (error.code === "P0002" || error.message === "assistant_not_found") return new MatrixAuthorityError(404);
    if (error.code === "22023" && error.message === "invalid_memory") return new MatrixAuthorityError(400);
  }
  if (name.startsWith("work_phone_") || name.startsWith("work_project_")) {
    const detail = typeof error.details === "string" ? error.details : undefined;
    if (error.message === "matrix_not_found") {
      return new MatrixAuthorityError(404);
    }
    if (error.code === "PT409" || error.message === "matrix_conflict") {
      return new CloudAuthorityError(
        409,
        detail && ["stale_epoch", "phone_limit_reached", "key_in_use"].includes(detail) ? detail : "request_conflict",
      );
    }
    if (error.message === "matrix_denied") {
      return new CloudAuthorityError(
        403,
        detail && ["capability_off", "phone_revoked", "host_revoked", "host_restricted", "not_paired", "phone_unknown"].includes(detail)
          ? detail
          : "capability_off",
      );
    }
    if (error.message === "matrix_invalid") {
      return new CloudAuthorityError(
        400,
        detail === "bad_signature" ? "bad_signature" : "invalid",
      );
    }
    return new CloudAuthorityError(503, "unavailable");
  }
  // atum.work-route/1.9. A refused device never says which one or why, and an outage never reads as "no saved order".
  if (name.startsWith("work_relay_priority_")) {
    if (error.code === "PT409" || error.message === "matrix_conflict" || error.details === "selection_revision") {
      return new CloudAuthorityError(409, "matrix_conflict");
    }
    if (error.code === "22023" || error.message === "matrix_invalid") return new CloudAuthorityError(400, "invalid");
    if (error.message === "matrix_denied" || error.message === "matrix_not_found") return new MatrixAuthorityError(403);
    return new CloudAuthorityError(503, "unavailable");
  }
  if (name === "work_floor_read" || name.startsWith("company_work_")) {
    if (error.message === "matrix_not_found") return new MatrixAuthorityError(404);
    if (error.message === "matrix_denied") return new CloudAuthorityError(403, "authority_denied");
    if (error.message === "matrix_invalid") return new CloudAuthorityError(400, "bad_signature");
    if (error.code === "PT409" || error.message === "matrix_conflict") {
      return new CloudAuthorityError(409, "stale_binding");
    }
    return new CloudAuthorityError(503, "unavailable");
  }
  if (reasonedRpc(name)) {
    const denial = cloudRpcError(error);
    if (denial) return denial;
  }
  return matrixRpcError(error);
}

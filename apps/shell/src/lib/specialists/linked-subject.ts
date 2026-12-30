import "server-only";

import { createServiceRoleClient } from "@/lib/supabase/service";

// These exact validators intentionally mirror the byte-pinned dispatcher seam.
// Consolidate them only in a separately reviewed assembly-lock refresh.
const EXACT_PAIRWISE_SUBJECT = /^ps_[A-Za-z0-9_-]{43}$/u;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

export type SpecialistSubjectResolution =
  | { ok: true; subjectId: string; installationId: string | null; linked: boolean }
  | { ok: false; error: "server_not_configured" | "linked_subject_unavailable" };

/** The existing connection state decides whether a legacy or pairwise subject is permitted. */
export async function resolveLinkedSpecialistSubject(userId: string, specialistId: string): Promise<SpecialistSubjectResolution> {
  return resolveSubject(userId, specialistId, false);
}

/** New private surfaces always require a settled pairwise identity. */
export async function resolveRequiredLinkedSpecialistSubject(userId: string, specialistId: string): Promise<SpecialistSubjectResolution> {
  return resolveSubject(userId, specialistId, true);
}

async function resolveSubject(userId: string, specialistId: string, requireLinked: boolean): Promise<SpecialistSubjectResolution> {
  let service;
  try { service = createServiceRoleClient(); }
  catch { return { ok: false, error: "server_not_configured" }; }
  if (!service) return { ok: false, error: "server_not_configured" };
  try {
    const atum = service.schema("atum");
    const { data: app, error: appError } = await atum.from("apps").select("id")
      .eq("slug", specialistId).eq("status", "active").maybeSingle();
    if (appError || !app?.id || !UUID.test(app.id)) return { ok: false, error: "linked_subject_unavailable" };
    const { data, error } = await atum.rpc("app_connection_state", {
      target_user_id: userId, target_app_id: app.id,
    });
    if (error || !data || typeof data.connection_required !== "boolean") return { ok: false, error: "linked_subject_unavailable" };
    if (data.connection_required && (data.available !== true || data.readiness !== "ready")) {
      return { ok: false, error: "linked_subject_unavailable" };
    }
    // Compatibility is positive authority, never a fallback on null, withdrawal
    // or a failed read. Cut-over apps cannot provision through this path.
    if (!requireLinked && !data.connection_required && data.state === "never_linked") {
      return { ok: true, subjectId: userId, installationId: null, linked: false };
    }
    const subjectId = typeof data.pairwise_subject === "string" ? data.pairwise_subject : "";
    const installationId = typeof data.installation_id === "string" ? data.installation_id : "";
    if (data.state !== "linked" || !EXACT_PAIRWISE_SUBJECT.test(subjectId) || !UUID.test(installationId)
      || !Number.isSafeInteger(data.link_epoch) || data.link_epoch < 1) {
      return { ok: false, error: "linked_subject_unavailable" };
    }
    return { ok: true, subjectId, installationId, linked: true };
  } catch { return { ok: false, error: "linked_subject_unavailable" }; }
}

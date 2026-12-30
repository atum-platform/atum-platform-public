import { pathToFileURL } from "node:url";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export function parseCorrectionArgs(argv) {
  argv = argv.filter((value) => value !== "--");
  const values = new Map();
  for (let index = 0; index < argv.length; index += 2) {
    const flag = argv[index];
    const value = argv[index + 1];
    if (!flag?.startsWith("--") || value === undefined) throw new Error("arguments_must_be_flag_value_pairs");
    values.set(flag, value);
  }
  const reservationId = values.get("--reservation-id") ?? "";
  const actual = values.get("--actual-microcredits") ?? "";
  const reason = values.get("--reason") ?? "";
  const projectRef = values.get("--project-ref") ?? "";
  if (!UUID.test(reservationId)) throw new Error("reservation_id_must_be_uuid");
  if (!/^(0|[1-9][0-9]*)$/.test(actual) || BigInt(actual) > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw new Error("actual_microcredits_must_be_nonnegative_safe_integer");
  }
  if (reason.length < 3 || reason.length > 500) throw new Error("reason_must_be_3_to_500_characters");
  if (values.get("--confirm") !== reservationId) throw new Error("confirm_must_equal_reservation_id");
  if (values.get("--confirm-actual-microcredits") !== actual) throw new Error("confirm_actual_must_equal_actual_microcredits");
  if (!/^(local|[a-z]{20})$/.test(projectRef)) throw new Error("project_ref_invalid");
  return { reservationId, actualMicrocredits: Number(actual), reason, projectRef };
}

function projectRefFromUrl(value) {
  const url = new URL(value);
  if (new Set(["127.0.0.1", "localhost"]).has(url.hostname)) return "local";
  const match = /^([a-z]{20})\.supabase\.co$/.exec(url.hostname);
  return match?.[1] ?? null;
}

async function rpc(baseUrl, serviceRoleKey, name, body) {
  const response = await fetch(`${baseUrl.replace(/\/$/, "")}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: {
      apikey: serviceRoleKey,
      authorization: `Bearer ${serviceRoleKey}`,
      "content-type": "application/json",
      "accept-profile": "atum",
      "content-profile": "atum",
    },
    body: JSON.stringify(body),
    redirect: "error",
  });
  if (!response.ok) throw new Error(`${name}_failed_http_${response.status}`);
  const text = await response.text();
  return text ? JSON.parse(text) : null;
}

export async function runCorrection({ argv = process.argv.slice(2), env = process.env } = {}) {
  const input = parseCorrectionArgs(argv);
  const baseUrl = env.NEXT_PUBLIC_SUPABASE_URL;
  const serviceRoleKey = env.SUPABASE_SERVICE_ROLE_KEY;
  if (!baseUrl || !serviceRoleKey) throw new Error("supabase_service_environment_required");
  if (projectRefFromUrl(baseUrl) !== input.projectRef) throw new Error("supabase_project_ref_mismatch");
  const target = { target_reservation_id: input.reservationId };
  const before = await rpc(baseUrl, serviceRoleKey, "owner_managed_reconciliation_snapshot", target);
  if (before?.status !== "reconciliation_pending") throw new Error(`reservation_not_pending_${before?.status ?? "unknown"}`);
  await rpc(baseUrl, serviceRoleKey, "correct_owner_managed_reconciliation", {
    ...target,
    p_actual_microcredits: input.actualMicrocredits,
    reason: input.reason,
  });
  const after = await rpc(baseUrl, serviceRoleKey, "owner_managed_reconciliation_snapshot", target);
  if (after?.status !== "corrected" || after?.actual_microcredits !== input.actualMicrocredits) {
    throw new Error("correction_postcondition_failed");
  }
  return { before, after };
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  runCorrection().then((result) => {
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
  }).catch((error) => {
    process.stderr.write(`owner-managed correction failed: ${error.message}\n`);
    process.exitCode = 1;
  });
}

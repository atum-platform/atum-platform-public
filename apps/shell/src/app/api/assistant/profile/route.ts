import "server-only";

import { isAssistantNameErrorCode } from "@atum/protocol";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export async function GET() {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return Response.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return Response.json({ error: "unauthorized" }, { status: 401 });
  const { data, error } = await service.schema("atum").from("handles").select("display_name, assistant_name, assistant_naming_state").eq("user_id", user.id).single();
  if (error || !data) return Response.json({ error: "profile_load_failed" }, { status: 500 });
  return Response.json({ display_name: data.display_name, assistant_name: data.assistant_name, assistant_naming_state: data.assistant_naming_state });
}

export async function POST(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return Response.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return Response.json({ error: "unauthorized" }, { status: 401 });

  const body = await request.json().catch(() => null) as {
    assistant_name?: unknown;
    skipped?: unknown;
  } | null;

  /*
   * Skipping is an ANSWER, not a name. The naming state machine (0007) already
   * has a shape for it — `done` with a NULL name — and the display then falls
   * back to the product name.
   *
   * The gate used to skip by persisting the handle it had generated for
   * display (`adjective-noun-4digits`), which made every skipping account's
   * assistant read as `hien-sao-6974` in the roster and chat header, marked
   * `done` as though the person had chosen it. Nobody chose it.
   */
  const skipped = body?.skipped === true;
  if (!skipped && typeof body?.assistant_name !== "string") {
    return Response.json({ error: "assistant_name_invalid" }, { status: 422 });
  }

  /*
   * This name is the default assistant's (handles.assistant_name mirrors it, 0085), so it
   * obeys the same rules as every other assistant name, checked and normalized by the
   * database (0192): the stored form comes back, or the reason it cannot be stored.
   */
  let assistantName: string | null = null;
  if (!skipped) {
    const { data: checked, error: checkError } = await service.schema("atum")
      .rpc("assistant_name_check", { p_name: body?.assistant_name, p_is_default: true });
    const refused = nameRefusal(checkError);
    if (refused) return Response.json({ error: refused }, { status: 422 });
    if (checkError || typeof checked?.name !== "string") return Response.json({ error: "profile_save_failed" }, { status: 500 });
    assistantName = checked.name;
  }

  const { data, error } = await service.schema("atum").from("handles")
    .update({ assistant_name: assistantName, assistant_naming_state: "done" })
    .eq("user_id", user.id)
    .select("assistant_name, assistant_naming_state")
    .single();
  const refused = nameRefusal(error);
  if (refused) return Response.json({ error: refused }, { status: 422 });
  if (error || !data) return Response.json({ error: "profile_save_failed" }, { status: 500 });
  return Response.json(data);
}

/** A refused name, by the rule's own code or by the name constraints (0192); never a 500. */
function nameRefusal(error: { code?: string; message?: string } | null) {
  if (!error) return null;
  if (isAssistantNameErrorCode(error.message)) return error.message;
  if (error.code === "23514" && /\b(handles_assistant_name_valid|assistants_display_name_valid)\b/.test(error.message ?? "")) {
    return "assistant_name_invalid";
  }
  return null;
}

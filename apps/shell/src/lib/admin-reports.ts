// Moderation queue for People › Reports: up to 200 open legacy `atum.reports`,
// oldest first, with the reported message (or a recalled placeholder). Read-only.
// Callers must pass the owner gate (`admittedAdmin`) before calling this.
import type { createServiceRoleClient } from "@/lib/supabase/service";

export interface AdminReport {
  id: string;
  reporterUserId: string | null;
  reportedUserId: string | null;
  conversationId: string | null;
  messageId: string | null;
  reason: string;
  note: string | null;
  autoBlocked: boolean;
  createdAt: string;
  /** Evidence for the moderation drill-down only; never shown outside People › Reports. */
  message: { recalled: boolean; content: string | null } | null;
}

export type AdminReportsResult = { ok: true; reports: AdminReport[]; count: number; oldestAt: string | null; readAt: string } | { ok: false; readAt: string };

export async function loadAdminReports(
  client: NonNullable<ReturnType<typeof createServiceRoleClient>>, includeEvidence: boolean,
): Promise<AdminReportsResult> {
  const readAt = new Date().toISOString();
  try {
    const atum = client.schema("atum");
    const { data: reports, error, count } = await atum.from("reports")
      .select("id, reporter_user_id, reported_user_id, conversation_id, message_id, reason, note, auto_blocked, created_at", { count: "exact" })
      .eq("status", "open")
      .order("created_at", { ascending: true })
      .order("id", { ascending: true })
      .limit(includeEvidence ? 200 : 1);
    if (error || !reports || count === null) return { ok: false, readAt };
    const messageIds = includeEvidence ? reports.flatMap((report) => report.message_id ? [report.message_id] : []) : [];
    const { data: messages, error: messagesError } = messageIds.length > 0
      ? await atum.from("messages").select("id, content, recalled_at").in("id", messageIds)
      : { data: [], error: null };
    if (messagesError) return { ok: false, readAt };
    const byId = new Map((messages ?? []).map((message) => [message.id, message]));
    return {
      ok: true,
      readAt,
      count,
      oldestAt: reports[0]?.created_at ?? null,
      reports: (includeEvidence ? reports : []).map((report) => {
        const message = report.message_id ? byId.get(report.message_id) : undefined;
        return {
          id: report.id,
          reporterUserId: report.reporter_user_id,
          reportedUserId: report.reported_user_id,
          conversationId: report.conversation_id,
          messageId: report.message_id,
          reason: report.reason,
          note: report.note,
          autoBlocked: report.auto_blocked,
          createdAt: report.created_at,
          message: message ? { recalled: Boolean(message.recalled_at), content: message.recalled_at ? null : message.content } : null,
        };
      }),
    };
  } catch {
    return { ok: false, readAt };
  }
}

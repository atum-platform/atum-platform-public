import "server-only";

import { handleSesFeedback, type FeedbackEvent, type FeedbackResponse } from "./ses-feedback.ts";
import { createServiceRoleClient } from "./supabase/service.ts";

/** The one SNS topic this deployment accepts (set only after the topic exists; unset = endpoint dark). */
export function sesFeedbackTopicArn(env: Record<string, string | undefined> = process.env): string | undefined {
  const value = env.ATUM_SES_FEEDBACK_TOPIC_ARN?.trim();
  return value ? value : undefined;
}

async function recordFeedback(event: FeedbackEvent) {
  const service = createServiceRoleClient();
  if (!service) throw new Error("store_unavailable");
  const { data, error } = await service.schema("atum").rpc("company_email_invitation_feedback_record", {
    p_message_id: event.messageId, p_kind: event.kind, p_at: event.at,
  });
  if (error || (data !== "recorded" && data !== "duplicate" && data !== "unmatched")) throw new Error("store_unavailable");
  return data as "recorded" | "duplicate" | "unmatched";
}

export function runSesFeedback(raw: string, messageType: string | null): Promise<FeedbackResponse> {
  return handleSesFeedback(raw, messageType, { expectedTopicArn: sesFeedbackTopicArn(), record: recordFeedback });
}

import "server-only";

import { createServiceRoleClient } from "@/lib/supabase/service";

const pairwiseSubjectPattern = /^ps_[A-Za-z0-9_-]{43}$/;
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export type ActionResourceAuthority = {
  subjectId: string;
  installationId: string;
};

export class ActionResourceAuthorityUnavailable extends Error {
  constructor() { super("action_resource_authority_unavailable"); }
}

export function parseActionResourceAuthority(value: unknown): ActionResourceAuthority | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const subjectId = (value as { subject_id?: unknown }).subject_id;
  const installationId = (value as { installation_id?: unknown }).installation_id;
  if (typeof subjectId !== "string" || !pairwiseSubjectPattern.test(subjectId)) return null;
  if (typeof installationId !== "string" || !uuidPattern.test(installationId)) return null;
  return { subjectId, installationId };
}

export async function resolveActionResourceAuthority(
  userId: string,
  appSlug: string,
  resourceId: string,
): Promise<ActionResourceAuthority | null> {
  const client = createServiceRoleClient();
  if (!client) throw new ActionResourceAuthorityUnavailable();
  const { data, error } = await client.schema("atum").rpc("resolve_action_resource_authority", {
    target_user_id: userId,
    target_app_slug: appSlug,
    target_resource_id: resourceId,
  });
  if (error) throw new ActionResourceAuthorityUnavailable();
  if (data === null) return null;
  const authority = parseActionResourceAuthority(data);
  if (!authority) throw new ActionResourceAuthorityUnavailable();
  return authority;
}

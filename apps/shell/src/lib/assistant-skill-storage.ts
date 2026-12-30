import { MAX_SKILL_BUNDLE_REQUEST_BYTES, SKILL_BUNDLE_BUCKET, validateSkillBundle } from './assistant-content.ts';
import type { createServiceRoleClient } from './supabase/service';

type Service = NonNullable<ReturnType<typeof createServiceRoleClient>>;

/** Private immutable bytes only. Caller must authorize the derived path first. */
export async function readAssistantSkillBundle(service: Service, path: string, sha256: string) {
  const { data, error } = await service.storage.from(SKILL_BUNDLE_BUCKET).download(path);
  if (error || !data || data.size > MAX_SKILL_BUNDLE_REQUEST_BYTES) return null;
  try {
    const bundle = validateSkillBundle(JSON.parse(await data.text()));
    return bundle?.sha256 === sha256 ? bundle : null;
  } catch { return null; }
}

/** Lost acknowledgements and concurrent identical uploads are idempotent;
 * an existing object is never overwritten, even on an ambiguous storage error. */
export async function writeAssistantSkillBundle(service: Service, path: string, sha256: string, bytes: Buffer) {
  const { error } = await service.storage.from(SKILL_BUNDLE_BUCKET)
    .upload(path, bytes, { contentType: 'application/json', upsert: false });
  return !error || !!await readAssistantSkillBundle(service, path, sha256);
}

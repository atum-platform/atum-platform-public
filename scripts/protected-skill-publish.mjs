#!/usr/bin/env node
/** Publish private instructions to an existing cloud_skill catalog item.
 * Metadata/prices still use catalog-publish.mjs. Bodies never enter that public
 * document. Default is a local-only validation; --apply uploads to the configured
 * service-role endpoint. The output never includes source, credentials or errors
 * returned by the database. Keep authoring files outside desktop build inputs.
 */
import { readFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';

const args = process.argv.slice(2);
const option = key => { const i = args.indexOf(key); return i < 0 ? null : args[i + 1]; };
const skill = option('--skill-id');
const file = option('--file');
try {
  if (!skill || !/^[a-z0-9][a-z0-9/_-]{0,127}$/.test(skill) || !file || file.startsWith('--'))
    throw new Error('Use --skill-id <catalog-id> --file <private-instructions.md> [--apply].');
  if (args.includes('--apply') && args.includes('--dry-run')) throw new Error('Choose either --dry-run or --apply.');
  const bytes = await readFile(file);
  if (!bytes.length || bytes.length > 16384) throw new Error('Private instructions must contain 1–16384 UTF-8 bytes.');
  const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  const sha256 = createHash('sha256').update(bytes).digest('hex');
  if (!args.includes('--apply')) {
    console.log(JSON.stringify({ skill_id: skill, bytes: bytes.length, sha256, action: 'validated_only' }));
  } else {
    const url = (process.env.SUPABASE_URL ?? process.env.NEXT_PUBLIC_SUPABASE_URL ?? '').replace(/\/+$/, '');
    const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
    if (!url || !key) throw new Error('Configured Supabase URL and service credential are required.');
    const target = new URL(url);
    if (target.protocol !== 'https:' && !['localhost', '127.0.0.1'].includes(target.hostname))
      throw new Error('Private source requires HTTPS outside localhost.');
    const response = await fetch(`${url}/rest/v1/rpc/publish_protected_skill_revision`, {
      method: 'POST', signal: AbortSignal.timeout(15000), headers: {
        apikey: key, authorization: `Bearer ${key}`, 'content-type': 'application/json',
        'accept-profile': 'atum', 'content-profile': 'atum',
      }, body: JSON.stringify({ target_skill_id: skill, private_instructions: text }),
    });
    if (!response.ok) throw new Error(`Publication failed (HTTP ${response.status}); check the cloud catalog item and service logs.`);
    const revision = await response.json();
    if (!Number.isSafeInteger(revision) || revision < 1) throw new Error('Publication response is unavailable; retry the same file.');
    console.log(JSON.stringify({ skill_id: skill, revision, sha256, action: 'published' }));
  }
} catch (error) {
  // File paths are caller input; network/database error bodies are never printed.
  console.error(error instanceof TypeError ? 'Invalid UTF-8 or unavailable publication service.' : error.message);
  process.exitCode = 1;
}

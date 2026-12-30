import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

/** The connection settings that name a file. Vercel functions hold environment variables, not
 * secret files, so each may instead be supplied as `<NAME>_B64`: the file's bytes in canonical
 * base64. An explicit path always wins. Total environment size on Vercel is 64 KB. */
const FILE_SETTINGS = [
  'ATUM_HOST_BRIDGE_CONFIG',
  'ATUM_HOST_BRIDGE_CA_FILE',
  'ATUM_SHELL_MTLS_CERT_FILE',
  'ATUM_SHELL_MTLS_KEY_FILE',
  'ATUM_SHELL_BRIDGE_CREDENTIAL_FILE',
] as const;
const MAX_BYTES = 24_576;

/** Writes each inline value to a private temporary file and points the path setting at it.
 * Names only, never values, appear in the error. Run once at server start, before any reader. */
export function materializeEnvFiles(env: Record<string, string | undefined> = process.env, base = tmpdir()): string[] {
  let dir: string | undefined;
  const written: string[] = [];
  for (const name of FILE_SETTINGS) {
    const inline = env[`${name}_B64`];
    if (inline === undefined || env[name]) continue;
    const bytes = Buffer.from(inline, 'base64');
    if (!bytes.length || bytes.length > MAX_BYTES || bytes.toString('base64') !== inline) {
      throw new Error(`connection_env_invalid:${name}_B64`);
    }
    dir ??= mkdtempSync(join(base, 'atum-shell-'));
    const path = join(dir, name.toLowerCase());
    writeFileSync(path, bytes, { mode: 0o600, flag: 'wx' });
    env[name] = path;
    delete env[`${name}_B64`];
    written.push(name);
  }
  return written;
}

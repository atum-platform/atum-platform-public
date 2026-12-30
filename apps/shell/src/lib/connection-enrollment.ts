import { BoundaryError } from './connection-device-flow.ts';
import type { SupervisorEnrollment } from './connection-mint.ts';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const HEX64_RE = /^[a-f0-9]{64}$/;

function parseConnectionEnrollments(rows: unknown, runtime = false): readonly SupervisorEnrollment[] {
  try {
    if (!Array.isArray(rows)) throw new Error();
    const hosts = new Set<string>();
    const result: SupervisorEnrollment[] = [];
    for (let i = 0; i < rows.length; i++) {
      if (!Object.hasOwn(rows, i)) throw new Error();
      const row = rows[i];
      // The runtime RPC returns exactly four fields. Do not admit inherited
      // authority or skip sparse entries as Array.map/every would.
      if (!row || typeof row !== 'object' || Array.isArray(row)
        || (runtime && Reflect.ownKeys(row).length !== 4)
        || !['computer','incarnation','digest','owners'].every(k => Object.hasOwn(row, k))) throw new Error();
      const {computer, incarnation, digest, owners} = row;
      if (typeof computer !== 'string' || !UUID_RE.test(computer) || hosts.has(computer)
        || typeof incarnation !== 'string' || !UUID_RE.test(incarnation)
        || typeof digest !== 'string' || !HEX64_RE.test(digest)
        || !Array.isArray(owners)) throw new Error();
      const allowed = new Set<string>();
      for (let j = 0; j < owners.length; j++) {
        if (!Object.hasOwn(owners, j)) throw new Error();
        const owner = owners[j];
        if (typeof owner !== 'string' || !UUID_RE.test(owner) || allowed.has(owner)) throw new Error();
        allowed.add(owner);
      }
      hosts.add(computer);
      result.push({computer, incarnation, digest, owners:[...allowed]});
    }
    return result;
  } catch { throw new BoundaryError(503); }
}

/** Reuse W3's trusted ATUM_HOST_BRIDGE_CONFIG document. An absent file enrolls nobody.
 * G6 hermes_usage_keys records billing authority, not host enrollment; never infer
 * runtime enrollment from the presence of an account connection or billing key. */
export function loadConnectionEnrollments(document?: string): readonly SupervisorEnrollment[] {
  if (document === undefined) return [];
  let parsed: unknown;
  try {
    parsed = JSON.parse(document);
  } catch { throw new BoundaryError(503); }
  return parseConnectionEnrollments((parsed as {enrollments?:unknown} | null)?.enrollments);
}

/** Re-read platform placement on every admission, including after external I/O. */
export async function runtimeConnectionEnrollments(
  rpc: (name: string, input: Record<string, unknown>) => Promise<unknown>,
): Promise<readonly SupervisorEnrollment[]> {
  return parseConnectionEnrollments(await rpc('agent_runtime_host_enrollments', {}), true);
}

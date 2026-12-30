// Runs against real SQL erasure bytes; optionally use C2a's actual namespace
// implementation through its existing tsx runner (no copied controller source).
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const c2a = process.env.ATUM_COMPANY_AGENT_C2A_SOURCE
  ? await import(pathToFileURL(process.env.ATUM_COMPANY_AGENT_C2A_SOURCE).href) : null;
let count = 0;
for (const line of readFileSync(process.argv[2], 'utf8').split('\n')) {
  if (!line.startsWith('NATIVE_ERASURE_JSON ')) continue;
  const {identity, namespace} = JSON.parse(line.slice('NATIVE_ERASURE_JSON '.length));
  const fields = {agentPrincipal: identity.agentPrincipal, company: identity.companyId, homeId: identity.homeId,
    kind: 'private', memberId: identity.memberId, membershipIncarnation: identity.membershipIncarnation};
  const bytes = createHash('sha256').update(`atum.company-agent-home/1:${JSON.stringify(fields)}`).digest().subarray(0, 16);
  bytes[6] = (bytes[6] & 15) | 128;
  bytes[8] = (bytes[8] & 63) | 128;
  const hex = bytes.toString('hex');
  const agent = `${hex.slice(0,8)}-${hex.slice(8,12)}-${hex.slice(12,16)}-${hex.slice(16,20)}-${hex.slice(20)}`;
  assert.deepEqual(namespace, {owner: identity.companyId, agent,
    objectPrefix: `v1/${identity.companyId}/${agent}/`, cachePath: ['company-agent','homes',agent,'home-cache']});
  if (c2a) {
    const actual = c2a.companyAgentHomeNamespace(identity);
    assert.equal(namespace.owner, actual.owner);
    assert.equal(namespace.agent, actual.agent);
    assert.deepEqual(namespace.cachePath, actual.cachePath);
  }
  count++;
}
assert.ok(count > 0, 'no real SQL erasure namespace exercised');
console.log(`COMPANY_AGENT_NAMESPACE_OK cases=${count} actual_c2a=${!!c2a}`);

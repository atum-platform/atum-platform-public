// Device service 1.7: the optional `work` block of the device record (self-work slice A, lane P). Author only this
// additive successor; 1.6 and every inherited fixture stay immutable. The block is `work.enrollment.facts` of
// atum.work-route/1 (spec/work-route/v1): its shape is mirrored here so a consumer of device-service sees it without
// reading the Work pack, and a relation test keeps the two identical.
import assert from 'node:assert/strict';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { additiveProblems } from './additivity.mjs';
import { json, packDigest } from './lib.mjs';

const baseDir = 'spec/device-service/v1.6';
const dir = 'spec/device-service/v1.7';
const base = JSON.parse(readFileSync(`${baseDir}/contract.json`, 'utf8'));
const work = JSON.parse(readFileSync('spec/work-route/v1/contract.json', 'utf8'));
const contract = structuredClone(base);
contract.version = '1.7';
contract.base = {
  contract: 'atum.device-service/1.6', path: baseDir,
  sha256: readFileSync(`${baseDir}/PINNED-SHA256`, 'utf8').trim(),
  rule: 'additive; inherited fixtures preserved byte for byte',
};
const files = new Map(base.pack_files.filter(file => file.startsWith('fixtures/'))
  .map(file => [file, readFileSync(`${baseDir}/${file}`)]));

// The Work facts, copied from the Work pack's own types so the two cannot drift (the relation test compares them).
const WORK_TYPES = ['hostname', 'work_url', 'team_domain', 'audience_tag', 'access_client_id', 'socket_path', 'gate_id'];
const rename = value => {
  if (Array.isArray(value)) return value.map(rename);
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).map(([key, item]) => [key,
      key === 'ref' && WORK_TYPES.includes(item) ? `work_${item}`
        : key === 'ref' && item === 'millis' ? 'timestamp_ms'
        : key === 'ref' && item === 'positive_integer' ? 'epoch'
        : rename(item)]));
  }
  return value;
};
for (const name of WORK_TYPES) contract.types[`work_${name}`] = rename(work.types[name]);
contract.types.work_enrollment_facts = rename(work.types.enrollment_facts);
contract.types.device_service_record.optional = { ...(contract.types.device_service_record.optional ?? {}), work: { ref: 'work_enrollment_facts' } };

// Fixtures: the existing record and list, with a work block; and the refusals the SQL and the Shell also enforce.
const record = JSON.parse(files.get('fixtures/device-service.response.json'));
const list = JSON.parse(files.get('fixtures/device-services.list.response.json'));
const owner = '5d0f6a52-3f6e-4b53-9f4d-6e1c2b7a8d90';
const workFacts = {
  surface: 'work', workHostname: 'work-0123456789abcdef0123456789abcdef.atumplatform.com',
  workUrl: 'https://work-0123456789abcdef0123456789abcdef.atumplatform.com/agent/mcp',
  accessTeamDomain: 'atumplatform.cloudflareaccess.com', accessAudienceTag: 'a'.repeat(64),
  accessClientIds: ['abcdefghijklmnop.access'], sessionDurationSeconds: 3600, socketPath: '/Users/nm/.atum/w/g.sock',
  gateId: { deviceServiceId: record.deviceServiceId, accountId: owner, routeEpoch: 3 },
};
const add = (file, message, value, expect, violation) => {
  files.set(file, Buffer.from(json(value)));
  contract.fixtures.push({ file, message, expect, ...expect === 'reject' ? { violation } : {} });
};
add('fixtures/device-service-work.response.json', 'device_service.response', { ...record, work: workFacts }, 'accept');
add('fixtures/device-service-work-grant.response.json', 'device_service.response',
  { ...record, work: { ...workFacts, workGrant: { acceptedAt: 1791014400000, routeEpoch: 3 } } }, 'accept');
add('fixtures/device-service-work-rotation.response.json', 'device_service.response',
  { ...record, work: { ...workFacts, accessClientIds: ['abcdefghijklmnop.access', 'bcdefghijklmnopq.access'] } }, 'accept');
add('fixtures/device-services-work.list.response.json', 'device_services.list.response',
  { deviceServices: [{ ...list.deviceServices[0], work: workFacts }, ...list.deviceServices.slice(1)] }, 'accept');
const refuse = (name, mutate, violation) => add(`fixtures/device-service-work-${name}.response.json`, 'device_service.response',
  { ...record, work: mutate(structuredClone(workFacts)) }, 'reject', violation);
refuse('three-client-ids', value => ({ ...value, accessClientIds: ['abcdefghijklmnop.access', 'bcdefghijklmnopq.access', 'cdefghijklmnopqr.access'] }), 'bound');
refuse('duplicate-client-ids', value => ({ ...value, accessClientIds: ['abcdefghijklmnop.access', 'abcdefghijklmnop.access'] }), 'unique');
refuse('no-client-id', value => ({ ...value, accessClientIds: [] }), 'bound');
refuse('client-secret', value => ({ ...value, accessClientSecret: 'x'.repeat(64) }), 'unknown_field');
refuse('agent-token-map', value => ({ ...value, agentTokens: { x: 'y' } }), 'unknown_field');
refuse('grant-field', value => ({ ...value, grant: 'G'.repeat(43) }), 'unknown_field');
refuse('short-audience', value => ({ ...value, accessAudienceTag: 'a'.repeat(63) }), 'bound');
refuse('upper-audience', value => ({ ...value, accessAudienceTag: 'A'.repeat(64) }), 'pattern');
refuse('http-url', value => ({ ...value, workUrl: value.workUrl.replace('https', 'http') }), 'pattern');
refuse('not-the-gate-path', value => ({ ...value, workUrl: value.workUrl.replace('/agent/mcp', '/mcp') }), 'pattern');
refuse('long-socket-path', value => ({ ...value, socketPath: '/' + 'a'.repeat(100) }), 'bound');
refuse('relative-socket-path', value => ({ ...value, socketPath: 'a/b.sock' }), 'pattern');
refuse('epoch-zero', value => ({ ...value, gateId: { ...value.gateId, routeEpoch: 0 } }), 'bound');
refuse('wrong-surface', value => ({ ...value, surface: 'ssh' }), 'const');
refuse('missing-gate', value => { delete value.gateId; return value; }, 'missing');
refuse('grant-extra', value => ({ ...value, workGrant: { acceptedAt: 1, routeEpoch: 1, by: 'x' } }), 'unknown_field');

assert.deepEqual(additiveProblems(base, contract), []);
files.set('README.md', Buffer.from(`# Device service 1.7

Adds the optional \`work\` block to the device record (\`device_service.response\` and each row of \`device_services.list.response\`):
the platform's \`work.enrollment.facts\` of \`atum.work-route/1\` (spec/work-route/v1), identical in shape. Absent means Work is not ready on
that Mac: an older Mac, a route not yet prepared, an audience tag not yet provisioned or no Access settings. A consumer that does not know
the block ignores it; 1.6 consumers keep working. The hostname, audience tag, team domain and Client ID(s) are platform-owned and are never
accepted from a client; the Mac reports its socket path, route epoch and consent through the Work operations of the same route
(\`work_enroll\`, spec/work-route/v1). The block carries no secret: the shared edge token's secret never enters the platform (decision D20).
Versions 1.3 to 1.6 and every inherited fixture remain immutable. The inherited frame profile stays 1.2.
`));
contract.pack_files = [...files.keys(), 'contract.json'].sort();
files.set('contract.json', Buffer.from(json(contract)));
files.set('PINNED-SHA256', Buffer.from(packDigest([...files].sort(([a], [b]) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) + '\n'));
mkdirSync(`${dir}/fixtures`, { recursive: true });
for (const [file, bytes] of files) {
  if (process.argv.includes('--check')) assert.deepEqual(readFileSync(`${dir}/${file}`), bytes, file);
  else writeFileSync(`${dir}/${file}`, bytes);
}

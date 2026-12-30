// Additive native SSH registry pack. Run directly to author only this new version.
import { readFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { obj, ref, str, int, arr, constant, enumOf, json, packDigest } from './lib.mjs';
const BASE = 'spec/device-service/v1.2';
const DIR = 'spec/device-service/v1.3';
export function buildDeviceService13() {
  const base = JSON.parse(readFileSync(`${BASE}/contract.json`, 'utf8'));
  const contract = structuredClone(base);
  contract.version = '1.3';
  contract.base = { contract: 'atum.device-service/1.2', path: BASE, sha256: readFileSync(`${BASE}/PINNED-SHA256`, 'utf8').trim(), rule: 'additive; legacy messages and fixtures preserved byte for byte' };
  const host = str(1, 253, '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?[.]mac[.]atumplatform[.]com$(?![\\s\\S])');
  const key = str(80, 80, '^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-P][A-Za-z0-9+/]{42}$');
  const native = obj({ host, user: str(1,32,'^[a-z_][a-z0-9_-]{0,31}$(?![\\s\\S])'), knownHost: key, epoch: int(1) });
  const row = structuredClone(base.types.controller_device_service);
  row.optional = { ...(row.optional ?? {}), nativeSsh: native };
  const published = obj({ agentId: ref('uuid'), publicKey: key, updatedAt: ref('timestamp_ms') });
  const request = op => obj({ executorId: ref('uuid'), operation: constant(op) });
  const messages = {
    'devices.list_native.request': request('list_native'),
    'devices.list_native.response': obj({ deviceServices: arr(row, { max: 64 }) }),
    'devices.ssh_publish_key.request': obj({ executorId: ref('uuid'), operation: constant('ssh_publish_key'), agentId: ref('uuid'), publicKey: key }),
    'devices.ssh_publish_key.response': published,
    'devices.ssh_enroll.request': obj({ operation: constant('ssh_enroll'), deviceServiceId: ref('uuid'), enrollmentEpoch: int(1, 2147483647), host, user: native.required.user, hostKey: key }),
    'devices.ssh_enroll.response': obj({ deviceServiceId: ref('uuid'), nativeSsh: native }),
    'devices.ssh_revoke.request': obj({ operation: constant('ssh_revoke'), deviceServiceId: ref('uuid') }),
    'devices.ssh_revoke.response': obj({ deviceServiceId: ref('uuid'), state: constant('revoked') }),
    'devices.ssh_authorized_keys.request': obj({ operation: constant('ssh_authorized_keys') }),
    'devices.ssh_authorized_keys.response': arr(published),
    'devices.ssh.refusal': obj({ error: enumOf(['matrix_403','matrix_409']), details: obj({ reason: enumOf(['not_eligible','stale_enrollment','key_conflict']) }) }),
  };
  contract.directions.native_registry = { description: 'Owner-authenticated or controller-bound native registry. Authority derives owner from bearer.', forbidden_fields: ['privateKey', 'private_key', 'owner'] };
  for (const [name,schema] of Object.entries(messages)) contract.messages[name] = { direction: 'native_registry', schema };
  const fixtures = new Map(base.pack_files.filter(f=>f.startsWith('fixtures/')).map(f=>[f,readFileSync(`${BASE}/${f}`)]));
  const add = (name,message,value,expect='accept',violation) => {
    const file = `fixtures/native-${name}.json`;
    fixtures.set(file,Buffer.from(json(value)));
    contract.fixtures.push({file,message,expect,...(violation?{violation}:{})});
  };
  const d = JSON.parse(readFileSync(`${BASE}/fixtures/devices.list.response.json`)).deviceServices[0];
  const publicKey = 'ssh-ed25519 '+Buffer.concat([Buffer.from('0000000b7373682d6564323535313900000020','hex'),Buffer.alloc(32,7)]).toString('base64');
  const route = {host:'founder.mac.atumplatform.com',user:'owner',knownHost:publicKey,epoch:d.enrollmentEpoch};
  const executorId = '18000000-0000-4000-8000-0000000000e1';
  const agentId = '18000000-0000-4000-8000-0000000000a1';
  const pub = {agentId,publicKey,updatedAt:1794873600000};
  add('list-request','devices.list_native.request',{executorId,operation:'list_native'});
  add('list-positive','devices.list_native.response',{deviceServices:[{...d,nativeSsh:route}]});
  for (const name of ['absent','epoch-stale','ssh-revoked']) add(`list-${name}`,'devices.list_native.response',{deviceServices:[d]});
  add('list-revoked-device','devices.list_native.response',{deviceServices:[]});
  add('list-cross-owner-refused','devices.ssh.refusal',{error:'matrix_403',details:{reason:'not_eligible'}});
  add('publish-request','devices.ssh_publish_key.request',{executorId,operation:'ssh_publish_key',agentId,publicKey});
  add('publish-positive','devices.ssh_publish_key.response',pub);
  for (const name of ['cross-owner','retired','sibling']) add(`publish-${name}-refused`,'devices.ssh.refusal',{error:'matrix_403',details:{reason:'not_eligible'}});
  add('publish-duplicate-refused','devices.ssh.refusal',{error:'matrix_409',details:{reason:'key_conflict'}});
  add('enroll-files-only-refused','devices.ssh.refusal',{error:'matrix_403',details:{reason:'not_eligible'}});
  add('enroll-request','devices.ssh_enroll.request',{operation:'ssh_enroll',deviceServiceId:d.deviceServiceId,enrollmentEpoch:d.enrollmentEpoch,host:route.host,user:route.user,hostKey:publicKey});
  add('enroll-response','devices.ssh_enroll.response',{deviceServiceId:d.deviceServiceId,nativeSsh:route});
  add('enroll-stale-refused','devices.ssh.refusal',{error:'matrix_409',details:{reason:'stale_enrollment'}});
  add('revoke-request','devices.ssh_revoke.request',{operation:'ssh_revoke',deviceServiceId:d.deviceServiceId});
  add('revoke-response','devices.ssh_revoke.response',{deviceServiceId:d.deviceServiceId,state:'revoked'});
  add('authorized-request','devices.ssh_authorized_keys.request',{operation:'ssh_authorized_keys'});
  add('authorized-positive','devices.ssh_authorized_keys.response',[pub]);
  add('authorized-retired-dropped','devices.ssh_authorized_keys.response',[]);
  add('publish-private-refused','devices.ssh_publish_key.request',{executorId,operation:'ssh_publish_key',agentId,publicKey:'-----BEGIN OPENSSH PRIVATE KEY-----'},'reject','pattern');
  add('publish-wrong-type-refused','devices.ssh_publish_key.request',{executorId,operation:'ssh_publish_key',agentId,publicKey:'ssh-ed25519 '+Buffer.alloc(51).toString('base64')},'reject','pattern');
  add('enroll-host-invalid','devices.ssh_enroll.request',{operation:'ssh_enroll',deviceServiceId:d.deviceServiceId,enrollmentEpoch:d.enrollmentEpoch,host:'MAC.example.com',user:route.user,hostKey:publicKey},'reject','pattern');
  add('enroll-host-internal','devices.ssh_enroll.request',{operation:'ssh_enroll',deviceServiceId:d.deviceServiceId,enrollmentEpoch:d.enrollmentEpoch,host:'database.internal',user:route.user,hostKey:publicKey},'reject','pattern');
  contract.pack_files = ['README.md','contract.json',...fixtures.keys()].sort();
  const readme = '# Device service 1.3\n\nAdditive native SSH registry. Legacy 1.2 messages and fixture bytes are preserved.\n\nSee docs/operations/native-mac-ssh-route.md for authentication, revocation and provisioning.\nPublic keys are canonical OpenSSH ed25519 blobs, 51 decoded bytes, with both SSH string lengths and type checked.\nPublication agentId must equal the executor enrollment agent. Hosts are a single lowercase DNS label under .mac.atumplatform.com. Enrollment and route visibility require terminal scope. Duplicate keys within an owner return conflict/key_conflict.\nA native route is omitted unless device and SSH enrollment are active and their epochs match.\n';
  return {contract,fixtures,readme};
}
if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const {contract,fixtures,readme} = buildDeviceService13();
  const files = new Map([['README.md',Buffer.from(readme)],['contract.json',Buffer.from(json(contract))],...fixtures]);
  mkdirSync(`${DIR}/fixtures`,{recursive:true});
  files.set('PINNED-SHA256', Buffer.from(packDigest([...files].sort(([a],[b])=>Buffer.compare(Buffer.from(a),Buffer.from(b))))+'\n'));
  for(const [file,bytes] of files) {
    if (process.argv.includes('--check')) {
      if (!readFileSync(`${DIR}/${file}`).equals(bytes)) throw new Error(`pack drift: ${file}`);
    } else writeFileSync(`${DIR}/${file}`,bytes);
  }
}

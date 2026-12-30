// Purpose-separated relay public keys, preserving every inherited fixture byte.
import { readFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { enumOf, json, packDigest } from './lib.mjs';
const baseDir='spec/device-service/v1.4', dir='spec/device-service/v1.5';
const contract=JSON.parse(readFileSync(`${baseDir}/contract.json`));
contract.version='1.5';
contract.base={contract:'atum.device-service/1.4',path:baseDir,sha256:readFileSync(`${baseDir}/PINNED-SHA256`,'utf8').trim(),rule:'additive; inherited fixtures preserved byte for byte'};
const files=new Map(contract.pack_files.filter(f=>f.startsWith('fixtures/')).map(f=>[f,readFileSync(`${baseDir}/${f}`)]));
const purpose=enumOf(['shell','relay']);
contract.messages['devices.ssh_publish_key.request'].schema.optional={purpose:enumOf(['shell'])};
// Authorized-key response has a successor message so inherited legacy observations remain valid.
contract.messages['devices.ssh_authorized_keys.request'].schema.optional={purposes:{const:true}};
contract.directions.host_bridge={description:'Authenticated host bridge binding. Owner and agent are checked against the runtime credential.',forbidden_fields:['privateKey','private_key']};
contract.messages['host.relay_publish.request']={direction:'host_bridge',schema:{type:'object',required:{owner:{ref:'uuid'},agent:{ref:'uuid'},generation:{type:'integer',min:1},publicKey:structuredClone(contract.messages['devices.ssh_publish_key.request'].schema.required.publicKey),purpose:{const:'relay'}}}};
const row=structuredClone(contract.messages['devices.ssh_publish_key.response'].schema);
row.required.purpose=purpose;
contract.messages['devices.ssh_authorized_keys.purpose_response']={direction:'native_registry',schema:{type:'array',items:row}};
const pub=JSON.parse(files.get('fixtures/native-publish-positive.json'));
const request=JSON.parse(files.get('fixtures/native-publish-request.json'));
for(const [name,message,value] of [
 ['relay-publish','host.relay_publish.request',{owner:request.executorId,agent:request.agentId,generation:1,publicKey:request.publicKey,purpose:'relay'}],
 ['purpose-authorized-request','devices.ssh_authorized_keys.request',{operation:'ssh_authorized_keys',purposes:true}],
 ['shell-publish','devices.ssh_publish_key.request',{...request,purpose:'shell'}],
 ['purpose-authorized','devices.ssh_authorized_keys.purpose_response',[{...pub,purpose:'shell'},{...pub,purpose:'relay',publicKey:'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI'}]],
]) {const file=`fixtures/${name}.json`;files.set(file,Buffer.from(json(value)));contract.fixtures.push({file,message,expect:'accept'});}
const refusedFile='fixtures/controller-relay-refused.json';
files.set(refusedFile,Buffer.from(json({...request,purpose:'relay'})));
contract.fixtures.push({file:refusedFile,message:'devices.ssh_publish_key.request',expect:'reject',violation:'enum'});
files.set('README.md',Buffer.from('# Device service 1.5\n\nController publication allows shell only, default shell. Host bridge publication allows relay. Legacy owner authorized keys retain shell-only three-field rows. Opt in with purposes true for shell and relay four-field rows. Published response retains agentId/publicKey/updatedAt. Unique owner/publicKey spans purposes. Runtime move and retirement withdraw both purposes. Native relay uses a separate forced-command ed25519 identity.\n'));
contract.pack_files=[...files.keys(),'contract.json'].sort();
files.set('contract.json',Buffer.from(json(contract)));
files.set('PINNED-SHA256',Buffer.from(packDigest([...files].sort(([a],[b])=>Buffer.compare(Buffer.from(a),Buffer.from(b))))+'\n'));
mkdirSync(`${dir}/fixtures`,{recursive:true});
for(const [file,bytes] of files) {
 if(process.argv.includes('--check')) {if(!readFileSync(`${dir}/${file}`).equals(bytes))throw Error(`pack drift ${file}`);}
 else writeFileSync(`${dir}/${file}`,bytes);
}

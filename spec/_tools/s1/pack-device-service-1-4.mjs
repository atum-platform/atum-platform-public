// Additive native SSH registry pack. Run directly to author only this new version.
import { readFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { obj, ref, str, int, arr, constant, enumOf, json, packDigest } from './lib.mjs';
const BASE = 'spec/device-service/v1.3';
const DIR = 'spec/device-service/v1.4';
export function buildDeviceService14() {
 const base=JSON.parse(readFileSync(`${BASE}/contract.json`,'utf8'));
 const contract=structuredClone(base); contract.version='1.4';
 contract.base={contract:'atum.device-service/1.3',path:BASE,sha256:readFileSync(`${BASE}/PINNED-SHA256`,'utf8').trim(),rule:'additive; legacy messages and fixtures preserved byte for byte'};
 const fixtures=new Map(base.pack_files.filter(f=>f.startsWith('fixtures/')).map(f=>[f,readFileSync(`${BASE}/${f}`)]));
 // Keep legacy host schemas as an explicit compatibility branch and add the selected default.
 const addHostnameProfile=value=>{
  if(!value || typeof value!=='object')return;
  if(typeof value.pattern==='string' && value.pattern.includes('[.]mac[.]atumplatform[.]com')) {
   const legacy=structuredClone(value);
   for(const key of Object.keys(value))delete value[key];
   value.anyOf=[legacy,str(1,253,'^mac-[a-f0-9]{32}[.]atumplatform[.]com$')];
   return;
  }
  for(const child of Object.values(value))addHostnameProfile(child);
 };
 addHostnameProfile(contract.messages);
 // The same invalid host bytes now fail the explicit profile union.
 for(const fixture of contract.fixtures)if(['fixtures/native-enroll-host-invalid.json','fixtures/native-enroll-host-internal.json'].includes(fixture.file))fixture.violation='variant';
 const messages={
 'devices.ssh_prepare.request':obj({operation:constant('ssh_prepare'),deviceServiceId:ref('uuid')}),
 'devices.ssh_prepare.response':obj({deviceServiceId:ref('uuid'),host:str(1,253,'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:[.][a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?){2,}$'),tunnelToken:str(1,16384)}),
 'devices.ssh_prepare.refusal':obj({error:enumOf(['matrix_503','matrix_404'])},{details:obj({reason:enumOf(['mac_route_capacity','mac_route_unavailable','mac_route_busy'])})}),
 'devices.ssh_prepare.cleanup':obj({state:constant('deleted'),routePresent:constant(false),dnsDeleted:constant(true),tunnelDeleted:constant(true)})};
 for(const [name,schema] of Object.entries(messages))contract.messages[name]={direction:'native_registry',schema};
 const add=(name,message,value)=>{const file=`fixtures/cloudflare-${name}.json`;fixtures.set(file,Buffer.from(json(value)));contract.fixtures.push({file,message,expect:'accept'});};
 const deviceServiceId='b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c';
 add('prepare-request','devices.ssh_prepare.request',{operation:'ssh_prepare',deviceServiceId});
 add('prepare-positive','devices.ssh_prepare.response',{deviceServiceId,host:'mac-'+'a'.repeat(32)+'.atumplatform.com',tunnelToken:'fake-run-token-never-persisted'});
 add('cross-owner','devices.ssh_prepare.refusal',{error:'matrix_404'});
 add('capacity','devices.ssh_prepare.refusal',{error:'matrix_503',details:{reason:'mac_route_capacity'}});
 add('failure','devices.ssh_prepare.refusal',{error:'matrix_503',details:{reason:'mac_route_unavailable'}});
 for(const name of ['failed-absent','revoke-cleanup'])add(name,'devices.ssh_prepare.cleanup',{state:'deleted',routePresent:false,dnsDeleted:true,tunnelDeleted:true});
 for(const name of ['enroll-request','enroll-response','list-positive']) {
  const source=`fixtures/native-${name}.json`;
  const value=JSON.parse(fixtures.get(source).toString('utf8'));
  const updateHost=value=>{
   if(!value || typeof value!=='object')return;
   if(typeof value.host==='string')value.host='mac-'+'a'.repeat(32)+'.atumplatform.com';
   for(const child of Object.values(value))updateHost(child);
  };
  updateHost(value);
  const message=base.fixtures.find(f=>f.file===source).message;
  add('native-'+name,message,value);
 }
 contract.pack_files=['README.md','contract.json',...fixtures.keys()].sort();
 const readme='# Device service 1.4\n\nAutomatic server-owned Cloudflare provisioning. 1.3 bytes preserved as the legacy server hostname profile. Prepare hosts follow the configured server prefix/suffix, default mac-<opaque-label>.atumplatform.com. The server enforces one label and exact configured prefix/suffix. Cleanup fixtures are test observations, not client writable state.\n';
 return {contract,fixtures,readme};
}
if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const {contract,fixtures,readme} = buildDeviceService14();
  const files = new Map([['README.md',Buffer.from(readme)],['contract.json',Buffer.from(json(contract))],...fixtures]);
  mkdirSync(`${DIR}/fixtures`,{recursive:true});
  files.set('PINNED-SHA256', Buffer.from(packDigest([...files].sort(([a],[b])=>Buffer.compare(Buffer.from(a),Buffer.from(b))))+'\n'));
  for(const [file,bytes] of files) {
    if (process.argv.includes('--check')) {
      if (!readFileSync(`${DIR}/${file}`).equals(bytes)) throw new Error(`pack drift: ${file}`);
    } else writeFileSync(`${DIR}/${file}`,bytes);
  }
}

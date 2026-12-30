import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdtempSync,readFileSync,rmSync,statSync,writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join,dirname} from 'node:path';
import {fileURLToPath} from 'node:url';
import {execFile,execFileSync} from 'node:child_process';
import {promisify} from 'node:util';
import {createServer} from 'node:https';
import {once} from 'node:events';
import {materializeEnvFiles} from './connection-env.ts';
import {connectionTransportConfig} from './connection-transport.ts';
import {BoundaryError,bridgeHeader,bridgeVersion} from './connection-device-flow.ts';
const execFileAsync=promisify(execFile);
const here=dirname(fileURLToPath(import.meta.url));
const b64=(value:string|Buffer)=>Buffer.from(value).toString('base64');
const credential='synthetic_shell_credential_1234567890';
function selfSigned(dir:string){
 const cert=join(dir,'cert.pem'),key=join(dir,'key.pem');
 execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-keyout',key,'-out',cert,'-days','1','-subj','/CN=localhost','-addext','subjectAltName=DNS:localhost'],{stdio:'ignore'});
 return {cert,key};
}
test('inline settings become private files and feed the unchanged transport reader',()=>{
 const dir=mkdtempSync(join(tmpdir(),'env-files-'));
 try {
  const {cert,key}=selfSigned(dir);
  const env:Record<string,string|undefined>={
   ATUM_HOST_BRIDGE_URL:'https://bridge.test',ATUM_G14_URL:'https://g14.test',
   ATUM_SHELL_MTLS_CERT_FILE_B64:b64(readFileSync(cert)),ATUM_SHELL_MTLS_KEY_FILE_B64:b64(readFileSync(key)),
   ATUM_HOST_BRIDGE_CA_FILE_B64:b64(readFileSync(cert)),ATUM_SHELL_BRIDGE_CREDENTIAL_FILE_B64:b64(`${credential}\n`),
   ATUM_HOST_BRIDGE_CONFIG_B64:b64('{"enrollments":[]}'),
  };
  assert.throws(()=>connectionTransportConfig(env),BoundaryError);
  assert.equal(materializeEnvFiles(env,dir).length,5);
  assert.equal(Object.keys(env).some(name=>name.endsWith('_B64')),false);
  const config=connectionTransportConfig(env);
  assert.equal(config.shellCredential,credential);
  assert.equal(readFileSync(env.ATUM_HOST_BRIDGE_CONFIG!,'utf8'),'{"enrollments":[]}');
  for(const name of ['ATUM_SHELL_MTLS_KEY_FILE','ATUM_HOST_BRIDGE_CONFIG']) assert.equal(statSync(env[name]!).mode&0o777,0o600);
  assert.equal(statSync(join(env.ATUM_SHELL_MTLS_KEY_FILE!,'..')).mode&0o777,0o700);
 } finally { rmSync(dir,{recursive:true,force:true}); }
});
test('an explicit path wins and nothing is written for absent settings',()=>{
 const dir=mkdtempSync(join(tmpdir(),'env-files-'));
 try {
  const env:Record<string,string|undefined>={ATUM_HOST_BRIDGE_CONFIG:'/explicit/path',ATUM_HOST_BRIDGE_CONFIG_B64:b64('{}')};
  assert.deepEqual(materializeEnvFiles(env,dir),[]);
  assert.equal(env.ATUM_HOST_BRIDGE_CONFIG,'/explicit/path');
  assert.deepEqual(materializeEnvFiles({},dir),[]);
 } finally { rmSync(dir,{recursive:true,force:true}); }
});
test('malformed, empty, padded, whitespace or oversized inline values are refused without echoing them',()=>{
 const dir=mkdtempSync(join(tmpdir(),'env-files-'));
 try {
  const secret=b64('super-secret-material');
  for(const value of ['',' '+secret,secret+'\n','not base64!!',secret.slice(0,-2),b64(Buffer.alloc(24_577,1))]){
   const env:Record<string,string|undefined>={ATUM_SHELL_MTLS_KEY_FILE_B64:value};
   assert.throws(()=>materializeEnvFiles(env,dir),(error:Error)=>/^connection_env_invalid:ATUM_SHELL_MTLS_KEY_FILE_B64$/.test(error.message));
   assert.equal(env.ATUM_SHELL_MTLS_KEY_FILE,undefined);
  }
 } finally { rmSync(dir,{recursive:true,force:true}); }
});
test('server trust is exactly one of a CA file or the system roots',()=>{
 const dir=mkdtempSync(join(tmpdir(),'env-files-'));
 try {
  const {cert,key}=selfSigned(dir),credentialFile=join(dir,'credential');
  writeFileSync(credentialFile,credential);
  const base={ATUM_HOST_BRIDGE_URL:'https://bridge.test',ATUM_G14_URL:'https://g14.test',ATUM_SHELL_MTLS_CERT_FILE:cert,
   ATUM_SHELL_MTLS_KEY_FILE:key,ATUM_SHELL_BRIDGE_CREDENTIAL_FILE:credentialFile};
  assert.throws(()=>connectionTransportConfig(base),BoundaryError);
  assert.throws(()=>connectionTransportConfig({...base,ATUM_HOST_BRIDGE_CA_FILE:cert,ATUM_HOST_BRIDGE_TLS_ROOTS:'system'}),BoundaryError);
  assert.throws(()=>connectionTransportConfig({...base,ATUM_HOST_BRIDGE_TLS_ROOTS:'insecure'}),BoundaryError);
  assert.equal(connectionTransportConfig({...base,ATUM_HOST_BRIDGE_TLS_ROOTS:'system'}).ca,undefined);
  assert.ok(connectionTransportConfig({...base,ATUM_HOST_BRIDGE_CA_FILE:cert}).ca?.length);
 } finally { rmSync(dir,{recursive:true,force:true}); }
});
test('system-roots mode verifies a server the runtime trusts and refuses one it does not',async()=>{
 const dir=mkdtempSync(join(tmpdir(),'env-files-'));
 let server:ReturnType<typeof createServer>|undefined;
 try {
  const {cert,key}=selfSigned(dir),credentialFile=join(dir,'credential');
  writeFileSync(credentialFile,credential);
  server=createServer({cert:readFileSync(cert),key:readFileSync(key),requestCert:true,rejectUnauthorized:false},(req,res)=>{
   res.setHeader('X-Atum-Contract-Version',bridgeVersion);res.setHeader(bridgeHeader,bridgeVersion);
   res.end(JSON.stringify({contract_version:bridgeVersion,data:{requestId:'r',drained:true}}));
  });
  server.listen(0,'localhost');await once(server,'listening');
  const url=`https://localhost:${(server.address() as {port:number}).port}`;
  const child=join(dir,'child.mts');
  writeFileSync(child,`import {connectionTransportConfig,configuredConnectionTransports} from ${JSON.stringify(join(here,'connection-transport.ts'))};
const t=configuredConnectionTransports(connectionTransportConfig(process.env));
try{const d=await t.control('drain',{owner:'o',requestId:'r'});console.log(d.drained===true?'TRUSTED':'ODD');}catch{console.log('REFUSED');}`);
  const env={...process.env,ATUM_HOST_BRIDGE_URL:url,ATUM_G14_URL:url,ATUM_SHELL_MTLS_CERT_FILE:cert,ATUM_SHELL_MTLS_KEY_FILE:key,
   ATUM_SHELL_BRIDGE_CREDENTIAL_FILE:credentialFile,ATUM_HOST_BRIDGE_TLS_ROOTS:'system'};
  const run=async(extra:Record<string,string>)=>(await execFileAsync(process.execPath,['--experimental-strip-types','--no-warnings',child],{env:{...env,...extra},timeout:20_000})).stdout.trim();
  assert.equal(await run({NODE_EXTRA_CA_CERTS:cert}),'TRUSTED');
  assert.equal(await run({NODE_EXTRA_CA_CERTS:''}),'REFUSED');
 } finally {
  if(server)await new Promise<void>(resolve=>server!.close(()=>resolve()));
  rmSync(dir,{recursive:true,force:true});
 }
});

test('default process.env loses inline secrets after file materialization',()=>{
 const name='ATUM_SHELL_MTLS_KEY_FILE',inline=`${name}_B64`;
 const previousPath=process.env[name],previousInline=process.env[inline];
 const dir=mkdtempSync(join(tmpdir(),'env-files-'));
 try {
  delete process.env[name];process.env[inline]=b64('synthetic-key');
  materializeEnvFiles(process.env,dir);
  assert.equal(process.env[inline],undefined);
  assert.equal(readFileSync(process.env[name]!,'utf8'),'synthetic-key');
 } finally {
  if(previousPath===undefined)delete process.env[name];else process.env[name]=previousPath;
  if(previousInline===undefined)delete process.env[inline];else process.env[inline]=previousInline;
  rmSync(dir,{recursive:true,force:true});
 }
});

#!/usr/bin/env node
// Build @atum/protocol first. Frozen 1.2 inputs + runtime JSON schema + reviewed README.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import { readFileSync, writeFileSync } from 'node:fs';
import * as relay from '../../packages/protocol/dist/esm/work-relay.js';
const require=createRequire(new URL('../../packages/protocol/package.json',import.meta.url));
const {z}=require('zod');
const root=new URL('./',import.meta.url), base=new URL('v1.3/',root), target=new URL('v1.4/',root);
const read=(dir,name)=>readFileSync(new URL(name,dir));
const json=v=>Buffer.from(JSON.stringify(v,null,2)+'\n');
const old=JSON.parse(read(base,'contract.json'));
const contract=JSON.parse(read(target,'contract.json'));
const outputs=new Map();
for(const file of old.pack_files) if(!['contract.json','README.md','fixtures/relay/receipt-answered.json','fixtures/relay/receipt-closed.json','fixtures/relay/status-empty.json'].includes(file)) outputs.set(file,read(base,file));
outputs.set('README.md',read(target,'README.md'));
for(const file of contract.pack_files.filter(f=>f.startsWith('fixtures/relay/') || f==='fixtures/consent-all.accept.json')) outputs.set(file,read(target,file));
const schemas={};
for(const [key,value] of Object.entries(relay)) if(key.endsWith('Schema')) schemas[key]=z.toJSONSchema(value);
outputs.set('schemas.json',json(schemas));
contract.pack_files=[...new Set(['contract.json',...outputs.keys()])].sort();
outputs.set('contract.json',json(contract));
const h=createHash('sha256');
for(const name of contract.pack_files){const b=outputs.get(name),n=Buffer.from(name),a=Buffer.alloc(4),s=Buffer.alloc(8);a.writeUInt32BE(n.length);s.writeBigUInt64BE(BigInt(b.length));h.update(a).update(n).update(s).update(b);}
outputs.set('PINNED-SHA256',Buffer.from(h.digest('hex')+'\n'));
for(const [name,body] of outputs){
 if(process.argv.includes('--check')) assert.deepEqual(read(target,name),body,name);
 else writeFileSync(new URL(name,target),body);
}
console.log('OK work-route 1.4 pack matches');

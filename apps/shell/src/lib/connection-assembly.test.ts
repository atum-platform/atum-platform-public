import test from 'node:test';
import assert from 'node:assert/strict';
import { registerConfiguredConnectionServices, type ConnectionControl } from './connection-assembly.ts';
import { bridgeHeader, bridgeVersion } from './connection-device-flow.ts';
import { POST as stop } from '../app/api/host/stop/route.ts';
import { POST as disconnect } from '../app/api/connections/openai-codex/disconnect/route.ts';
const control: ConnectionControl = {
  enrollments:async()=>[],resumeAccount:async()=>true,drainAccount:async()=>{throw Error('unexpected drain');},
  resolveStop:async()=>{throw Error('unexpected source');},
};
test('missing configuration refuses composition and route effects',async()=>{
 let calls=0;
 assert.throws(()=>registerConfiguredConnectionServices(async()=>{calls++;},control,{}));
 for(const handler of [stop,disconnect]){
  const result=await handler(new Request('https://shell.test/api',{method:'POST',headers:{[bridgeHeader]:bridgeVersion}}));
  assert.equal(result.status,503);
  assert.equal(result.headers.get('cache-control'),'no-store');
 }
 assert.equal(calls,0);
});

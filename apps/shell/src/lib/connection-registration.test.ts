import test from 'node:test';
import assert from 'node:assert/strict';
import {registerConnectionServices,type ConnectionServices} from './connection-device-flow.ts';
test('Node startup registration survives separately loaded route module instances',async()=>{
 const services={} as ConnectionServices;
 registerConnectionServices(services);
 const separate=await import(new URL('./connection-device-flow.ts?route-instance',import.meta.url).href);
 assert.equal(separate.connectionServices(),services);
});

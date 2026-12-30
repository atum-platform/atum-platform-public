import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {additiveProblems} from './s1/additivity.mjs';
const read=p=>JSON.parse(readFileSync(p,'utf8'));
const old=read('spec/work-route/v1.2/contract.json');
const current=read('spec/work-route/v1.3/contract.json');
test('1.3 is additive and inherits all fixture bytes',()=>{
 const shared={...current,parameters:{...current.parameters}};
 for(const [key,value] of Object.entries(old.parameters)) shared.parameters[key]=value;
 assert.deepEqual(additiveProblems(old,shared),[]);
 for(const [key,value] of Object.entries(old.parameters)) assert.deepEqual(current.parameters[key],value,key);
 for(const file of old.pack_files.filter(f=>f.startsWith('fixtures/'))) assert.deepEqual(readFileSync('spec/work-route/v1.2/'+file),readFileSync('spec/work-route/v1.3/'+file));
 assert.equal(current.base.sha256,readFileSync('spec/work-route/v1.2/PINNED-SHA256','utf8').trim());
});
test('owner envelope excludes all caller instruction fields and close is in contract',()=>{
 assert.deepEqual(Object.keys(current.types.relay_send_arguments.required),['request_id','event_id','room_id','selection_rev']);
 assert.ok(current.parameters.relay_tools.includes('close'));
 assert.match(readFileSync('spec/work-route/v1.3/README.md','utf8'),/publication is durably reconciled/);
});

test('reset is an explicit room-scoped tool with stop-confirmed receipt',()=>{
 assert.ok(current.parameters.relay_tools.includes('reset'));
 assert.deepEqual(current.types.relay_reset_arguments.optional.floor_event_id,current.types.relay_send_arguments.required.event_id);
 assert.deepEqual(Object.keys(current.types.relay_reset_arguments.required),['room_id','request_id']);
 assert.deepEqual(current.types.relay_reset_arguments.required.request_id,{ref:'request_id'});
 assert.deepEqual(current.types.relay_reset_receipt.required.epoch,{ref:'positive_integer'});
 const readme=readFileSync('spec/work-route/v1.3/README.md','utf8');
 assert.match(readme,/stop confirmation FIRST/);
 assert.match(readme,/retries the SAME `request_id`/);
 assert.match(readme,/refuses a foreign room/);
});

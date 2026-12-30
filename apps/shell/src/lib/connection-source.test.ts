import test from 'node:test';
import assert from 'node:assert/strict';
import {trustedStopResolver} from './connection-source.ts';
const owner='11111111-1111-4111-8111-111111111111',agent='22222222-2222-4222-8222-222222222222';
const source={room:'!room:test',event:'$event'};
const runtime={owner,agent,runtime:'hermes',computer:owner,incarnation:agent};
function fixture(){
 const calls:string[]=[];
 const read={runtime:async()=>{calls.push('runtime');return runtime;},
  identities:async()=>({owner,agent,ownerMatrixUser:'@owner:test',agentMatrixUser:'@agent:test'}),
  roomEvent:async()=>({event:{event_id:source.event,room_id:source.room,sender:'@owner:test',type:'m.room.message',content:{body:'hello'}}}),
  roomState:async()=>({state:[{type:'m.room.member',state_key:'@agent:test',content:{membership:'join'}}]})};
 return {read,calls,resolve:()=>trustedStopResolver(read)};
}
test('verified Matrix source forwards exactly the owner, agent, source and receipt',async()=>{
 const f=fixture();
 assert.deepEqual(await f.resolve()(owner,{agent,requestId:owner,source}),
  {owner,agent,room_id:source.room,source_event_id:source.event,requestId:owner});
});
test('foreign owner is refused before trusted room reads',async()=>{
 const f=fixture();await f.resolve()(owner,{agent,requestId:owner,source});f.read.runtime=async()=>({...runtime,owner:agent});
 await assert.rejects(f.resolve()(owner,{agent,requestId:owner,source}),{status:403});
});
test('event sender must be the owner',async()=>{
 const f=fixture();await f.resolve()(owner,{agent,requestId:owner,source});f.read.roomEvent=async()=>({event:{event_id:source.event,room_id:source.room,sender:'@foreign:test',type:'m.room.message',content:{body:'hello'}}});
 await assert.rejects(f.resolve()(owner,{agent,requestId:owner,source}),{status:403});
});
test('non-member agent is refused',async()=>{
 const f=fixture();await f.resolve()(owner,{agent,requestId:owner,source});f.read.roomState=async()=>({state:[]});
 await assert.rejects(f.resolve()(owner,{agent,requestId:owner,source}),{status:403});
});
test('unknown event is refused',async()=>{
 const f=fixture();await f.resolve()(owner,{agent,requestId:owner,source});f.read.roomEvent=async()=>null as never;
 await assert.rejects(f.resolve()(owner,{agent,requestId:owner,source}),{status:403});
});
test('wrong room/event and redacted evidence are refused',async()=>{
 for(const changed of [{room_id:'!foreign:test'},{event_id:'$other'},{unsigned:{redacted_because:{}}}]){
  const f=fixture();await f.resolve()(owner,{agent,requestId:owner,source});const original=f.read.roomEvent;
  f.read.roomEvent=async()=>{const value=await original();return {event:{...value.event,...changed}};};
  await assert.rejects(f.resolve()(owner,{agent,requestId:owner,source}),{status:403});
 }
});
test('unavailable Synapse stays unavailable, never accepted as an empty read',async()=>{
 const f=fixture();await f.resolve()(owner,{agent,requestId:owner,source});f.read.roomEvent=async()=>{throw Error('private upstream detail');};
 await assert.rejects(f.resolve()(owner,{agent,requestId:owner,source}));
});
test('Stop requires explicit source and refuses platform operation mapping',async()=>{
 const f=fixture();
 for(const input of [{agent,requestId:owner},{agent,requestId:owner,source,operationId:agent}])
  await assert.rejects(f.resolve()(owner,input),{status:400});
 assert.deepEqual(f.calls,[]);
});

import test from 'node:test';
import assert from 'node:assert/strict';
import {loadConnectionEnrollments,runtimeConnectionEnrollments} from './connection-enrollment.ts';
const entry={computer:'11111111-1111-4111-8111-111111111111',incarnation:'22222222-2222-4222-8222-222222222222',digest:'a'.repeat(64),owners:[]};
test('no configuration enrolls nobody',()=>assert.deepEqual(loadConnectionEnrollments(),[]));
test('W3 configuration only enrolls explicitly named owners',()=>{
 assert.deepEqual(loadConnectionEnrollments(JSON.stringify({enrollments:[entry]})),[entry]);
});
test('malformed or duplicate host configuration refuses the entire enrollment set',()=>{
 for(const value of ['{}','null','{',JSON.stringify({enrollments:[entry,entry]}),JSON.stringify({enrollments:[{...entry,owners:['*']}]}),JSON.stringify({enrollments:[{...entry,digest:'secret'}]})]) assert.throws(()=>loadConnectionEnrollments(value));
});

test('runtime enrollments reread DB placement for admission and revocation', async()=>{
 const owner='55555555-5555-4555-8555-555555555555';
 let owners=[owner];
 const rpc=async(name:string,input:Record<string,unknown>)=>{
  assert.equal(name,'agent_runtime_host_enrollments');assert.deepEqual(input,{});
  return [{...entry,owners}];
 };
 assert.deepEqual((await runtimeConnectionEnrollments(rpc))[0]?.owners,[owner]);
 owners=[];
 assert.deepEqual((await runtimeConnectionEnrollments(rpc))[0]?.owners,[]);
 await assert.rejects(runtimeConnectionEnrollments(async()=>null));
});

test('runtime authority requires own fields and dense JSON arrays and snapshots owners', async()=>{
 const owner='55555555-5555-4555-8555-555555555555';
 const cyclic: unknown[] = [];
 cyclic.push(cyclic);
 for (const rows of [new Array(1), [Object.create(entry)], [{...entry, owners:new Array(1)}],
   [{...entry, ['__proto__']:entry}], [{...entry, extra:1n}], [{...entry, extra:cyclic}],
   ...[undefined, Symbol(), 1n, cyclic].map(value=>[{...entry, owners:[value]}])]) {
  await assert.rejects(runtimeConnectionEnrollments(async()=>rows), {status:503});
 }
 const input=[{...entry, owners:[owner]}];
 const admitted=await runtimeConnectionEnrollments(async()=>input);
 input[0]!.owners.length=0;
 input.length=0;
 assert.deepEqual(admitted,[{...entry, owners:[owner]}]);
});

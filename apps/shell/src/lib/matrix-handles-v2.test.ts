import assert from 'node:assert/strict';
import {test} from 'node:test';
import {matrixAliasContacts} from './matrix-alias-contacts.ts';
import {matrixAliasDirectory} from './matrix-alias-directory.ts';
const owner={principal:'42400000-0000-4000-8000-000000000001',issuer:'https://mas.test',subject:'OWNER'};
const me='@me:matrix.test', other='@other:matrix.test', unknown='@unknown:matrix.test';
function fixture(){
 let linked=false,discovery=true,shares=false;
 const contact=matrixAliasContacts({cacheMs:0,rpc:async(_name,args)=>({caller:me,revision:42,
  contacts:(args.p_matrix_users as string[]).map(matrixUser=>({matrixUser,handle:matrixUser===unknown?null:'other',
   generation:matrixUser===unknown?null:7,linked}))}),mas:{
  userMatrixId:async()=>me,synapseJoinedRooms:async()=>shares?['!room:matrix.test']:[],userDiscoveryEnabled:async()=>discovery,
 }});
 return {contact,company:(value:boolean)=>linked=value,discoverable:(value:boolean)=>discovery=value,room:(value:boolean)=>shares=value};
}
test('contacts/2 separates allocation from visibility, including revoked company membership',async()=>{
 const f=fixture(); const read=()=>f.contact(owner,{schemaVersion:2,matrixUsers:[other,unknown]});
 f.discoverable(false);
 assert.deepEqual(await read(),{schemaVersion:2,revision:42,contacts:[
  {matrixUser:other,status:'unknown',handle:null,generation:null},
  {matrixUser:unknown,status:'unknown',handle:null,generation:null},
 ]});
 f.company(true);f.discoverable(false);
 assert.equal((await read()).contacts[0]!.status,'resolved'); // explicit company relationship, unchanged policy
 assert.equal((await read()).contacts[0]!.generation,7);
 f.company(false);
 assert.equal((await read()).contacts[0]!.status,'unknown'); // revocation is not handle deallocation
 f.room(true);f.discoverable(true);
 assert.equal((await read()).contacts[0]!.status,'resolved');
 f.discoverable(false);
 assert.equal((await read()).contacts[0]!.status,'unknown');
});
test('network failure is unavailable, never an unknown identity or cached miss',async()=>{
 const contacts=matrixAliasContacts({rpc:async()=>{throw Error('offline')},mas:{}});
 await assert.rejects(()=>contacts(owner,{schemaVersion:2,matrixUsers:[other]}),{status:503});
});
test('exact handle remains resolvable independently of opted-out name/partial discovery',async()=>{
 const calls:string[]=[];
 const directory=matrixAliasDirectory(async(name)=>{
  calls.push(name);
  if(name==='alias_directory_lookup')return {handle:'other',state:'assigned',principal:owner.principal,
   kind:'human',generation:7,matrixUser:other};
  throw Error('unexpected RPC');
 });
 assert.deepEqual(await directory(owner,{kind:'alias',action:'lookup'},{handle:'@other'}),{
  handle:'other',state:'assigned',principal:owner.principal,kind:'human',generation:7,matrixUser:other,
 });
 assert.deepEqual(calls,['alias_directory_lookup']);
 const f=fixture();f.room(true);f.discoverable(false);
 assert.equal((await f.contact(owner,{schemaVersion:2,matrixUsers:[other]})).contacts[0]!.status,'unknown');
});

test('discoverable stranger from native name search receives their handle without a room',async()=>{
 const f=fixture();f.discoverable(true);f.company(false);f.room(false);
 assert.equal((await f.contact(owner,{schemaVersion:2,matrixUsers:[other]})).contacts[0]!.handle,'other');
});

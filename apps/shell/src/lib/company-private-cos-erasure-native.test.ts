import assert from "node:assert/strict";
import {describe,it} from "node:test";
import {readFileSync} from "node:fs";
import Ajv from "ajv";
import addFormats from "ajv-formats";
import {companyPrivateCosErasureWorker,AwsHomeErasureStorage,CompanyErasureWitnessSchema} from "./company-private-cos-erasure-worker.ts";

const companyId="31000000-0000-4000-8000-000000000001",agentId="32000000-0000-4000-8000-000000000001";
const pairId="34000000-0000-4000-8000-000000000001",hostId="35000000-0000-4000-8000-000000000001";
const erasureId="33000000-0000-4000-8000-000000000001",operationId="39000000-0000-4000-8000-000000000001";
const observedAt="2026-11-13T00:00:00.000Z",now=()=>Date.parse("2026-11-15T00:00:00Z");
const runtime={hostId,runtimeGeneration:4,agentId};
const scope={kind:"pair" as const,companyId,pairId,incarnation:2};
const backupRef=`s3://native-backups/${companyId}/${agentId}/restore/1794528000000000001/private.zip`;
function fixture(){
  const expected=[{kind:"home",ref:`sha256:${"a".repeat(64)}`},
    {kind:"local_snapshot",ref:`sha256:${"b".repeat(64)}`},
    {kind:"derived",ref:`native-recall:${agentId}:4`},
    {kind:"backup_object",ref:backupRef,version:"version-1"}];
  const inventory={revision:1,scope,runtimes:[{runtime,items:structuredClone(expected)}],sealed:true,
    objectStores:[{bucket:"native-backups",prefix:`${companyId}/${agentId}/`}]};
  let witnesses:any[]=[{profile:"atum.company-erasure-witness/1",operation_id:operationId,scope:{kind:"pair",company_id:companyId,pair_id:pairId,incarnation:2},runtime:{host_id:hostId,runtime_generation:4,agent_id:agentId},
    items:expected.map(e=>({...e,state:"deleted",observed_at:observedAt})),complete:true,issued_at:observedAt}];
  const item:any={membershipIncarnation:pairId,erasureId,ownerPrincipal:companyId,agentPrincipal:agentId,
    executorId:hostId,homeId:"36000000-0000-4000-8000-000000000001",placementRevision:7,homeEpoch:4,
    objectPrefix:`v1/${companyId}/${agentId}/`,state:"fenced_pending",localCleanup:"recorded",writeFence:"recorded",
    localCleanupAt:observedAt,backupExpectedAt:"2026-11-23T00:00:00Z",backupHealth:null,pendingSnapshots:0,
    snapshotIds:[],storageEmptyAt:observedAt,settleUntil:"2026-11-14T00:00:00Z",storageReverifiedAt:null,
    failureCount:0,nativeRequired:true,nativeInventory:inventory};
  const calls:any[]=[];
  const authority:any={claim:async()=>[structuredClone(item)],progress:async(_id:string,input:any)=>{calls.push(input)},
    refresh:async()=>structuredClone(item)};
  let empty=true;
  const storage:any={erase:async()=>0,empty:async()=>empty,nativeObjects:async()=>[],
    captureBackups:async()=>({snapshotIds:[],policyEnabled:true,volumeTagged:true}),
    verifyBackups:async()=>({remainingSnapshotIds:[],lateSnapshotIds:[],policyEnabled:true,volumeTagged:true})};
  let authenticated=true;
  const nativeWitnessVerifier={witnesses:async()=>structuredClone(witnesses),verify:async(_raw?:any,_runtime?:any)=>authenticated};
  const run=()=>companyPrivateCosErasureWorker({authority,storage,nativeWitnessVerifier,workerId:erasureId,now} as any);
  return {item,calls,authority,storage,inventory,run,nativeWitnessVerifier,
    witness:()=>witnesses[0],setWitnesses:(v:any[])=>{witnesses=v},setEmpty:(v:boolean)=>{empty=v},
    unauthenticate:()=>{authenticated=false}};
}
const completed=(f:ReturnType<typeof fixture>)=>f.calls.some(c=>c.operation==="complete");

describe("native company/pair erasure witnesses",()=>{
  it("withheld local ACK, missing verifier, and unenrolled host never self-attest",async()=>{
    for(const gate of ["localCleanup","writeFence"]){
      const waiting=fixture();waiting.item[gate]="required";
      waiting.storage.erase=async()=>{throw Error("delete before local ACK")};
      const result=await waiting.run();assert.equal(result.localPending,1);assert.equal(result.failed,0);
      assert.equal(completed(waiting),false);
    }
    const f=fixture();f.setWitnesses([]);assert.equal((await f.run()).completed,0);assert.equal(completed(f),false);
    f.setWitnesses([fixture().witness()]);f.unauthenticate();assert.equal((await f.run()).completed,0);
    const result=await companyPrivateCosErasureWorker({authority:f.authority,storage:f.storage,now});
    assert.equal(result.completed,0);assert.equal(completed(f),false);
  });
  it("complete=false cannot veto independently verified coverage and auth receives the exact runtime binding",async()=>{
    const f=fixture();f.witness().complete=false;
    let checked=0;
    f.nativeWitnessVerifier.verify=async(raw:any,expected:any)=>{
      checked++;assert.deepEqual(expected,runtime);
      assert.deepEqual(raw.runtime,{host_id:hostId,runtime_generation:4,agent_id:agentId});return true;
    };
    assert.equal((await f.run()).completed,1);assert.ok(checked>0);
  });
  it("ignores complete=true: missing items, pending/failed states, and wrong S3 versions stay pending",async()=>{
    for(const change of ["missing","pending","failed","version"]){
      const f=fixture(),w=f.witness();
      if(change==="missing")w.items.pop();
      else if(change==="version")w.items.at(-1).version="delete-marker-for-another-version";
      else w.items.at(-1).state=change;
      assert.equal((await f.run()).completed,0,change);assert.equal(completed(f),false,change);
    }
  });
  it("records unexpected items rather than accepting a partial known inventory",async()=>{
    const f=fixture();f.witness().items.push({kind:"derived",ref:"unknown-namespace",state:"absent",observed_at:observedAt});
    assert.equal((await f.run()).completed,0);
    assert.equal(f.calls.find(c=>c.operation==="native_inventory")?.report.unexpectedItems[0]?.item.ref,"unknown-namespace");
  });
  it("unexpected discoveries survive restart until the independent expected inventory accounts for them",async()=>{
    const f=fixture(),unknown={kind:"backup_object",ref:backupRef,version:"orphan-version-2"};
    f.storage.nativeObjects=async()=>[unknown];assert.equal((await f.run()).completed,0);
    const discovered=f.calls.find(c=>c.operation==="native_inventory").report.unexpectedItems;
    assert.deepEqual(discovered[0],{runtime:null,item:unknown});
    f.item.nativeUnexpectedItems=structuredClone(discovered);f.storage.nativeObjects=async()=>[];
    assert.equal((await f.run()).completed,0,"absence in a later listing is not permission to forget unknown inventory");
    f.inventory.revision++;f.inventory.runtimes[0]!.items.push(unknown as any);
    f.witness().items.push({...unknown,state:"absent",observed_at:observedAt});
    assert.equal((await f.run()).completed,1,"independent inventory + exact witness resolves, not ignores, the discovery");
  });
  it("S3-pending host evidence does not deadlock the independently authorized object delete",async()=>{
    const f=fixture();f.item.storageEmptyAt=null;f.item.settleUntil=null;f.witness().items.at(-1).state="pending";
    let deleted=0;f.storage.erase=async()=>{deleted++;return 1};
    assert.equal((await f.run()).completed,0);assert.equal(deleted,1);
    assert.equal(f.calls.some(c=>c.operation==="storage_empty"),true);
  });
  it("invalid/stale/future timestamps and a malformed closed witness never complete",async()=>{
    for(const mutate of [(w:any)=>{w.items[0].observed_at="2026-11-12T00:00:00Z"},(w:any)=>{w.issued_at="2030-01-01T00:00:00Z"},
      (w:any)=>{w.items[0].observed_at="not-a-time"},(w:any)=>{w.items[0].observed_at="2026-11-14T00:00:00Z"},
      (w:any)=>{w.unsignedAuthority=true}]){
      const f=fixture();mutate(f.witness());assert.equal((await f.run()).completed,0);
    }
  });
  it("the published JSON schema and executable validator accept/refuse the same contract cases",()=>{
    const ajv=new Ajv({strict:false});addFormats(ajv);
    const schema=JSON.parse(readFileSync(new URL("../../../../spec/company-erasure-witness/v1/schema.json",import.meta.url),"utf8"));
    const validate=ajv.compile(schema);
    const valid=fixture().witness();
    for(const [candidate,expected] of [[valid,true],[{...valid,complete:false},true],
      [{...valid,scope:{kind:"company",company_id:companyId,incarnation:1}},true],
      [{...valid,scope:{kind:"company",company_id:companyId,pair_id:pairId,incarnation:1}},false],
      [{...valid,items:[{...valid.items.at(-1),version:undefined}]},false],
      [{...valid,items:[{...valid.items[0],version:"invalid-local-version"}]},false],
      [{...valid,operation_id:"not-a-uuid"},false],[{...valid,items:[{...valid.items[0],ref:"/private/path"}]},false],
      [{...valid,items:[{...valid.items[0],state:"maybe"}]},false]] as const){
      assert.equal(validate(candidate),expected,JSON.stringify(validate.errors));
      assert.equal(CompanyErasureWitnessSchema.safeParse(candidate).success,expected);
    }
  });
  it("a late snapshot/new runtime generation invalidates a previously complete witness",async()=>{
    const f=fixture();f.inventory.revision++;
    f.inventory.runtimes.push({runtime:{...runtime,runtimeGeneration:5},items:[{kind:"local_snapshot",ref:`sha256:${"c".repeat(64)}`}]} as any);
    assert.equal((await f.run()).completed,0);assert.equal(completed(f),false);
  });
  it("restart reloads the durable expected inventory, never a prior native verification flag",async()=>{
    const f=fixture();f.item.nativeVerifiedRevision=1;f.setWitnesses([]);
    assert.equal((await f.run()).completed,0);assert.equal(completed(f),false);
    f.setWitnesses([fixture().witness()]);assert.equal((await f.run()).completed,1);
  });
  it("a rejoin incarnation cannot acknowledge the removed pair or delete the new pair's storage",async()=>{
    const f=fixture();f.witness().scope={kind:"pair",company_id:companyId,incarnation:3,pair_id:"34000000-0000-4000-8000-000000000002"};
    assert.equal((await f.run()).completed,0);assert.equal(completed(f),false);
  });
  it("refreshes inventory at the final fence: late restore after tombstone reopens pending",async()=>{
    const f=fixture();let refreshes=0;
    f.authority.refresh=async()=>{refreshes++;return {...f.item,nativeInventory:{...f.inventory,revision:2,sealed:false}}};
    assert.equal((await f.run()).completed,0);assert.ok(refreshes>0);assert.equal(completed(f),false);
  });
  it("requires independent storage absence even with a complete authenticated witness",async()=>{
    const f=fixture();f.setEmpty(false);f.storage.erase=async()=>{throw Error("incomplete delete")};
    assert.equal((await f.run()).completed,0);assert.equal(completed(f),false);
  });
  it("a fully verified company inventory uses the same worker, not a second controller",async()=>{
    const f=fixture();const companyScope={kind:"company",company_id:companyId,incarnation:1};
    f.inventory.scope={kind:"company",companyId,incarnation:1} as any;f.witness().scope=companyScope;
    assert.equal((await f.run()).completed,1);
  });
});

describe("S2 native backup exact versions",()=>{
  function objects(partial=false){
    const f=fixture(),objects=new Map<string,Set<string>>([
      [backupRef.split("native-backups/")[1]!,new Set(["version-1","version-2","delete-marker-1"])],
      [`${companyId}/${agentId}/restore/1794528000000000001/manifest.json`,new Set(["manifest-1"])],
      [`${companyId}/${agentId}/restore/1794528000000000001/persona.zip`,new Set(["persona-1"])],
      [`${companyId}/${agentId}/work/1794528000000000002/work.zip`,new Set(["work-1"])],
      [`${companyId}/32000000-0000-4000-8000-000000000002/restore/1/private.zip`,new Set(["foreign"])],
    ]);
    const requests:any[]=[];
    const fetchImpl=async(input:any,init:any)=>{
      const url=new URL(String(input)),body=String(init?.body??"");requests.push({url,body});
      if(url.hostname.startsWith("sts."))return new Response("<Credentials><AccessKeyId>TEMP</AccessKeyId><SecretAccessKey>SECRET</SecretAccessKey><SessionToken>TOKEN</SessionToken></Credentials>");
      const prefix=url.searchParams.get("prefix")??"";
      if(url.searchParams.has("versions"))return new Response(`<ListVersionsResult><IsTruncated>false</IsTruncated>${[...objects].flatMap(([key,vs])=>key.startsWith(prefix)?[...vs].map(version=>`<Version><Key>${encodeURIComponent(key)}</Key><VersionId>${version}</VersionId></Version>`):[]).join("")}</ListVersionsResult>`);
      if(url.searchParams.has("delete")){
        if(partial)return new Response("<DeleteResult><Error><Code>AccessDenied</Code></Error></DeleteResult>");
        for(const m of body.matchAll(/<Object><Key>(.*?)<\/Key><VersionId>(.*?)<\/VersionId><\/Object>/gu)){
          objects.get(m[1]!)?.delete(m[2]!);if(objects.get(m[1]!)?.size===0)objects.delete(m[1]!);
        }return new Response("<DeleteResult/>");
      }
      if(url.searchParams.get("list-type")==="2")return new Response(`<ListBucketResult><IsTruncated>false</IsTruncated>${[...objects.keys()].some(key=>key.startsWith(prefix))?"<Contents/>":""}</ListBucketResult>`);
      return new Response("unsupported",{status:500});
    };
    const storage=new AwsHomeErasureStorage({region:"ap-southeast-1",bucket:"legacy-homes",backupBucket:"native-backups",
      roleArn:"arn:aws:iam::1:role/home-eraser",stateVolumeId:"vol-1234",snapshotPolicyId:"policy-1234",snapshotTag:"daily",
      issuer:{accessKeyId:"ISSUER",secretAccessKey:"SECRET"},fetchImpl} as any);
    return {f,objects,requests,storage};
  }
  it("deletes every native manifest/part/orphan version and marker in exact scope, not a neighbouring agent",async()=>{
    const f=objects();assert.equal(await f.storage.empty(f.f.item),false);
    assert.equal(await f.storage.erase(f.f.item),6);assert.equal(await f.storage.empty(f.f.item),true);
    assert.equal(f.objects.size,1);assert.ok([...f.objects.values()][0]!.has("foreign"));
    const policies=f.requests.filter(r=>r.url.hostname.startsWith("sts.")).map(r=>JSON.parse(new URLSearchParams(r.body).get("Policy")!));
    assert.ok(policies.some(p=>JSON.stringify(p).includes(`native-backups/${companyId}/${agentId}/*`)));
  });
  it("an incomplete version delete and an unknown backup bucket fail closed",async()=>{
    const f=objects(true);await assert.rejects(f.storage.erase(f.f.item),/delete_incomplete/);
    f.f.inventory.objectStores[0]!.bucket="foreign-bucket";
    await assert.rejects(f.storage.erase(f.f.item),/scope_invalid/);
  });
});

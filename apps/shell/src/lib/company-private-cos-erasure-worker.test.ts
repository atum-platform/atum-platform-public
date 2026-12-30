import assert from "node:assert/strict";
import {describe,it} from "node:test";
import {AwsHomeErasureStorage,companyPrivateCosErasureWorker,type HomeErasureAuthority,
  type HomeErasureItem,type HomeErasureStorage,signedHeaders} from "./company-private-cos-erasure-worker.ts";

const owner="31000000-0000-4000-8000-000000000001",agent="32000000-0000-4000-8000-000000000001";
const other="32000000-0000-4000-8000-000000000002",erasure="33000000-0000-4000-8000-000000000001";
const cleanupAt="2026-11-03T00:00:00.000Z";
const item:HomeErasureItem={membershipIncarnation:"34000000-0000-4000-8000-000000000001",erasureId:erasure,
  ownerPrincipal:owner,agentPrincipal:agent,executorId:"35000000-0000-4000-8000-000000000001",
  homeId:"36000000-0000-4000-8000-000000000001",placementRevision:7,homeEpoch:4,
  objectPrefix:`v1/${owner}/${agent}/`,state:"fenced_pending",localCleanup:"recorded",writeFence:"recorded",
  localCleanupAt:cleanupAt,backupExpectedAt:"2026-11-11T00:00:00.000Z",backupHealth:null,pendingSnapshots:null,
  snapshotIds:null,storageEmptyAt:null,settleUntil:null,storageReverifiedAt:null,failureCount:0};

type StsConditionShape="per-action"|"request-tag-on-set-source"|"source-on-tag-session";
interface AwsFailure {status:number;code:string;message:string}
function fakeAws(options:{partial?:boolean;issuerStsActions?:string[];trustStsActions?:string[];
  issuerConditionShape?:StsConditionShape;trustConditionShape?:StsConditionShape;omitSourceIdentityRequest?:boolean;
  snapshotsFailure?:AwsFailure;volumesFailure?:AwsFailure;dlmFailure?:AwsFailure;
  listBody?:string;snapshotBody?:string}={}){
  const objects=new Map<string,Set<string>>([
    [`${item.objectPrefix}blobs/a`,new Set(["v1","v2"])],
    [`${item.objectPrefix}generations/1.manifest`,new Set(["v1","delete-1"])],
    [`v1/${owner}/${other}/generations/1.manifest`,new Set(["v1"])],
  ]);
  const snapshots=new Map<string,{startTime:string;state:string}>([["snap-aaa",{startTime:"2026-11-02T23:00:00.000Z",state:"pending"}]]);
  let lateVisible=false,assumeBody="",iamCalls=0;
  const signedRequests:Array<{url:URL;headers:Headers;body:string}>=[];
  const requiredStsActions=["sts:AssumeRole","sts:TagSession","sts:SetSourceIdentity"];
  const issuerStsActions=options.issuerStsActions??requiredStsActions;
  const trustStsActions=options.trustStsActions??requiredStsActions;
  const fetchImpl=async(input:URL|string|Request,init?:RequestInit)=>{
    const url=new URL(String(input)),body=String(init?.body??""),form=new URLSearchParams(body);
    signedRequests.push({url,headers:new Headers(init?.headers),body});
    if(url.hostname==="iam.amazonaws.com"){iamCalls+=1;return new Response("forbidden",{status:500})}
    if(url.hostname.startsWith("sts.")){
      assumeBody=body;
      const source=options.omitSourceIdentityRequest?null:form.get("SourceIdentity"),erasureTag=form.get("Tags.member.3.Value");
      const tagKeys=[form.get("Tags.member.1.Key"),form.get("Tags.member.2.Key"),form.get("Tags.member.3.Key")];
      const tagsValid=tagKeys.join(",")==="owner,agent,erasure"&&Boolean(form.get("Tags.member.1.Value"))&&
        Boolean(form.get("Tags.member.2.Value"))&&Boolean(erasureTag);
      const sourceValid=source?.startsWith("erasure-")===true&&source===`erasure-${erasureTag}`;
      // Model the three permission-only authorizations independently. RequestTag/TagKeys are
      // available to AssumeRole and TagSession here; sts:SourceIdentity is unavailable to
      // TagSession, and request-tag keys are unavailable to SetSourceIdentity.
      const policyAllows=(actions:string[],shape:StsConditionShape)=>requiredStsActions.every(action=>actions.includes(action))&&
        sourceValid&&tagsValid&&shape!=="source-on-tag-session"&&shape!=="request-tag-on-set-source";
      if(!policyAllows(issuerStsActions,options.issuerConditionShape??"per-action")||
        !policyAllows(trustStsActions,options.trustConditionShape??"per-action"))
        return new Response("<Error><Code>AccessDenied</Code></Error>",{status:403});
      return new Response("<AssumeRoleResponse><AssumeRoleResult><Credentials><AccessKeyId>TEMP</AccessKeyId><SecretAccessKey>SECRET</SecretAccessKey><SessionToken>TOKEN</SessionToken></Credentials></AssumeRoleResult></AssumeRoleResponse>");
    }
    if(url.hostname.startsWith("ec2.")){
      if(form.get("Action")==="DescribeVolumes"){
        if(options.volumesFailure)return new Response(`<Error><Code>${options.volumesFailure.code}</Code><Message>${options.volumesFailure.message}</Message></Error>`,
          {status:options.volumesFailure.status});
        return new Response("<DescribeVolumesResponse><volumeSet><item><tagSet><item><key>backup</key><value>executor-daily</value></item></tagSet></item></volumeSet></DescribeVolumesResponse>");
      }
      if(form.get("Action")==="DescribeSnapshots"){
        if(options.snapshotBody!==undefined)return new Response(options.snapshotBody);
        if(options.snapshotsFailure)return new Response(`<Error><Code>${options.snapshotsFailure.code}</Code><Message>${options.snapshotsFailure.message}</Message></Error>`,
          {status:options.snapshotsFailure.status});
        const requested=form.get("SnapshotId.1");
        if(requested){
          const snapshot=snapshots.get(requested);
          if(!snapshot)return new Response("<Error><Code>InvalidSnapshot.NotFound</Code></Error>",{status:400});
          return new Response(`<DescribeSnapshotsResponse><snapshotSet><item><snapshotId>${requested}</snapshotId><startTime>${snapshot.startTime}</startTime><status>${snapshot.state}</status></item></snapshotSet></DescribeSnapshotsResponse>`);
        }
        const visible=[...snapshots,...(lateVisible?[["snap-bbb",{startTime:"2026-11-02T23:59:59.000Z",state:"completed"}] as const]:[])];
        return new Response(`<DescribeSnapshotsResponse><snapshotSet>${visible.map(([id,snapshot])=>
          `<item><snapshotId>${id}</snapshotId><startTime>${snapshot.startTime}</startTime><status>${snapshot.state}</status></item>`).join("")}</snapshotSet></DescribeSnapshotsResponse>`);
      }
    }
    if(url.hostname.startsWith("dlm."))return options.dlmFailure?
      new Response(JSON.stringify({__type:options.dlmFailure.code,message:options.dlmFailure.message}),{status:options.dlmFailure.status}):
      new Response(JSON.stringify({Policy:{State:"ENABLED"}}));
    const prefix=url.searchParams.get("prefix")??"";
    if(url.searchParams.has("versions")){
      if(options.listBody!==undefined)return new Response(options.listBody);
      const rows=[...objects].flatMap(([key,versions])=>key.startsWith(prefix)?[...versions].map(version=>({key,version})):[]);
      return new Response(`<ListVersionsResult><IsTruncated>false</IsTruncated>${rows.map(({key,version})=>
        `${version.startsWith("delete-")?"<DeleteMarker>":"<Version>"}<Key>${encodeURIComponent(key)}</Key><VersionId>${version}</VersionId>${version.startsWith("delete-")?"</DeleteMarker>":"</Version>"}`).join("")}</ListVersionsResult>`);
    }
    if(url.searchParams.has("delete")){
      if(options.partial)return new Response("<DeleteResult><Error><Code>AccessDenied</Code></Error></DeleteResult>");
      for(const match of body.matchAll(/<Object><Key>(.*?)<\/Key><VersionId>(.*?)<\/VersionId><\/Object>/gu)){
        objects.get(match[1]!)?.delete(match[2]!);if(objects.get(match[1]!)?.size===0)objects.delete(match[1]!);
      }
      return new Response("<DeleteResult/>");
    }
    if(url.searchParams.get("list-type")==="2"){
      const current=[...objects.keys()].filter(key=>key.startsWith(prefix));
      return new Response(`<ListBucketResult><IsTruncated>false</IsTruncated>${current.map(key=>`<Contents><Key>${key}</Key></Contents>`).join("")}</ListBucketResult>`);
    }
    return new Response("missing",{status:404});
  };
  const storage=new AwsHomeErasureStorage({region:"ap-southeast-1",bucket:"bucket",
    roleArn:"arn:aws:iam::1:role/home-eraser",stateVolumeId:"vol-12345678",
    snapshotPolicyId:"policy-1234",snapshotTag:"executor-daily",
    issuer:{accessKeyId:"ISSUER",secretAccessKey:"SECRET",sessionToken:"ISSUER_TOKEN"},fetchImpl});
  return {storage,objects,snapshots,showLate:()=>{lateVisible=true},hideLate:()=>{lateVisible=false},
    assumeBody:()=>assumeBody,iamCalls:()=>iamCalls,signedRequests};
}

describe("private CoS exact-home erasure",()=>{
  it("matches the AWS published SigV4 vector and signs temporary-session tokens",()=>{
    const input={method:"GET",url:new URL("https://examplebucket.s3.amazonaws.com/test.txt"),region:"us-east-1" as const,
      service:"s3" as const,credentials:{accessKeyId:"AKIAIOSFODNN7EXAMPLE",
        secretAccessKey:"wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"},headers:{range:"bytes=0-9"},
      now:new Date("2013-05-24T00:00:00.000Z")};
    const published=signedHeaders(input);
    assert.equal(published.get("authorization"),"AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,SignedHeaders=host;range;x-amz-content-sha256;x-amz-date,Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41");
    const temporary=signedHeaders({...input,credentials:{...input.credentials,sessionToken:"SESSION_TOKEN_EXAMPLE"}});
    assert.equal(temporary.get("x-amz-security-token"),"SESSION_TOKEN_EXAMPLE");
    assert.equal(temporary.get("authorization"),"AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,SignedHeaders=host;range;x-amz-content-sha256;x-amz-date;x-amz-security-token,Signature=2d3f7ddfc18ecbee6d8da2c7a1b0a0943d08b662bf968fedfc01c7504f7ab505");
    assert.notEqual(temporary.get("authorization"),published.get("authorization"));
  });

  it("uses no IAM mutation, preserves another home, and tracks snapshot identities including late visibility",async()=>{
    const fake=fakeAws();
    assert.equal(await fake.storage.erase(item),4);assert.equal(await fake.storage.empty(item),true);
    assert.equal([...fake.objects.keys()].filter(key=>key.includes(other)).length,1);
    const captured=await fake.storage.captureBackups(item);
    assert.deepEqual(captured,{snapshotIds:["snap-aaa"],policyEnabled:true,volumeTagged:true});
    for(const request of fake.signedRequests.filter(value=>value.url.hostname.startsWith("ec2.")||value.url.hostname.startsWith("dlm."))){
      assert.equal(request.headers.get("x-amz-security-token"),"ISSUER_TOKEN");
      assert.match(request.headers.get("authorization")??"",/SignedHeaders=[^ ]*x-amz-security-token/u);
    }
    const snapshotRequest=fake.signedRequests.find(value=>new URLSearchParams(value.body).get("Action")==="DescribeSnapshots");
    assert.equal(snapshotRequest?.url.hostname,"ec2.ap-southeast-1.amazonaws.com");
    const snapshotForm=new URLSearchParams(snapshotRequest?.body);
    assert.equal(snapshotForm.get("Owner.1"),"self");assert.equal(snapshotForm.get("Filter.1.Name"),"volume-id");
    assert.equal(snapshotForm.get("Filter.1.Value.1"),"vol-12345678");
    assert.equal(snapshotForm.get("Filter.2.Name"),"tag:aws:dlm:lifecycle-policy-id");
    assert.equal(snapshotForm.get("Filter.2.Value.1"),"policy-1234");
    assert.equal(fake.signedRequests.some(value=>value.url.href==="https://dlm.ap-southeast-1.amazonaws.com/policies/policy-1234"),true);
    fake.snapshots.delete("snap-aaa");fake.showLate();
    assert.deepEqual(await fake.storage.verifyBackups(item,captured.snapshotIds),{
      remainingSnapshotIds:[],lateSnapshotIds:["snap-bbb"],policyEnabled:true,volumeTagged:true});
    fake.hideLate();
    assert.deepEqual(await fake.storage.verifyBackups(item,captured.snapshotIds),{
      remainingSnapshotIds:[],lateSnapshotIds:[],policyEnabled:true,volumeTagged:true});
    assert.equal(fake.iamCalls(),0);
    const assume=new URLSearchParams(fake.assumeBody());
    assert.equal(assume.get("SourceIdentity"),`erasure-${erasure}`);assert.equal(assume.get("Tags.member.3.Value"),erasure);
  });

  it("the fake STS requires all three actions in both the issuer and trust policies",async()=>{
    const missingIssuer=fakeAws({issuerStsActions:["sts:AssumeRole","sts:TagSession"]});
    await assert.rejects(missingIssuer.storage.erase(item),/home_erasure_sts_unavailable/u);
    const missingTrust=fakeAws({trustStsActions:["sts:AssumeRole","sts:TagSession"]});
    await assert.rejects(missingTrust.storage.erase(item),/home_erasure_sts_unavailable/u);
  });

  it("the fake STS rejects condition keys attached to the wrong permission-only action",async()=>{
    for(const options of [
      {trustConditionShape:"request-tag-on-set-source" as const},
      {trustConditionShape:"source-on-tag-session" as const},
      {issuerConditionShape:"request-tag-on-set-source" as const},
      {issuerConditionShape:"source-on-tag-session" as const},
    ])await assert.rejects(fakeAws(options).storage.erase(item),/home_erasure_sts_unavailable/u);
  });

  it("the fake STS requires SourceIdentity instead of only constraining it when present",async()=>{
    const fake=fakeAws({omitSourceIdentityRequest:true});
    await assert.rejects(fake.storage.erase(item),/home_erasure_sts_unavailable/u);
  });

  it("backup failures retain sanitized AWS service, status, code, and message",async()=>{
    const snapshots=fakeAws({snapshotsFailure:{status:403,code:"UnauthorizedOperation",
      message:"denied for ASIAIOSFODNN7EXAMPLE AWS_SESSION_TOKEN=do-not-print"}});
    await assert.rejects(snapshots.storage.captureBackups(item),error=>{
      assert.match(String(error),/service=ec2:DescribeSnapshots status=403 code=UnauthorizedOperation/u);
      assert.match(String(error),/message=denied for \[REDACTED_ACCESS_KEY\] \[REDACTED_CREDENTIAL\]/u);
      assert.doesNotMatch(String(error),/ASIAIOSFODNN7EXAMPLE|do-not-print/u);return true;
    });
    const volumes=fakeAws({volumesFailure:{status:401,code:"AuthFailure",message:"temporary credentials rejected"}});
    await assert.rejects(volumes.storage.captureBackups(item),
      /service=ec2:DescribeVolumes status=401 code=AuthFailure message=temporary credentials rejected/u);
    const dlm=fakeAws({dlmFailure:{status:403,code:"AccessDeniedException",message:"policy read denied"}});
    await assert.rejects(dlm.storage.captureBackups(item),
      /service=dlm:GetLifecyclePolicy status=403 code=AccessDeniedException message=policy read denied/u);
  });

  it("emits no receipt after a partial delete failure",async()=>{
    const fake=fakeAws({partial:true}),calls:any[]=[];
    const authority:HomeErasureAuthority={claim:async()=>[item],progress:async(_worker,input)=>{calls.push(input)}};
    const result=await companyPrivateCosErasureWorker({authority,storage:fake.storage,workerId:erasure,
      now:()=>Date.parse("2026-11-03T00:00:00Z")});
    assert.equal(result.failed,1);assert.deepEqual(calls.map(call=>call.operation),["backup_capture","defer"]);
  });
  it("malformed or partial successful inventory responses are never empty evidence",async()=>{
    for(const listBody of ["<Unexpected/>","<ListVersionsResult><IsTruncated>false</IsTruncated><Version/></ListVersionsResult>"])
      await assert.rejects(fakeAws({listBody}).storage.empty(item),/list_invalid/);
    for(const snapshotBody of ["<Unexpected/>","<DescribeSnapshotsResponse><snapshotSet><item><snapshotId>snap-aaa</snapshotId></item></snapshotSet></DescribeSnapshotsResponse>"])
      await assert.rejects(fakeAws({snapshotBody}).storage.captureBackups(item),/InvalidInventory/);
  });

  it("reappearing objects restart the full settle period before a later empty completion",async()=>{
    const due={...item,snapshotIds:[],storageEmptyAt:"2026-11-01T00:00:00.000Z",
      settleUntil:"2026-11-02T00:00:00.000Z"},calls:any[]=[];
    let empty=false,erases=0;
    const authority:HomeErasureAuthority={claim:async()=>[due],progress:async(_worker,input)=>{calls.push(input)}};
    const storage:HomeErasureStorage={erase:async()=>{erases+=1;empty=true;return 1},empty:async()=>empty,
      captureBackups:async()=>({snapshotIds:[],policyEnabled:true,volumeTagged:true}),
      verifyBackups:async()=>({remainingSnapshotIds:[],lateSnapshotIds:[],policyEnabled:true,volumeTagged:true})};
    const first=await companyPrivateCosErasureWorker({authority,storage,workerId:erasure,
      now:()=>Date.parse("2026-11-03T00:00:00Z")});
    assert.equal(first.settleRestarted,1);assert.equal(erases,1);
    assert.deepEqual(calls.map(call=>call.operation),["storage_empty"]);

    calls.length=0;
    const settled={...due,storageEmptyAt:"2026-11-03T00:00:00.000Z",settleUntil:"2026-11-04T00:00:00.000Z"};
    authority.claim=async()=>[settled];empty=true;
    const second=await companyPrivateCosErasureWorker({authority,storage,workerId:erasure,
      now:()=>Date.parse("2026-11-05T00:00:00Z")});
    assert.equal(second.completed,1);
    assert.deepEqual(calls.map(call=>call.operation),["storage_reverified","backup_inventory","complete"]);
  });

  it("an unavailable snapshot inventory stays pending while later actionable homes continue",async()=>{
    const waiting={...item,snapshotIds:null},good={...item,erasureId:"33000000-0000-4000-8000-000000000004",
      snapshotIds:[],storageEmptyAt:"2026-11-01T00:00:00.000Z",settleUntil:"2026-11-02T00:00:00.000Z"};
    const calls:any[]=[];
    const authority:HomeErasureAuthority={claim:async()=>[waiting,good],progress:async(_worker,input)=>{calls.push(input)}};
    const storage:HomeErasureStorage={erase:async()=>0,empty:async()=>true,
      captureBackups:async target=>{if(target===waiting)throw Error("inventory unavailable");
        return {snapshotIds:[],policyEnabled:true,volumeTagged:true}},
      verifyBackups:async()=>({remainingSnapshotIds:[],lateSnapshotIds:[],policyEnabled:true,volumeTagged:true})};
    const result=await companyPrivateCosErasureWorker({authority,storage,workerId:erasure,
      now:()=>Date.parse("2026-11-03T00:00:00Z")});
    assert.equal(result.failed,1);assert.equal(result.completed,1);
    assert.equal(calls.some(call=>call.operation==="defer"&&call.reason==="backup_unavailable"),true);
    assert.equal(calls.filter(call=>call.operation==="complete").length,1);
  });
});

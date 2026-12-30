import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import { once } from "node:events";
import test from "node:test";
import { createDriveIngress, type DriveIngressConfig } from "../src/ingress.ts";
const subject="01JDRVCMPNXQ7R8S9T0V2W3X4Y";
async function listen(server:Server) {server.listen(0,"127.0.0.1"); await once(server,"listening"); const a=server.address();assert.ok(a&&typeof a!=="string");return `http://127.0.0.1:${a.port}/`;}
async function close(server:Server) {server.closeAllConnections(); await new Promise<void>(resolve=>server.close(()=>resolve()));}
function config(origin:string):DriveIngressConfig {return {issuer:"https://mas.test/",companionClientId:subject,introspectionClientId:"reader",introspectionClientSecret:"fixture",openCloudOrigin:origin,publicOrigin:"https://drive.test/",openCloudTransferOrigin:"http://127.0.0.1:9140/",supabaseUrl:"https://sql.test/",supabaseApiKey:"public",authorityToken:"narrow"};}
const facts={known:true,kind:"human",state:"active",boundAsAgent:false,mappingState:"active",personalSpaceId:"owner-space"};
const deps={introspect:async()=>subject,subjectCheck:async()=>facts};

test("MOVE/COPY destinations remain on the authenticated owner's personal root and internal response credentials never escape",async t=>{
 let calls=0; let destination="";
 const cloud=createServer((req,res)=>{calls++;destination=String(req.headers.destination);res.setHeader("X-Reva-Transfer","private-transfer");res.setHeader("X-Access-Token","private-machine");res.setHeader("X-Unrelated","unknown");res.setHeader("OC-FileId","file-1");res.setHeader("ETag",'"version-1"');res.writeHead(204);res.end();});
 const ingress=createDriveIngress(config(await listen(cloud)),deps);const origin=await listen(ingress);
 t.after(async()=>{await close(ingress);await close(cloud);});
 const call=(dest:string,path="dav/spaces/owner-space/source")=>fetch(origin+path,{method:"MOVE",headers:{Authorization:"Bearer good",Destination:dest}});
 const good=await call("/dav/spaces/owner-space/renamed");assert.equal(good.status,204);assert.equal(destination,"https://drive.test/dav/spaces/owner-space/renamed");assert.equal(good.headers.get("etag"),'"version-1"');assert.equal(good.headers.get("oc-fileid"),"file-1");
 for(const h of ["x-reva-transfer","x-access-token","x-unrelated"])assert.equal(good.headers.get(h),null);
 for(const dest of ["https://foreign.test/dav/spaces/owner-space/renamed","/dav/spaces/other-space/renamed","https://user:pass@drive.test/dav/spaces/owner-space/renamed","/dav/spaces/owner-space/../other-space/file","/dav/spaces/owner-space/%2e%2e/other-space/file","/dav/spaces/owner-space/a%2fb","/dav/spaces/owner-space/%252fother","/dav/spaces/owner-space/file?token=secret"]){const denied=await call(dest);assert.equal(denied.status,403,dest);assert.equal(denied.headers.get("x-atum-drive-denial"),"invalid_destination");}
 assert.equal((await call("/dav/spaces/owner-space/renamed","dav/spaces/other-space/source")).status,403);
 const missing=await fetch(origin+"dav/spaces/owner-space/source",{method:"COPY",headers:{Authorization:"Bearer good"}});assert.equal(missing.status,403);assert.equal(calls,1,"denied copies never reach OpenCloud");
});

test("a mid-stream upstream failure closes the response and leaves ingress able to serve another request",async t=>{
 const cloud=createServer((req,res)=>{if(req.url==="/dav/spaces/owner-space/broken"){res.writeHead(200,{"content-length":"1000"});res.write("partial");setTimeout(()=>res.destroy(),20);}else res.end("healthy");});
 const ingress=createDriveIngress(config(await listen(cloud)),deps);const origin=await listen(ingress);
 t.after(async()=>{await close(ingress);await close(cloud);});
 const broken=await fetch(origin+"dav/spaces/owner-space/broken",{headers:{Authorization:"Bearer good"}});await assert.rejects(broken.text());
 assert.equal(await (await fetch(origin+"dav/spaces/owner-space/healthy",{headers:{Authorization:"Bearer good"}})).text(),"healthy");
});

test("client disconnect aborts the private upstream body",async t=>{
 let resolveClosed:()=>void;const closed=new Promise<void>(resolve=>resolveClosed=resolve);
 const cloud=createServer((_req,res)=>{res.writeHead(200);res.write("first");res.on("close",()=>resolveClosed());});
 const ingress=createDriveIngress(config(await listen(cloud)),deps);const origin=await listen(ingress);
 t.after(async()=>{await close(ingress);await close(cloud);});
 const control=new AbortController();const response=await fetch(origin+"dav/spaces/owner-space/file",{signal:control.signal,headers:{Authorization:"Bearer good"}});control.abort();await assert.rejects(response.text());
 let timer:ReturnType<typeof setTimeout>;
 await Promise.race([closed,new Promise<void>((_,reject)=>{timer=setTimeout(()=>reject(new Error("upstream was not aborted")),2000);})]).finally(()=>clearTimeout(timer!));
});

test("an active download can exceed thirty seconds without the old total timeout",{timeout:40000},async t=>{
 const chunks=5;const cloud=createServer((_req,res)=>{res.writeHead(200,{"content-length":String(chunks)});res.write("x");let sent=1;const timer=setInterval(()=>{res.write("x");if(++sent===chunks){clearInterval(timer);res.end();}},8000);res.on("close",()=>clearInterval(timer));});
 const ingress=createDriveIngress(config(await listen(cloud)),deps);const origin=await listen(ingress);
 t.after(async()=>{await close(ingress);await close(cloud);});
 assert.equal(await (await fetch(origin+"dav/spaces/owner-space/large",{headers:{Authorization:"Bearer good"}})).text(),"x".repeat(chunks));
});

import { constants, openSync, fstatSync, readFileSync, closeSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import path from "node:path";
import { readTaskFile, writeTaskFile, type TaskFileOperation } from "./task-files.ts";
import type { OpenCloudFileConfig } from "./opencloud-files.ts";
import { WORKSPACE_ROUTE, workspaceBroker } from "./workspace-broker.ts";

const UUID="[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}";
const ROUTE=new RegExp(`^/atum/task-files/executors/(${UUID})/grants/(${UUID})/invocations/(${UUID})/(read|artifacts/(${UUID}))$`);
const MAX=5*1024*1024;
export interface TaskFileBrokerConfig {
  platformUrl:string;
  privateFiles:OpenCloudFileConfig;
  /** Only a loopback seam test may use HTTP for DA. */
  allowInsecureTransport?:boolean;
}
function privateBytes(file:string,limit:number):Buffer {
  if(typeof file!=="string" || !path.isAbsolute(file))throw Error("task_file_custody_invalid");
  const fd=openSync(file,constants.O_RDONLY|constants.O_NOFOLLOW);
  try {
    const s=fstatSync(fd);
    if(!s.isFile() || s.size>limit || (s.mode&0o077)!==0 || process.getuid && s.uid!==process.getuid()) throw Error("task_file_custody_invalid");
    return readFileSync(fd);
  } finally {closeSync(fd);}
}
/** Configuration names a protected key file; no key enters env, argv or logs. */
export function taskFileBrokerConfig(file:string):TaskFileBrokerConfig {
  const value=JSON.parse(privateBytes(file,16384).toString("utf8"));
  if(!value || Object.keys(value).sort().join(",")!=="dataOrigin,gatewayUrl,machineKeyFile,platformUrl") throw Error("task_file_configuration_invalid");
  for(const name of ["dataOrigin","gatewayUrl","platformUrl"]) {
    const u=new URL(value[name]);
    if(!["http:","https:"].includes(u.protocol) || u.username || u.password || u.search || u.hash
      || name==="platformUrl" && (u.protocol!=="https:" || u.pathname!=="/")) throw Error("task_file_configuration_invalid");
  }
  const key=privateBytes(value.machineKeyFile,4096).toString("utf8").trim();
  if(!key || /[\s\0]/.test(key)) throw Error("task_file_custody_invalid");
  return {platformUrl:value.platformUrl,privateFiles:{gatewayUrl:value.gatewayUrl,dataOrigin:value.dataOrigin,
    machineAuthKey:key,serviceAccountId:"",serviceAccountSecret:""}};
}
async function body(request:AsyncIterable<Uint8Array>|Iterable<Uint8Array>,max:number):Promise<Buffer> {
  const parts:Buffer[]=[];let size=0;
  for await(const part of request) {
    size+=part.length;
    if(size>max) throw Error("task_file_size_limit");
    parts.push(Buffer.from(part));
  }
  return Buffer.concat(parts,size);
}
/** A controller credential is forwarded to DA, never mistaken for a human MAS grant. */
export function taskFileBroker(config:TaskFileBrokerConfig,requestImpl=fetch) {
  const url=new URL(config.platformUrl);
  if((url.protocol!=="https:" && !(config.allowInsecureTransport && url.protocol==="http:")) || url.pathname!=="/"
    || url.username || url.password || url.search || url.hash) throw Error("task_file_configuration_invalid");
  // Workspace transactions (S1 §3.6) share this origin, credential and private CS3 custody.
  const workspace=workspaceBroker({platformUrl:config.platformUrl,privateFiles:config.privateFiles,
    ...(config.allowInsecureTransport?{allowInsecureTransport:true}:{})},requestImpl);
  return async(request:IncomingMessage,response:ServerResponse):Promise<void>=>{
    const workspaceRoute=WORKSPACE_ROUTE.exec(request.url??"");
    if(workspaceRoute) return workspace(request,response,workspaceRoute);
    response.setHeader("cache-control","no-store");
    try {
      const route=ROUTE.exec(request.url??"");
      const controller=request.headers["x-atum-controller"];
      const bearer=request.headers.authorization;
      if(!route || !new RegExp(`^${UUID}$`).test(String(controller??"")) || typeof bearer!=="string" || !/^Bearer [A-Za-z0-9_-]{43}$/.test(bearer)
        || request.headers.cookie || request.headers.origin || request.headers["x-atum-principal"])
        throw Error("task_file_denied");
      const [,executor,grant,invocation,action,artifact]=route;
      if(action==="read" ? request.method!=="GET" : request.method!=="PUT" || request.headers["content-type"]!=="application/octet-stream")
        throw Error("task_file_invalid");
      const operation:TaskFileOperation=async(input)=>{
        const result=await requestImpl(new URL(`api/matrix/v1/cloud/controller/executors/${executor}/files`,url),{
          method:"POST",redirect:"error",credentials:"omit",cache:"no-store",signal:AbortSignal.timeout(10000),
          headers:{authorization:bearer,"x-atum-controller":String(controller),"content-type":"application/json"},body:JSON.stringify(input),
        });
        const bytes=await body(result.body??[],32768);
        if(!result.ok) throw Error("task_file_denied");
        return JSON.parse(bytes.toString("utf8"));
      };
      if(action==="read") {
        const result=await readTaskFile(config.privateFiles,operation,grant!,invocation!);
        response.writeHead(200,{"content-type":"application/octet-stream","content-length":result.bytes.length,
          "x-atum-file-receipt":Buffer.from(JSON.stringify(result.receipt)).toString("base64url")});
        response.end(result.bytes);
      } else {
        const bytes=await body(request,MAX);
        const result=await writeTaskFile(config.privateFiles,operation,grant!,invocation!,artifact!,bytes);
        response.writeHead(200,{"content-type":"application/json"});response.end(JSON.stringify(result));
      }
    } catch {
      // No provider response, key, ticket URL or exception string crosses this boundary.
      if(response.headersSent || response.destroyed) {response.destroy();return;}
      response.writeHead(403,{"content-type":"application/json"});response.end('{"reason":"task_file_unavailable"}');
    }
  };
}

// @vitest-environment node
import { expect, it, vi } from "vitest";
import { currentMatrixDevice, finishOwnDeviceSessions } from "../matrix-device-session";
import { matrixDomainHandler, masAuthority, type MatrixAuthorityConfig } from "../matrix-authority";
const user = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
const id = "01ARZ3NDEKTSV4RRFFQ69G5FAW";
const id2 = "01ARZ3NDEKTSV4RRFFQ69G5FAX";
const config: MatrixAuthorityConfig = { issuer: "https://mas.example/", nativeClientId: "native",
  introspectionClientId: "reader", introspectionClientSecret: "test-reader", operatorClientId: "operator",
  operatorClientSecret: "test-operator", adminBaseUrl: "https://admin.example/" };
const domain = () => ({ active: true, client_id: "native", sub: user, token_type: "access_token",
  scope: "openid", nbf: Date.now()/1000-10, exp: Date.now()/1000+3600 });
const matrix = () => ({...domain(), scope: "urn:matrix:client:api:* urn:matrix:client:device:CURRENT"});
const json = (body: unknown, status=200) => new Response(JSON.stringify(body), {status, headers:{"content-type":"application/json"}});
const item = (type="oauth2-session", device="OTHER", session=id) => ({type, id:session, attributes:{user_id:user,
  scope:`urn:matrix:client:device:${device}`, device_id:device, finished_at:null as string|null}});
const terminal = (value: ReturnType<typeof item>) => ({...value, attributes:{...value.attributes, finished_at:"2026-11-05T00:00:00Z"}});
function transport(options: { foreign?: boolean; failCompat?: boolean; race?: boolean; badRace?: boolean; failSecond?: boolean; paginate?: boolean } = {}) {
  const writes: string[]=[];
  const reads: string[]=[];
  const oauth=item(); const compat=item("compat-session","OTHER",id2);
  const request=vi.fn(async(path:string, method:string) => {
    const url=new URL(path, config.adminBaseUrl);
    if(method === "POST") {
      writes.push(path);
      if(options.failSecond && path.includes("compat")) return json({},503);
      if(options.race) return json({},400);
      return json({data:terminal(path.includes("compat")?compat:oauth)});
    }
    reads.push(path);
    if(!url.search) return json({data: options.badRace ? oauth : terminal(oauth)});
    expect(url.searchParams.get("filter[user]")).toBe(user);
    expect(url.searchParams.get("filter[status]")).toBe("active");
    const isCompat=path.includes("compat");
    if(isCompat && options.failCompat) return json({},503);
    if(url.searchParams.has("page[after]")) return json({data:[],links:{next:null}});
    const row=isCompat?compat:oauth;
    return json({data:[options.foreign?{...row,attributes:{...row.attributes,user_id:"someone-else"}}:row],
      links:{next:options.paginate?"https://attacker.example/steal":null}});
  });
  return {request,json:async(response:Response)=>response.json(),writes,reads};
}
const binding={masUser:user,deviceId:"OTHER",currentDeviceId:"CURRENT"};
it("finishes exactly the matching OAuth and compat sessions after fully enumerating both",async()=>{
  const t=transport(); await finishOwnDeviceSessions(t,binding);
  expect(t.writes).toEqual([`/api/admin/v1/oauth2-sessions/${id}/finish`,`/api/admin/v1/compat-sessions/${id2}/finish`]);
});
it("uses the existing MAS admin grant transport without forwarding user tokens or following redirects",async()=>{
  const t=transport();
  const fetcher=vi.fn(async(input:any,init:RequestInit={})=>{
    const url=String(input);
    if(url.endsWith("/.well-known/openid-configuration")) return json({issuer:config.issuer,token_endpoint:`${config.issuer}oauth2/token`});
    if(url.endsWith("/oauth2/token")) return json({access_token:"test-admin",token_type:"Bearer",expires_in:60});
    expect(new Headers(init.headers).get("authorization")).toBe("Bearer test-admin");
    expect(init.redirect).toBe("error");
    return t.request(new URL(url).pathname+new URL(url).search, init.method!);
  });
  await masAuthority(config,{pooledFetch:fetcher,freshFetch:fetcher}).endDeviceSession!(binding);
  expect(t.writes).toHaveLength(2);
});
it("reconstructs pagination locally even when next points elsewhere",async()=>{
  const t=transport({paginate:true}); await finishOwnDeviceSessions(t,binding);
  expect(t.reads).toHaveLength(4); expect(t.reads.every(path=>path.startsWith('/api/admin/v1/'))).toBe(true);
});
it("refuses foreign ownership and incomplete reads before any finish",async()=>{
  for(const options of [{foreign:true},{failCompat:true}]) {
    const t=transport(options); await expect(finishOwnDeviceSessions(t,binding)).rejects.toMatchObject({status:503});
    expect(t.writes).toEqual([]);
  }
});
it("absence and already-ended targets succeed without writes",async()=>{
  for(const rows of [[],[terminal(item())],[item("oauth2-session","OTHER_SUFFIX")]]) {
    const t={request:vi.fn(async(path:string)=>json({data:path.includes("compat")?[]:rows,links:{next:null}})),json:async(r:Response)=>r.json()};
    await finishOwnDeviceSessions(t,binding);
    expect(t.request.mock.calls).toHaveLength(2);
  }
});
it("confirms a concurrent finish and rejects a still-active resource",async()=>{
  for(const badRace of [false,true]) {
    const t=transport({race:true,badRace});
    // Only OAuth for this race test; compat intentionally has no target.
    const base=t.request; t.request=vi.fn(async(path,method)=>path.includes("compat")?json({data:[],links:{next:null}}):base(path,method));
    if(badRace) await expect(finishOwnDeviceSessions(t,binding)).rejects.toMatchObject({status:503});
    else await finishOwnDeviceSessions(t,binding);
  }
});
it("partial finish remains an error and is safely retryable",async()=>{
  const t=transport({failSecond:true}); await expect(finishOwnDeviceSessions(t,binding)).rejects.toMatchObject({status:503});
  expect(t.writes).toHaveLength(2);
});
it("protects the current device even at the admin adapter boundary",async()=>{
  const t=transport(); await expect(finishOwnDeviceSessions(t,{...binding,deviceId:"CURRENT"})).rejects.toMatchObject({status:409});
  expect(t.request).not.toHaveBeenCalled();
});
it("accepts both Matrix scope spellings and refuses invalid current-token proofs",()=>{
  expect(currentMatrixDevice(matrix(),config.issuer,user)).toBe("CURRENT");
  expect(currentMatrixDevice({...matrix(),scope:"urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:CURRENT"},config.issuer,user)).toBe("CURRENT");
  for(const patch of [{active:false},{sub:"foreign"},{token_type:"refresh_token"},{scope:"openid"},{exp:0},{nbf:Infinity},{iss:"https://foreign/"},
    {scope:matrix().scope+" urn:matrix:client:device:OTHER"}])
    expect(()=>currentMatrixDevice({...matrix(),...patch},config.issuer,user)).toThrow("matrix_401");
});
export function handler(proof:unknown=matrix(), domainProof:unknown=domain()) {
  const end=vi.fn(async()=>{});
  const mas={introspect:vi.fn(async(token:string)=>token==="domain"?domainProof:proof),endDeviceSession:end,
    userStatus:async()=>"active" as const,session:async()=>null,agentUser:async()=>({id:user,matrixUser:"@user:example"})};
  return {end,mas,handle:matrixDomainHandler(config,mas,async()=>({issuer:config.issuer,subject:user,principal:"principal"}))};
}
export function request(body:unknown={deviceId:"OTHER"},headers:Record<string,string>={}) {
  return new Request("https://api.example/api/matrix/v1/device-sessions/end",{method:"POST",headers:{authorization:"Bearer domain",
    "content-type":"application/json","x-atum-matrix-authorization":"Bearer matrix",...headers},body:JSON.stringify(body)});
}
it("normal authenticated domain entry point binds writes to the introspected owner",async()=>{
  const f=handler();const result=await f.handle(request(),"end-device-session");
  expect(result.status).toBe(200); expect(await result.json()).toEqual({schemaVersion:1,deviceId:"OTHER",status:"ended"});
  expect(result.headers.get("cache-control")).toBe("no-store"); expect(f.end).toHaveBeenCalledWith(binding);
});
it("denies current/foreign devices, spoofed authority and invalid tokens before writes",async()=>{
  for(const [body,headers,proof,domainProof,status] of [
    [{deviceId:"CURRENT"},{},matrix(),domain(),409],
    [{deviceId:"OTHER",userId:"foreign"},{},matrix(),domain(),400],
    [{deviceId:"OTHER"},{cookie:"session=x"},matrix(),domain(),403],
    [{deviceId:"OTHER"},{origin:"https://web.example"},matrix(),domain(),403],
    [{deviceId:"OTHER"},{"x-atum-principal":"foreign"},matrix(),domain(),403],
    [{deviceId:"OTHER"},{"x-atum-matrix-authorization":""},matrix(),domain(),401],
    [{deviceId:"OTHER"},{},{...matrix(),sub:"foreign"},domain(),401],
    [{deviceId:"OTHER"},{},matrix(),{...domain(),active:false},401],
  ] as const) {
    const f=handler(proof,domainProof); expect((await f.handle(request(body,headers),"end-device-session")).status).toBe(status);
    expect(f.end).not.toHaveBeenCalled();
  }
});

it("accepts MAS v1.24 terminal pages that omit the next link", async () => {
  const t = { request: vi.fn(async () => json({ data: [], links: { self: "/api/admin/v1/oauth2-sessions" } })),
    json: async (r: Response) => r.json() };
  await finishOwnDeviceSessions(t, binding);
  expect(t.request).toHaveBeenCalledTimes(2);
});
it("fails closed on malformed pagination, resource IDs, terminal state and finish responses", async () => {
  for (const body of [{data: [], links: {next: 42}}, {data: [item()], links: null},
    {data: [{...item(), id: "../foreign"}], links: {}},
    {data: [{...item(), attributes: {...item().attributes, finished_at: "invalid"}}], links: {}}]) {
    const t = {request: vi.fn(async () => json(body)), json: async (r: Response) => r.json()};
    await expect(finishOwnDeviceSessions(t, binding)).rejects.toMatchObject({status: 503});
  }
  for (const status of [200, 400, 404, 500]) {
    const t = transport(); const base = t.request;
    t.request = vi.fn(async (path, method) => method === "POST" ? json({data: item()}, status) : base(path, method));
    await expect(finishOwnDeviceSessions(t, binding)).rejects.toMatchObject({status: 503});
  }
});
it("retries after a partial finish by enumerating remaining sessions", async () => {
  const rows = [item(), item("compat-session", "OTHER", id2)];
  let fail = true;
  const writes: string[] = [];
  const t = {json: async (r: Response) => r.json(), request: vi.fn(async (path: string, method: string) => {
    const kind = path.includes("compat") ? "compat-session" : "oauth2-session";
    if (method === "GET") return json({data: rows.filter(row => row.type === kind && row.attributes.finished_at === null), links: {}});
    writes.push(path);
    if (kind === "compat-session" && fail) { fail = false; return json({}, 503); }
    const row = rows.find(row => row.type === kind)!;
    row.attributes.finished_at = "2026-11-05T00:00:00Z";
    return json({data: row});
  })};
  await expect(finishOwnDeviceSessions(t, binding)).rejects.toMatchObject({status: 503});
  await finishOwnDeviceSessions(t, binding);
  await finishOwnDeviceSessions(t, binding);
  expect(writes.filter(path => path.includes("oauth2"))).toHaveLength(1);
  expect(writes.filter(path => path.includes("compat"))).toHaveLength(2);
});
it("ends both OAuth scope aliases while preserving other devices and exact-case IDs", async () => {
  const stable = item();
  const legacy = item("oauth2-session", "OTHER", id2);
  legacy.attributes.scope = "urn:matrix:org.matrix.msc2967.client:device:OTHER";
  const other = item("oauth2-session", "other", "01ARZ3NDEKTSV4RRFFQ69G5FAY");
  const writes: string[] = [];
  const t = {json: async (r: Response) => r.json(), request: vi.fn(async (path: string, method: string) => {
    if (method === "GET") return json({data: path.includes("compat") ? [] : [stable, legacy, other], links: {}});
    writes.push(path);
    return json({data: terminal(path.includes(id2) ? legacy : stable)});
  })};
  await finishOwnDeviceSessions(t, binding);
  expect(writes).toEqual([`/api/admin/v1/oauth2-sessions/${id}/finish`, `/api/admin/v1/oauth2-sessions/${id2}/finish`]);
});
it("refuses repeated pagination instead of finishing a truncated selection", async () => {
  const t = {json: async (r: Response) => r.json(), request: vi.fn(async () =>
    json({data: [item()], links: {next: "/next"}}))};
  await expect(finishOwnDeviceSessions(t, binding)).rejects.toMatchObject({status: 503});
  expect(t.request).toHaveBeenCalledTimes(2);
});

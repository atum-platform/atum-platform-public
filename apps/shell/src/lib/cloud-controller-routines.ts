import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { activeCloudParticipants, controllerCloudBinding, type ControllerAuthorityInput } from "./cloud-controller-definition.ts";
import { cloudBody } from "./matrix-cloud-domain.ts";

const UUID=/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const DIGEST=/^[a-f0-9]{64}$/;
const SCHEDULE=/^[A-Za-z0-9_-]{1,64}$/;
function object(value:unknown):value is Record<string,unknown> {
  return !!value&&typeof value==="object"&&!Array.isArray(value);
}
function exact(value:Record<string,unknown>,keys:string[]):boolean {
  return Object.keys(value).sort().join(",")===[...keys].sort().join(",");
}

export interface ControllerRoutine {
  executionProfile?:"first-run-google/1";
  scheduleId:string;
  definitionDigest:string;
  nextOccurrenceAt:number;
  catchupWindowMs:number;
  title:string;
  prompt:string;
  notifications:boolean;
}
export interface ControllerRoutineSnapshot {
  profile:"atum.controller-routines/1";
  agentPrincipal:string;
  legacyState:"unknown"|"clear"|"present";
  routines:ControllerRoutine[];
}

export function controllerRoutineSnapshot(value:unknown,agent:string):ControllerRoutineSnapshot {
  if(!object(value)||!exact(value,["profile","agentPrincipal","legacyState","routines"])
    ||value.profile!=="atum.controller-routines/1"||value.agentPrincipal!==agent
    ||!["unknown","clear","present"].includes(String(value.legacyState))
    ||!Array.isArray(value.routines)||value.routines.length>64)throw new CloudAuthorityError(503, "store_unavailable");
  const ids=new Set<string>();
  for(const raw of value.routines) {
    if(!object(raw)||!exact(raw,["scheduleId","definitionDigest","nextOccurrenceAt","catchupWindowMs","title","prompt","notifications",...(raw.executionProfile==="first-run-google/1"?["executionProfile"]:[])])
      ||typeof raw.scheduleId!=="string"||!SCHEDULE.test(raw.scheduleId)||ids.has(raw.scheduleId)
      ||typeof raw.definitionDigest!=="string"||!DIGEST.test(raw.definitionDigest)
      ||!Number.isSafeInteger(raw.nextOccurrenceAt)||Number(raw.nextOccurrenceAt)<0
      ||!Number.isSafeInteger(raw.catchupWindowMs)||Number(raw.catchupWindowMs)<120_000||Number(raw.catchupWindowMs)>7_200_000
      ||typeof raw.title!=="string"||!raw.title||[...raw.title].length>120
      ||typeof raw.prompt!=="string"||!raw.prompt||[...raw.prompt].length>20_000
      ||Buffer.byteLength(raw.prompt,"utf8")>65_536
      ||typeof raw.notifications!=="boolean")
      throw new CloudAuthorityError(503, "store_unavailable");
    ids.add(raw.scheduleId);
  }
  return value as unknown as ControllerRoutineSnapshot;
}

interface ControllerRoutineInventory {
  profile:"atum.controller-routine-inventory/1";
  generation:number;
  schedules:Array<{scheduleId:string;definitionDigest:string}>;
}

function routineInventoryInput(value:unknown):ControllerRoutineInventory {
  if(!object(value)||!exact(value,["profile","generation","schedules"])
    ||value.profile!=="atum.controller-routine-inventory/1"
    ||!Number.isSafeInteger(value.generation)||Number(value.generation)<0
    ||!Array.isArray(value.schedules)||value.schedules.length>64)throw new CloudAuthorityError(400,"invalid");
  const ids=new Set<string>();
  for(const raw of value.schedules) {
    if(!object(raw)||!exact(raw,["scheduleId","definitionDigest"])
      ||typeof raw.scheduleId!=="string"||!SCHEDULE.test(raw.scheduleId)||ids.has(raw.scheduleId)
      ||typeof raw.definitionDigest!=="string"||!DIGEST.test(raw.definitionDigest))
      throw new CloudAuthorityError(400,"invalid");
    ids.add(raw.scheduleId);
  }
  return value as unknown as ControllerRoutineInventory;
}

function routineInventoryResult(value:unknown):Record<string,unknown> {
  if(!object(value)||!exact(value,["profile","state","legacyCount","generation"])
    ||value.profile!=="atum.controller-routine-inventory/1"||!["clear","present"].includes(String(value.state))
    ||!Number.isSafeInteger(value.legacyCount)||Number(value.legacyCount)<0||Number(value.legacyCount)>64
    ||!Number.isSafeInteger(value.generation)||Number(value.generation)<0
    ||(value.state==="clear")!==(value.legacyCount===0))throw new CloudAuthorityError(503, "store_unavailable");
  return value;
}

export async function controllerRoutines(input:ControllerAuthorityInput&{request:Request}) {
  if(input.request.method!=="GET"||new URL(input.request.url).search||input.request.body!==null
    ||!UUID.test(input.executor))throw new CloudAuthorityError(400,"invalid");
  const binding=await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas,input.issuer,binding);
  return controllerRoutineSnapshot(await input.rpc("cloud_controller_agent_routines",{
    p_controller:input.controller,p_executor:input.executor,p_credential_digest:input.digest,
  }),binding.agentPrincipal);
}

export async function controllerRoutineInventory(input:ControllerAuthorityInput&{request:Request}) {
  if(input.request.method!=="POST"||new URL(input.request.url).search||!UUID.test(input.executor))
    throw new CloudAuthorityError(400,"invalid");
  const body=routineInventoryInput(await cloudBody(input.request,16_384));
  const binding=await controllerCloudBinding(input);
  await activeCloudParticipants(input.mas,input.issuer,binding);
  return routineInventoryResult(await input.rpc("cloud_controller_agent_routine_inventory",{
    p_controller:input.controller,p_executor:input.executor,p_credential_digest:input.digest,p_input:body,
  }));
}

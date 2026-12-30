import {connectionServices,failure} from '../../../../lib/connection-device-flow.ts';
import {createAgentControlRoute} from '../../../../lib/host-agent-control.ts';
export const runtime='nodejs';
export async function POST(request:Request):Promise<Response>{
 try{return await createAgentControlRoute(connectionServices())(request);}catch(error){return failure(error);}
}

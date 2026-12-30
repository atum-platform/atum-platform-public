import {connectionServices,failure} from '../../../../lib/connection-device-flow.ts';
import {createDeskRoute} from '../../../../lib/host-desk.ts';
export const runtime='nodejs';
export async function POST(request:Request):Promise<Response>{
 try{return await createDeskRoute(connectionServices())(request);}catch(error){return failure(error);}
}

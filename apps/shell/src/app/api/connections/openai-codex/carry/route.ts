import { connectionServices, failure } from '../../../../../lib/connection-device-flow.ts';
import { createCarryRoute } from '../../../../../lib/chatgpt-carry.ts';
export const runtime = 'nodejs';
export async function POST(request:Request):Promise<Response> {
  try {return await createCarryRoute(connectionServices())(request);}
  catch(error) {return failure(error);}
}

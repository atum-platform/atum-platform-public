import { handleMatrixCloudController } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
async function handle(request: Request, context: {params: Promise<{path:string[]}>}) {
  return handleMatrixCloudController(request,(await context.params).path);
}
export {handle as GET,handle as POST,handle as DELETE,handle as PUT,handle as PATCH,handle as HEAD,handle as OPTIONS};

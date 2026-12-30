import { handleMatrixBrowserDomain } from "@/lib/matrix-domain-server";
import { matrixCloudResource } from "@/lib/matrix-cloud-routes";
import { cloudReply } from "@/lib/matrix-cloud-domain";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
async function handle(request: Request, context: {params: Promise<{path: string[]}>}) {
  const resource = matrixCloudResource((await context.params).path);
  return resource ? handleMatrixBrowserDomain(request,resource) : cloudReply({error:"matrix_404"},404);
}
export {handle as GET,handle as POST,handle as DELETE,handle as PUT,handle as PATCH,handle as HEAD,handle as OPTIONS};

import { handleMatrixBrowserDomain } from "@/lib/matrix-domain-server";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
function handle(request: Request) { return handleMatrixBrowserDomain(request,"drive-account"); }
export {handle as GET,handle as POST,handle as DELETE,handle as PUT,handle as PATCH,handle as HEAD,handle as OPTIONS};

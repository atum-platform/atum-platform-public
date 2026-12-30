// @vitest-environment node
import { expect, it, vi } from "vitest";
vi.mock("@/lib/matrix-domain-server", () => ({handleMatrixDomain:vi.fn(async()=>new Response('{}'))}));
import { handleMatrixDomain } from "@/lib/matrix-domain-server";
import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const POST = matrixV1RouteHandler("device-sessions/end", "POST");
it("dispatches the endpoint through the shared Matrix domain authority",async()=>{
  const request=new Request("https://api.example/api/matrix/v1/device-sessions/end",{method:"POST"});
  await POST(request); expect(handleMatrixDomain).toHaveBeenCalledWith(request,"end-device-session");
});

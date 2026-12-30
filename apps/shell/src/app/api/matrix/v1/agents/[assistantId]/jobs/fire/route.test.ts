// @vitest-environment node
import { expect, test, vi } from "vitest";
const domain = vi.hoisted(() => vi.fn());
vi.mock("@/lib/matrix-domain-server", () => ({ handleMatrixDomain: domain }));
import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const fire = matrixV1RouteHandler("agents/[assistantId]/jobs/fire", "POST");
const occurrence = matrixV1RouteHandler("agents/[assistantId]/jobs/occurrence", "POST");
const grant = matrixV1RouteHandler("agents/[assistantId]/jobs/grant", "POST");
test("all public paths dispatch through MAS domain authority and normalize outer refusals", async () => {
  const assistantId = "11111111-1111-4111-8111-111111111111";
  for (const [post, action] of [[fire,"job-fire"],[occurrence,"job-occurrence"],[grant,"job-grant"]] as const) {
    domain.mockResolvedValueOnce(Response.json({ error: "matrix_401" }, { status: 401 }));
    const request = new Request("https://api.test", { method: "POST" });
    const response = await post(request, { params: Promise.resolve({ assistantId }) });
    expect(domain).toHaveBeenLastCalledWith(request, { kind: "agent", id: assistantId, action });
    expect(await response.json()).toEqual({ profile: "atum.mac-job-fire/1", code: "denied" });
  }
});

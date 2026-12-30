import { describe, it, expect, vi } from "vitest";
import { cloudSignup } from "../cloud-signup.ts";
import { cloudAgentCreate } from "../cloud-agent-create.ts";
import { MatrixAuthorityError, type MatrixAgentLifecycleDomain, type Rpc } from "../matrix-authority.ts";
vi.mock("../matrix-agent-lifecycle.ts", () => ({
  policyDefaultAlias: async () => "native-model",
  seedAgentDefinition: async () => undefined,
}));
const owner = { principal: "owner", issuer: "https://synthetic.invalid", subject: "owner" };
function fixture() {
  const rpc = vi.fn<Rpc>(async name => {
    if (name === "cloud_signup_eligible") return { eligible: true, assistantId: "assistant" };
    if (name === "mobile_agent_lifecycle_resume") throw new MatrixAuthorityError(404);
    if (name === "agent_runtime_read") return { runtime: "hermes", desired: "stopped" };
    throw new Error(`Unexpected controller call ${name}`);
  });
  const hermes = vi.fn<() => Promise<"capacity" | "preparing" | "cloud" | "existing_account">>();
  const lifecycle = { operation: vi.fn(), capability: vi.fn() } as unknown as MatrixAgentLifecycleDomain;
  return { rpc, hermes, lifecycle };
}
describe("S2 creation", () => {
  it("default retries capacity and preparation through to native completion", async () => {
    const f = fixture();
    f.hermes.mockResolvedValueOnce("capacity").mockResolvedValueOnce("preparing").mockResolvedValue("cloud");
    const signup = cloudSignup(f.rpc, { enabled: () => true, hermes: f.hermes });
    for (const state of ["capacity", "preparing", "cloud"]) expect((await signup.ensure(owner, "agent")).state).toBe(state);
  });
  it("concurrent default requests share the existing work", async () => {
    const f = fixture(); f.hermes.mockResolvedValue("preparing");
    const signup = cloudSignup(f.rpc, { enabled: () => true, hermes: f.hermes });
    await Promise.all([signup.ensure(owner, "agent"), signup.ensure(owner, "agent")]);
    expect(f.hermes).toHaveBeenCalledTimes(1);
  });
  it("hires bind identity first, retry capacity on roster reads and never enter mobile enrollment", async () => {
    const f = fixture();
    const plain = vi.fn(async () => ({ principal: "agent", status: "active" }));
    f.hermes.mockImplementationOnce(async () => { expect(plain).toHaveBeenCalled(); return "capacity"; });
    const create = cloudAgentCreate(f.rpc, f.lifecycle, { enabled: () => true, hermes: f.hermes });
    expect((await create.create(owner, { requestId: "request", displayName: "Agent" }, plain)).cloud_placement).toBe("capacity");
    f.hermes.mockResolvedValue("preparing");
    expect(await create.carryForward(owner, [{ principal: "agent", status: "active", answering: "cloud", is_default: false }])).toBe(true);
    f.hermes.mockResolvedValue("cloud");
    expect((await create.create(owner, { requestId: "request", displayName: "Agent" }, plain)).cloud_placement).toBe("placed");
    expect(f.lifecycle.operation).not.toHaveBeenCalled();
  });
  it("concurrent hire retries rely on the native placement lease and never enroll", async () => {
    const f = fixture(); f.hermes.mockResolvedValue("preparing");
    const create = cloudAgentCreate(f.rpc, f.lifecycle, { enabled: () => true, hermes: f.hermes });
    const input = { requestId: "same-request", displayName: "Agent" };
    const results = await Promise.all([1, 2].map(() => create.create(owner, input, async () => ({ principal: "same-agent" }))));
    expect(results.map(result => result.cloud_placement)).toEqual(["pending_trust", "pending_trust"]);
    expect(f.lifecycle.operation).not.toHaveBeenCalled();
  });
  it("an existing account without a lifecycle request reports no pending placement", async () => {
    const f = fixture(); f.hermes.mockResolvedValue("existing_account");
    const create = cloudAgentCreate(f.rpc, f.lifecycle, { enabled: () => true, hermes: f.hermes });
    expect((await create.create(owner, { requestId: "request", displayName: "Agent" }, async () => ({ principal: "agent" }))).cloud_placement).toBeUndefined();
    expect(f.lifecycle.operation).not.toHaveBeenCalled();
  });
});

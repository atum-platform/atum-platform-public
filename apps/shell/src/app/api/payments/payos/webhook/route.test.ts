// @vitest-environment node
import { beforeEach, expect, it, vi } from "vitest";
const state = vi.hoisted(() => ({
  rpc: vi.fn(),
  verify: vi.fn(),
  reconcile: vi.fn(),
}));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({ rpc: state.rpc }) }),
}));
vi.mock("@/lib/proton-payos", () => ({
  protonPayOS: () => ({}),
  verifyProtonWebhook: state.verify,
  reconcileProtonOrder: state.reconcile,
}));
import { POST } from "./route";
const request = () =>
  new Request("https://atum.test/api/payments/payos/webhook", {
    method: "POST",
    body: "{}",
  });
beforeEach(() => {
  state.rpc.mockReset();
  state.verify.mockReset();
  state.reconcile.mockReset();
});
it("rejects invalid signatures before looking up or crediting orders", async () => {
  state.verify.mockRejectedValue(new Error("invalid signature"));
  expect((await POST(request())).status).toBe(400);
  expect(state.rpc).not.toHaveBeenCalled();
  expect(state.reconcile).not.toHaveBeenCalled();
});
it("acknowledges an unknown order code without crediting anything or reaching the retired desktop checkout", async () => {
  state.verify.mockResolvedValue(123);
  state.rpc.mockResolvedValue({ data: null, error: null });
  const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
  const response = await POST(request());
  expect(warn).toHaveBeenCalledWith("atum_payos_unknown_order_code", { order_code: 123 });
  warn.mockRestore();
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual({ received: true });
  expect(state.reconcile).not.toHaveBeenCalled();
  expect(state.rpc.mock.calls.map((call: any[]) => call[0])).toEqual([
    "matrix_proton_topup_for_provider",
  ]);
});
it("answers 503 when the native order lookup fails so PayOS retries", async () => {
  state.verify.mockResolvedValue(123);
  state.rpc.mockResolvedValue({ data: null, error: { message: "offline" } });
  expect((await POST(request())).status).toBe(503);
  expect(state.reconcile).not.toHaveBeenCalled();
});
it("retries an unresolved known payment and acknowledges only verified settlement", async () => {
  state.verify.mockResolvedValue(9000000000);
  state.rpc.mockResolvedValue({ data: { id: "owned" }, error: null });
  state.reconcile.mockResolvedValue({ reconciliation_pending: true });
  expect((await POST(request())).status).toBe(503);
  state.reconcile.mockResolvedValue({ reconciliation_pending: false });
  expect((await POST(request())).status).toBe(200);
});

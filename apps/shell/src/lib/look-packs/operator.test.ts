import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("./repository", () => ({
  readPendingLookPackReviews: vi.fn(), reviewLookPack: vi.fn(), withdrawLookPack: vi.fn(),
}));

import { readPendingLookPackReviews, reviewLookPack, withdrawLookPack } from "./repository";
import { applyLookPackReview, applyLookPackWithdraw, listLookPackReviews } from "./operator";

const admin = "11111111-1111-4111-8111-111111111111";
const pack = "18f735cb-b7d1-4d55-9a27-350522573426";
const dependencies = (userId: string | null = admin) => ({
  auth: { auth: { getUser: async () => ({ data: { user: userId ? { id: userId } : null } }) } },
  service: {} as never,
  adminIds: admin,
});
const mutationRequest = (path: "review" | "withdraw", body: unknown) => new Request(`https://atum.invalid/api/admin/look-packs/${path}`, {
  method: "POST", headers: { "content-type": "application/json", origin: "https://atum.invalid" }, body: JSON.stringify(body),
});

describe("Look Pack operator actions", () => {
  beforeEach(() => vi.clearAllMocks());

  it("hides the review queue from non-operators", async () => {
    const response = await listLookPackReviews(dependencies("22222222-2222-4222-8222-222222222222"));
    expect(response.status).toBe(404);
    expect(readPendingLookPackReviews).not.toHaveBeenCalled();
  });

  it("lists the bounded pending review queue", async () => {
    vi.mocked(readPendingLookPackReviews).mockResolvedValue([{ pack_id: pack, version: 2 }]);
    const response = await listLookPackReviews(dependencies());
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ reviews: [{ pack_id: pack, version: 2 }] });
  });

  it("approves imagery with the authenticated admin as durable actor", async () => {
    vi.mocked(reviewLookPack).mockResolvedValue({ state: "published", pack_id: pack, version: 2 });
    const response = await applyLookPackReview(new Request("https://atum.invalid/api/admin/look-packs/review", {
      method: "POST", headers: { "content-type": "application/json", origin: "https://atum.invalid" },
      body: JSON.stringify({ pack_id: pack, version: 2, decision: "approve" }),
    }), dependencies());
    expect(response.status).toBe(200);
    expect(reviewLookPack).toHaveBeenCalledWith({}, `admin:${admin}`, {
      packId: pack, version: 2, decision: "approve",
    });
  });

  it("requires the closed rejection vocabulary", async () => {
    const response = await applyLookPackReview(new Request("https://atum.invalid/api/admin/look-packs/review", {
      method: "POST", headers: { "content-type": "application/json", origin: "https://atum.invalid" },
      body: JSON.stringify({ pack_id: pack, version: 2, decision: "reject", reason: "because" }),
    }), dependencies());
    expect(response.status).toBe(400);
    expect(reviewLookPack).not.toHaveBeenCalled();
  });

  it("withdraws the descriptor without a deletion action", async () => {
    vi.mocked(withdrawLookPack).mockResolvedValue({ state: "withdrawn", pack_id: pack });
    const response = await applyLookPackWithdraw(new Request("https://atum.invalid/api/admin/look-packs/withdraw", {
      method: "POST", headers: { "content-type": "application/json", origin: "https://atum.invalid" }, body: JSON.stringify({ pack_id: pack }),
    }), dependencies());
    expect(response.status).toBe(200);
    expect(withdrawLookPack).toHaveBeenCalledWith({}, `admin:${admin}`, pack);
  });

  it.each([
    ["review", reviewLookPack, () => applyLookPackReview(mutationRequest("review", {
      pack_id: pack, version: 2, decision: "approve",
    }), dependencies())],
    ["withdraw", withdrawLookPack, () => applyLookPackWithdraw(mutationRequest("withdraw", { pack_id: pack }), dependencies())],
  ] as const)("maps a missing %s target to 404", async (_kind, operation, run) => {
    vi.mocked(operation).mockRejectedValue(Object.assign(new Error("look_pack_not_found"), { code: "P0002" }));
    const response = await run();
    expect(response.status).toBe(404);
    expect(await response.json()).toEqual({ error: "not_found" });
  });

  it.each([
    [reviewLookPack, "review_failed", () => applyLookPackReview(mutationRequest("review", {
      pack_id: pack, version: 2, decision: "approve",
    }), dependencies())],
    [withdrawLookPack, "withdraw_failed", () => applyLookPackWithdraw(mutationRequest("withdraw", { pack_id: pack }), dependencies())],
  ] as const)("keeps a real database conflict at 409", async (operation, refusal, run) => {
    vi.mocked(operation).mockRejectedValue(Object.assign(new Error("conflict"), { code: "PT409" }));
    const response = await run();
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: refusal });
  });

  it("does not misreport an operator database outage as a conflict", async () => {
    vi.mocked(reviewLookPack).mockRejectedValue(Object.assign(new Error("down"), { code: "XX000" }));
    const response = await applyLookPackReview(mutationRequest("review", {
      pack_id: pack, version: 2, decision: "approve",
    }), dependencies());
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
  });
});

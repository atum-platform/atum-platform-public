import { assistantPaidContent } from "../paid-content";
import { GET } from "../../../api/atum-store/paid-content/route";
import { signStoreAssertion } from "../service-assertion";
import { AtumStoreService } from "../service";
const principal = "10000000-0000-4000-8000-000000000001",
  assistantId = "10000000-0000-4000-8000-000000000002";
const key = "paid-content-test-key-000000000000";
const path = "/atum-store/paid-content";
function response() {
  const res: any = { statusCode: 200, payload: undefined };
  res.status = (n: number) => {
    res.statusCode = n;
    return res;
  };
  res.json = (v: unknown) => {
    res.payload = v;
    return res;
  };
  return res;
}
describe("paid content internal read", () => {
  it("returns an explicit boolean and binds both principals in the query", async () => {
    for (const value of [true, false]) {
      const query = jest.fn(async (_sql: string, _args: string[]) => ({
        rows: [{ has_paid_content: value }],
      }));
      expect(
        await assistantPaidContent({ query } as any, principal, assistantId),
      ).toBe(value);
      expect(query.mock.calls[0][1]).toEqual([principal, assistantId]);
    }
  });
  it("never mistakes a database error or malformed result for an unentitled assistant", async () => {
    await expect(
      assistantPaidContent(
        {
          query: async () => {
            throw new Error("unavailable");
          },
        } as any,
        principal,
        assistantId,
      ),
    ).rejects.toThrow();
    for (const rows of [
      [],
      [{ has_paid_content: null }],
      [{ has_paid_content: "false" }],
    ])
      await expect(
        assistantPaidContent(
          { query: async () => ({ rows }) } as any,
          principal,
          assistantId,
        ),
      ).rejects.toThrow("store_paid_content_unavailable");
  });
  it("accepts only a signed assistant-scoped read and returns no entitlement/body/identity data", async () => {
    const old = process.env.ATUM_STORE_SERVICE_KEY;
    process.env.ATUM_STORE_SERVICE_KEY = key;
    try {
      const query = jest.fn(async () => ({
        rows: [{ has_paid_content: true }],
      }));
      const service = new AtumStoreService({}, { repo: { pool: { query } } });
      const identity = {
        principal,
        assistantId,
        method: "GET",
        path,
        body: "",
      };
      for (const change of [
        {},
        { headers: { authorization: "Bearer secret" } },
        { query: { principal } },
        { assistantId: null },
        { body: "{}" },
        { token: "bad" },
      ]) {
        const opts: any = change;
        const headers = {
          "x-atum-store-assertion":
            opts.token ??
            signStoreAssertion(
              {
                ...identity,
                ...(opts.assistantId === null ? { assistantId: null } : {}),
              },
              key,
            ),
          ...opts.headers,
        };
        const res = response();
        await GET(
          {
            method: "GET",
            path,
            rawBody: opts.body ?? "",
            headers,
            query: opts.query ?? {},
            scope: { resolve: () => service },
          } as any,
          res,
        );
        if (Object.keys(change).length === 0) {
          expect(res.payload).toEqual({ hasPaidContent: true });
          expect(res.statusCode).toBe(200);
        } else expect(res.statusCode).toBeGreaterThanOrEqual(400);
      }
      expect(query).toHaveBeenCalledTimes(1);
    } finally {
      if (old === undefined) delete process.env.ATUM_STORE_SERVICE_KEY;
      else process.env.ATUM_STORE_SERVICE_KEY = old;
    }
  });
});

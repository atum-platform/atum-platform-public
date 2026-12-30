import { createHmac } from "node:crypto";
import { SignedGatewayReadiness } from "../gateway-readiness";

const key = "x".repeat(32);
let now = 1_731_000_000_000;

const statement = (mode: "on" | "off", at = Math.floor(now / 1_000), signature = true) => {
  const body = { mode, at };
  const signed = createHmac("sha256", key)
    .update(`atum.store-ready/1\0${JSON.stringify(body)}`, "utf8")
    .digest("hex");
  return { body, signature: signature ? signed : "0".repeat(64) };
};

const response = (value: unknown, status = 200, type = "application/json") => ({
  ok: status >= 200 && status < 300,
  headers: new Headers({ "content-type": type }),
  json: async () => value,
});

describe("signed Gateway Store readiness", () => {
  beforeEach(() => { now = 1_731_000_000_000; });

  it("accepts the Gateway's fixed Python byte vector", async () => {
    const gatewayNow = 1_735_689_600;
    const readiness = new SignedGatewayReadiness({
      url: "https://gateway.example/store/ready", key, now: () => gatewayNow * 1_000,
      fetch: async () => response({
        body: { mode: "on", at: gatewayNow },
        // Produced by atum_gateway.store.readiness_statement(), not by this verifier.
        signature: "ffa3f310d4f393e95b74acdef170b7db2034f52400d44b99b1972cf2afd72297",
      }) as any,
    });
    expect(await readiness.ready()).toBe(true);
  });

  it("accepts only an exact signed fresh on statement and caches it for sixty seconds", async () => {
    let calls = 0;
    const readiness = new SignedGatewayReadiness({
      url: "https://gateway.example/store/ready", key, now: () => now,
      fetch: async (url, init) => {
        calls++;
        expect(url).toBe("https://gateway.example/store/ready");
        expect(init?.redirect).toBe("error");
        return response(statement("on")) as any;
      },
    });
    expect(await readiness.ready()).toBe(true);
    now += 59_999;
    expect(await readiness.ready()).toBe(true);
    expect(calls).toBe(1);
    now += 1;
    expect(await readiness.ready()).toBe(true);
    expect(calls).toBe(2);
  });

  it("fails closed for an off, unsigned, malformed, or stale statement", async () => {
    const values = [
      statement("off"),
      statement("on", Math.floor(now / 1_000), false),
      { body: { at: Math.floor(now / 1_000), mode: "on" }, signature: "0".repeat(64) },
      statement("on", Math.floor(now / 1_000) - 120),
    ];
    for (const value of values) {
      const readiness = new SignedGatewayReadiness({
        url: "https://gateway.example/store/ready", key, now: () => now,
        fetch: async () => response(value) as any,
      });
      expect(await readiness.ready()).toBe(false);
    }
  });

  it("never uses an on cache entry beyond the signed expiry and treats transport failure as unavailable", async () => {
    let calls = 0;
    const readiness = new SignedGatewayReadiness({
      url: "https://gateway.example/store/ready", key, now: () => now,
      fetch: async () => {
        calls++;
        if (calls === 1) return response(statement("on", Math.floor(now / 1_000) - 61)) as any;
        throw new Error("offline");
      },
    });
    expect(await readiness.ready()).toBe(true);
    now += 58_000;
    expect(await readiness.ready()).toBe(true);
    now += 1_000;
    expect(await readiness.ready()).toBe(false);
    expect(calls).toBe(2);
  });

  it("does not attempt a request without the exact HTTPS readiness endpoint and service key", async () => {
    const fetch = jest.fn();
    expect(await new SignedGatewayReadiness({ url: "http://gateway.example/store/ready", key, fetch }).ready()).toBe(false);
    expect(await new SignedGatewayReadiness({ url: "https://gateway.example/store/ready?x=1", key, fetch }).ready()).toBe(false);
    expect(await new SignedGatewayReadiness({ url: "https://gateway.example/store/ready", key: "short", fetch }).ready()).toBe(false);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("refuses a signed statement that expires while its response is arriving", async () => {
    const value = statement("on", Math.floor(now / 1_000) - 119);
    const readiness = new SignedGatewayReadiness({
      url: "https://gateway.example/store/ready", key, now: () => now,
      fetch: async () => {
        now += 2_000;
        return response(value) as any;
      },
    });
    expect(await readiness.ready()).toBe(false);
  });

  it("times out a shared probe and ignores its late result after recovery", async () => {
    jest.useFakeTimers();
    try {
      let release!: (response: any) => void;
      const fetch = jest.fn()
        .mockImplementationOnce(() => new Promise((resolve) => { release = resolve; }))
        .mockResolvedValueOnce(response(statement("off")));
      const readiness = new SignedGatewayReadiness({
        url: "https://gateway.example/store/ready", key, now: () => now, fetch,
      });
      const burst = Promise.all([readiness.ready(), readiness.ready()]);
      await jest.advanceTimersByTimeAsync(5_000);
      expect(await burst).toEqual([false, false]);
      expect(fetch.mock.calls[0][1].signal.aborted).toBe(true);
      expect(await readiness.ready()).toBe(false);
      release(response(statement("on")));
      await jest.advanceTimersByTimeAsync(0);
      expect(await readiness.ready()).toBe(false);
      expect(fetch).toHaveBeenCalledTimes(2);
    } finally {
      jest.useRealTimers();
    }
  });

  it("singleflights concurrent cold-cache probes into one HTTP request and recovers cleanly after failure", async () => {
    let calls = 0;
    let release!: () => void;
    let mode: "fail" | "ok" = "fail";
    const readiness = new SignedGatewayReadiness({
      url: "https://gateway.example/store/ready",
      key,
      now: () => now,
      fetch: async () => {
        calls++;
        await new Promise<void>((resolve) => { release = resolve; });
        if (mode === "fail") throw new Error("transient gateway outage");
        return response(statement("on")) as any;
      },
    });

    // 8 concurrent callers during an outage share 1 HTTP attempt and all see false.
    const failedBurst = Promise.all(Array.from({ length: 8 }, () => readiness.ready()));
    expect(calls).toBe(1);
    release();
    expect(await failedBurst).toEqual(Array(8).fill(false));

    // Failed probe is not cached and inFlight was cleared in finally: next concurrent burst recovers with 1 HTTP call.
    mode = "ok";
    const recoveredBurst = Promise.all(Array.from({ length: 8 }, () => readiness.ready()));
    expect(calls).toBe(2);
    release();
    expect(await recoveredBurst).toEqual(Array(8).fill(true));
    expect(calls).toBe(2);

    // Subsequent call within cache window hits cache with 0 extra HTTP calls.
    expect(await readiness.ready()).toBe(true);
    expect(calls).toBe(2);
  });
});

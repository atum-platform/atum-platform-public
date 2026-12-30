import { describe, expect, it } from "vitest";

import { CLOUD_AGENT_HOME_ROUTES, cloudAgentHomeRoute } from "../cloud-controller-agent-home.ts";

const executor = "11111111-1111-4111-8111-111111111111";
const move = "22222222-2222-4222-8222-222222222222";

describe("cloud agent-home controller route table", () => {
  it("serves exactly the S2 method/path table", () => {
    expect(CLOUD_AGENT_HOME_ROUTES).toEqual([
      ["POST", "executors/:executor/home/moves/feed", "feed"],
      ["POST", "executors/:executor/home/drain", "drain"],
      ["POST", "executors/:executor/home/checkpoints", "checkpoint"],
      ["POST", "executors/:executor/home/exports", "export"],
      ["POST", "executors/:executor/home/conversions", "conversion"],
      ["POST", "executors/:executor/home/imports", "import"],
      ["POST", "executors/:executor/home/import-receipts", "import-receipt"],
      ["GET", "executors/:executor/home/import-receipts/:moveId", "import-receipt-read"],
      ["POST", "executors/:executor/home/commit", "commit"],
      ["POST", "executors/:executor/home/abort", "abort"],
      ["POST", "executors/:executor/home/readiness", "readiness"],
      ["POST", "executors/:executor/home/features", "features"],
      ["POST", "executors/:executor/home/key", "key"],
      ["POST", "executors/:executor/home/archive/begin", "archive-begin"],
      ["POST", "executors/:executor/home/archive/finalize", "archive-finalize"],
      ["POST", "executors/:executor/home/archive/download", "archive-download"],
    ]);
    for (const [method, template, action] of CLOUD_AGENT_HOME_ROUTES) {
      const path = template.replace(":executor", executor).replace(":moveId", move).split("/");
      expect(cloudAgentHomeRoute(path, method)).toMatchObject({ action, executor });
    }
  });

  it("does not admit aliases, wrong methods, or malformed IDs through the route matcher", () => {
    expect(cloudAgentHomeRoute(["executors", executor, "home", "exports"], "GET")).toBeNull();
    expect(cloudAgentHomeRoute(["executors", executor, "home", "export"], "POST")).toBeNull();
    expect(cloudAgentHomeRoute(["executors", "bad", "home", "moves", "feed"], "POST")).toBeNull();
    expect(cloudAgentHomeRoute(["executors", executor, "home", "import-receipts", "bad"], "GET")).toBeNull();
  });
});

import { describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";
import { CHAT_MEMORY_ENDPOINT, ChatMemoryErrorResponseSchema } from "@atum/protocol";
import { bypassesBrowserSession, middleware, config as middlewareConfig } from "@/middleware";

vi.mock("server-only", () => ({}));

describe("REQ-AGENT-INCOGNITO-01 middleware & route wiring", () => {
  it("bypasses browser session for owner and host chat-memory endpoints while rejecting traversal", () => {
    const allowedPaths = [
      CHAT_MEMORY_ENDPOINT,
      "/api/matrix/v1/cloud/host/chat-memory/check",
      "/api/matrix/v1/cloud/host/chat-memory/list",
      "/api/matrix/v1/cloud/host/chat-memory/effect/open",
      "/api/matrix/v1/cloud/host/chat-memory/effect/close",
      "/api/matrix/v1/cloud/host/chat-memory/capability/observe",
    ];

    for (const path of allowedPaths) {
      expect(bypassesBrowserSession(path), `${path} must bypass browser session`).toBe(true);
    }

    const blockedTraversals = [
      "/api/matrix/v1/chat-memory/../secret",
      "/api/matrix/v1/chat-memory/%2e%2e/secret",
      "/api/matrix/v1/cloud/host/chat-memory/..\\escape",
    ];
    for (const path of blockedTraversals) {
      expect(bypassesBrowserSession(path), `${path} traversal must NOT bypass`).toBe(false);
    }

    // Middleware matcher excludes api/matrix/ so machine/MAS routes reach route-owned auth directly
    expect(middlewareConfig.matcher[0]).toContain("api/matrix/");
  });

  it("middleware passes chat-memory requests through without redirecting to /login", async () => {
    for (const path of [
      CHAT_MEMORY_ENDPOINT,
      "/api/matrix/v1/cloud/host/chat-memory/check",
    ]) {
      const req = new NextRequest(`https://api.atumplatform.com${path}`, { method: "POST" });
      const res = await middleware(req);
      expect(res.status).toBe(200);
      expect(res.headers.get("location")).toBeNull();
    }
  });

  it("Next.js owner route defaults safely OFF (503 unavailable) and host route fails closed when unconfigured", async () => {
    const prevEnabled = process.env.ATUM_CHAT_MEMORY_ENABLED;
    delete process.env.ATUM_CHAT_MEMORY_ENABLED;
    try {
      const { matrixV1RouteModule } = await import("@/lib/matrix-v1-test-helper");
      const ownerRoute = matrixV1RouteModule("chat-memory");
      const getRes = await ownerRoute.GET!(new Request(`https://api.atumplatform.com${CHAT_MEMORY_ENDPOINT}`));
      expect(getRes.status).toBe(503);
      expect(getRes.headers.get("cache-control")).toBe("no-store");
      const getJson = await getRes.json();
      expect(ChatMemoryErrorResponseSchema.safeParse(getJson).success).toBe(true);
      expect(getJson).toEqual({ error: "unavailable" });

      const putRes = await ownerRoute.PUT!(
        new Request(`https://api.atumplatform.com${CHAT_MEMORY_ENDPOINT}`, {
          method: "PUT",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({}),
        }),
      );
      expect(putRes.status).toBe(503);
      expect(await putRes.json()).toEqual({ error: "unavailable" });

      const hostRoute = matrixV1RouteModule("cloud/host/chat-memory/[...action]");
      const hostRes = await hostRoute.POST!(
        new Request("https://api.atumplatform.com/api/matrix/v1/cloud/host/chat-memory/check", {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({}),
        }),
        { params: Promise.resolve({ action: ["check"] }) },
      );
      expect([400, 401, 403, 409, 503]).toContain(hostRes.status);
    } finally {
      if (prevEnabled !== undefined) process.env.ATUM_CHAT_MEMORY_ENABLED = prevEnabled;
    }
  });
});

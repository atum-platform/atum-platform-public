// @vitest-environment node
import { createServer, type RequestListener, type Server } from "node:http";
import { afterEach, describe, expect, it, vi } from "vitest";

const dnsState = vi.hoisted(() => ({ hang: false }));

vi.mock("server-only", () => ({}));
vi.mock("node:dns/promises", async (importOriginal) => {
  const actual = await importOriginal<typeof import("node:dns/promises")>();
  return {
    ...actual,
    lookup: (hostname: string, options: { all: true; verbatim: true }) => dnsState.hang
      ? new Promise<never>(() => {})
      : actual.lookup(hostname, options),
  };
});
import { isAllowedProviderBaseUrl, providerEndpoint, providerFetch } from "../provider-http";

const servers: Server[] = [];

async function serverFor(handler: RequestListener) {
  const server = createServer(handler);
  servers.push(server);
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("test_server_address_missing");
  return `http://127.0.0.1:${address.port}`;
}

afterEach(async () => {
  await Promise.all(servers.splice(0).map((server) => new Promise<void>((resolve) => {
    server.closeAllConnections();
    server.close(() => resolve());
  })));
});

describe("provider HTTP transport", () => {
  it("permits only HTTPS bases in production and explicit development loopback HTTP", () => {
    expect(isAllowedProviderBaseUrl(new URL("https://provider.example/api"), { NODE_ENV: "production" })).toBe(true);
    expect(isAllowedProviderBaseUrl(new URL("http://127.0.0.1:4400"), { NODE_ENV: "production" })).toBe(false);
    expect(isAllowedProviderBaseUrl(new URL("http://localhost:4400"), { NODE_ENV: "test" })).toBe(true);
    expect(isAllowedProviderBaseUrl(new URL("http://[::ffff:127.0.0.1]:4400"), { NODE_ENV: "test" })).toBe(false);
    expect(isAllowedProviderBaseUrl(new URL("https://credential@provider.example"), { NODE_ENV: "test" })).toBe(false);
    expect(isAllowedProviderBaseUrl(new URL("https://provider.example?token=secret"), { NODE_ENV: "test" })).toBe(false);
  });

  it("builds an endpoint below a clean base URL", () => {
    expect(providerEndpoint("http://127.0.0.1:4400/runtime/", "/api/atum/actions/execute").toString())
      .toBe("http://127.0.0.1:4400/runtime/api/atum/actions/execute");
    expect(() => providerEndpoint("http://127.0.0.1:4400?token=secret", "/api")).toThrow("provider_endpoint_denied");
  });

  it("returns a streamable response from a pinned loopback connection", async () => {
    let completed = false;
    const base = await serverFor((_request, response) => {
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write("data: first\\n\\n");
      setTimeout(() => {
        completed = true;
        response.end("data: second\\n\\n");
      }, 25);
    });

    const response = await providerFetch(`${base}/stream`);
    expect(response.headers.get("content-type")).toContain("text/event-stream");
    expect(completed).toBe(false);
    const reader = response.body?.getReader();
    expect(reader).toBeDefined();
    const first = await reader!.read();
    expect(new TextDecoder().decode(first.value)).toContain("data: first");
    await reader!.cancel();
  });

  it("rejects redirects instead of following a new destination", async () => {
    const base = await serverFor((_request, response) => {
      response.writeHead(302, { location: "http://127.0.0.1:9/internal" });
      response.end();
    });
    await expect(providerFetch(`${base}/redirect`)).rejects.toThrow("provider_redirect_denied");
  });

  it("returns null bodies for status codes and methods that prohibit bodies", async () => {
    const base = await serverFor((request, response) => {
      if (request.url === "/head") response.writeHead(200, { "content-type": "text/plain" });
      else response.writeHead(204, { "content-type": "text/plain" });
      response.end("must not be exposed as a Response body");
    });
    const noContent = await providerFetch(`${base}/empty`);
    const head = await providerFetch(`${base}/head`, { method: "HEAD" });
    expect(noContent.body).toBeNull();
    expect(await noContent.text()).toBe("");
    expect(head.body).toBeNull();
    expect(await head.text()).toBe("");
  });

  it("honors caller cancellation before a provider responds", async () => {
    const base = await serverFor(() => {
      // Keep the connection open until the caller cancels it.
    });
    const controller = new AbortController();
    const pending = providerFetch(`${base}/slow`, { signal: controller.signal });
    setTimeout(() => controller.abort(), 15);
    await expect(pending).rejects.toBeDefined();
  });

  it("honors caller cancellation while DNS resolution is pending", async () => {
    dnsState.hang = true;
    const controller = new AbortController();
    const pending = providerFetch("https://dns-pending.test/provider", { signal: controller.signal });
    setTimeout(() => controller.abort(), 15);
    try {
      await expect(pending).rejects.toBeDefined();
    } finally {
      dnsState.hang = false;
    }
  });

  it("rejects private and IPv4-mapped IPv6 destinations", async () => {
    const environment = process.env as Record<string, string | undefined>;
    const previous = environment.NODE_ENV;
    environment.NODE_ENV = "production";
    try {
      await expect(providerFetch("https://127.0.0.1:1/private")).rejects.toThrow("provider_endpoint_denied");
    } finally {
      if (previous === undefined) delete environment.NODE_ENV;
      else environment.NODE_ENV = previous;
    }
    await expect(providerFetch("http://[::ffff:127.0.0.1]:1/private")).rejects.toThrow("provider_endpoint_denied");
    await expect(providerFetch("https://[::ffff:8.8.8.8]:1/private")).rejects.toThrow("provider_endpoint_denied");
  });
});

// @vitest-environment node
import { createHash } from "node:crypto";
import { key, cert } from "../__tests__/fixtures/test-tls";
import { createServer, type Server } from "node:https";
import type { AddressInfo } from "node:net";
import type { TLSSocket } from "node:tls";
import { afterEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

const { GuardedFetchError, fetchDomainProofDigest, guardedGet, guardedTarget } = await import("./guarded-fetch");

const SUBMISSION = "5d0c1f0e-7a3b-4c2d-9e1f-0a1b2c3d4e5f";
const TOKEN = "Zm9vYmFyYmF6cXV4cXV1eGNvcmdlZ3JhdWx0Z2FycAA";

type Handler = Parameters<typeof createServer>[1];
const servers: Server[] = [];
async function serve(handler: Handler) {
  const server = createServer({ key, cert }, handler);
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { port: (server.address() as AddressInfo).port, origin: `https://moon.example:${(server.address() as AddressInfo).port}` };
}
afterEach(async () => {
  for (const server of servers.splice(0)) {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
});

/** Loopback stands in for a public address; the real policy is exercised separately below. */
const loopbackIsPublic = { isAllowedAddress: (address: string) => address === "127.0.0.1", ca: cert };
const pinnedLookup = (address = "127.0.0.1") => vi.fn(async () => [{ address, family: 4 }]);
const reason = async (promise: Promise<unknown>) => {
  try { await promise; } catch (error) { return error instanceof GuardedFetchError ? error.reason : `other:${String(error)}`; }
  return "resolved";
};

describe("guarded fetch for domain proof (§2.13)", () => {
  it("connects to the resolved address with the hostname as SNI and Host, verifying the certificate", async () => {
    let host = "";
    let sni = "";
    let path = "";
    const { origin, port } = await serve((request, response) => {
      host = request.headers.host ?? "";
      sni = (request.socket as TLSSocket & { servername?: string }).servername ?? "";
      path = request.url ?? "";
      response.end(TOKEN);
    });
    const lookupImpl = pinnedLookup();
    const proof = await fetchDomainProofDigest(origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl });
    expect(proof).toEqual({ digest: createHash("sha256").update(TOKEN).digest("hex"), failure: null });
    expect(host).toBe(`moon.example:${port}`);
    expect(sni).toBe("moon.example");
    expect(path).toBe(`/.well-known/atum-app-verification/${SUBMISSION}`);
    expect(lookupImpl).toHaveBeenCalledOnce();
    expect(lookupImpl).toHaveBeenCalledWith("moon.example");
  });

  it("resolves once: a name that answers public and then private cannot move the connection (rebinding)", async () => {
    const { origin } = await serve((_request, response) => response.end(TOKEN));
    const answers = ["127.0.0.1", "10.0.0.7"];
    const lookupImpl = vi.fn(async () => [{ address: answers.shift()!, family: 4 }]);
    const proof = await fetchDomainProofDigest(origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl });
    expect(proof.failure).toBeNull();
    expect(lookupImpl).toHaveBeenCalledOnce();
    // The second answer is never consulted; had it been first, the request is refused.
    const second = vi.fn(async () => [{ address: "10.0.0.7", family: 4 }]);
    expect(await fetchDomainProofDigest(origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl: second }))
      .toEqual({ digest: null, failure: "address_denied" });
  });

  it.each([
    "127.0.0.1", "10.1.2.3", "172.16.0.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0",
    "::1", "fe80::1", "fd00::1", "::ffff:127.0.0.1", "::ffff:169.254.169.254", "2001:db8::1", "64:ff9b::a9fe:a9fe",
  ])("refuses a name that resolves to the non-public address %s", async (address) => {
    expect(await reason(guardedGet("https://proof.example", "/x", { lookupImpl: pinnedLookup(address) }))).toBe("address_denied");
  });

  it("refuses when any one of several answers is private, and when there is no answer", async () => {
    const mixed = vi.fn(async () => [{ address: "93.184.216.34", family: 4 }, { address: "10.0.0.1", family: 4 }]);
    expect(await reason(guardedGet("https://proof.example", "/x", { lookupImpl: mixed }))).toBe("address_denied");
    expect(await reason(guardedGet("https://proof.example", "/x", { lookupImpl: vi.fn(async () => []) }))).toBe("address_denied");
    expect(await reason(guardedGet("https://proof.example", "/x", {
      lookupImpl: vi.fn(async () => { throw new Error("ENOTFOUND"); }),
    }))).toBe("network");
  });

  it("fails any redirect, to a private address or to another public origin, without following it", async () => {
    let followed = 0;
    const target = await serve((_request, response) => { followed += 1; response.end(TOKEN); });
    for (const location of ["https://127.0.0.1/", "http://169.254.169.254/latest/meta-data", `${target.origin}/elsewhere`, "https://other.example/"]) {
      const { origin } = await serve((_request, response) => { response.writeHead(302, { location }); response.end(); });
      expect(await fetchDomainProofDigest(origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl: pinnedLookup() }))
        .toEqual({ digest: null, failure: "redirect" });
    }
    const { origin } = await serve((_request, response) => { response.writeHead(301, { location: "/again" }); response.end(); });
    expect(await reason(guardedGet(origin, "/health", { ...loopbackIsPublic, lookupImpl: pinnedLookup() }))).toBe("redirect");
    expect(followed).toBe(0);
  });

  it("enforces one deadline over a slow drip", async () => {
    const { origin } = await serve((_request, response) => {
      response.writeHead(200);
      const drip = setInterval(() => response.write("A"), 40);
      response.once("close", () => clearInterval(drip));
    });
    const started = Date.now();
    expect(await fetchDomainProofDigest(origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl: pinnedLookup(), timeoutMilliseconds: 300 }))
      .toEqual({ digest: null, failure: "timeout" });
    expect(Date.now() - started).toBeLessThan(2_000);
  });

  it("cuts an oversized body at 64 KiB and accepts only a 1..256-byte proof body", async () => {
    const streamed = await serve((_request, response) => {
      response.writeHead(200);
      response.end(Buffer.alloc(70 * 1024, 65));
    });
    expect(await fetchDomainProofDigest(streamed.origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl: pinnedLookup() }))
      .toEqual({ digest: null, failure: "too_large" });
    const declared = await serve((_request, response) => {
      response.writeHead(200, { "content-length": String(10 * 1024 * 1024) });
      response.write("A");
    });
    expect(await fetchDomainProofDigest(declared.origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl: pinnedLookup() }))
      .toEqual({ digest: null, failure: "too_large" });
    const long = await serve((_request, response) => response.end("A".repeat(257)));
    expect(await fetchDomainProofDigest(long.origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl: pinnedLookup() }))
      .toEqual({ digest: null, failure: "body" });
    const empty = await serve((_request, response) => response.end());
    expect(await fetchDomainProofDigest(empty.origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl: pinnedLookup() }))
      .toEqual({ digest: null, failure: "body" });
  });

  it("counts only a direct 200", async () => {
    const { origin } = await serve((_request, response) => { response.writeHead(404); response.end(TOKEN); });
    expect(await fetchDomainProofDigest(origin, SUBMISSION, { ...loopbackIsPublic, lookupImpl: pinnedLookup() }))
      .toEqual({ digest: null, failure: "status" });
  });

  it("keeps certificate and hostname verification on", async () => {
    const { port } = await serve((_request, response) => response.end(TOKEN));
    // No trusted CA: the self-signed fixture is refused.
    expect(await fetchDomainProofDigest(`https://moon.example:${port}`, SUBMISSION, {
      isAllowedAddress: (address) => address === "127.0.0.1", lookupImpl: pinnedLookup(),
    })).toEqual({ digest: null, failure: "network" });
    // A trusted certificate for a different name is refused.
    expect(await fetchDomainProofDigest(`https://other.example:${port}`, SUBMISSION, { ...loopbackIsPublic, lookupImpl: pinnedLookup() }))
      .toEqual({ digest: null, failure: "network" });
  });

  it("builds every target with new URL(path, origin) and refuses one that escapes the origin", () => {
    expect(guardedTarget("https://lotus.example", "/.well-known/x").href).toBe("https://lotus.example/.well-known/x");
    expect(guardedTarget("https://lotus.example", "/a/../../b").href).toBe("https://lotus.example/b");
    for (const [origin, path] of [
      ["https://lotus.example", "//evil.example/x"],
      ["https://lotus.example", "https://evil.example/x"],
      ["https://lotus.example", "http://lotus.example/x"],
      ["https://lotus.example", "https://user:pass@lotus.example/x"],
      ["http://lotus.example", "/x"],
      ["https://Lotus.example", "/x"],
      ["https://lotus.example/", "/x"],
      ["https://lotus.example:443", "/x"],
      ["not a url", "/x"],
    ]) {
      expect(() => guardedTarget(origin!, path!), `${origin} ${path}`).toThrow(GuardedFetchError);
    }
  });
});

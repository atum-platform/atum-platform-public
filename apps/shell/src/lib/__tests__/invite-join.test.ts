import { describe, expect, it, vi } from "vitest";

import { inviteLandingSource } from "../invite-landing-limit.ts";
import { readJoinToken, resolveJoin } from "../invite-join.ts";

const token = "Zk3_-".repeat(9).slice(0, 43);
const ok = (kind: unknown) => vi.fn(async () => new Response(JSON.stringify({ kind }), { status: 200 }));

describe("reading the join token", () => {
  it("takes the token from the fragment and leaves the address bar alone", () => {
    expect(readJoinToken({ hash: `#${token}`, pathname: "/j" })).toEqual({ token, rewriteTo: null });
  });
  it("lifts a legacy /j/<token> path and asks for the fragment form", () => {
    expect(readJoinToken({ hash: "", pathname: `/j/${token}` })).toEqual({ token, rewriteTo: `/j#${token}` });
    expect(readJoinToken({ hash: "", pathname: `/j/${token}/` }).rewriteTo).toBe(`/j#${token}`);
  });
  it("finds nothing in an empty, short, oversized or malformed value", () => {
    for (const hash of ["", "#", "#short", `#${"A".repeat(129)}`, `#${token}!`]) {
      expect(readJoinToken({ hash, pathname: "/j" }).token).toBeNull();
    }
    expect(readJoinToken({ hash: "", pathname: "/j/lookup" }).token).toBeNull();
    expect(readJoinToken({ hash: "", pathname: "/j" }).token).toBeNull();
  });
  it("prefers the fragment over the path", () => {
    const other = "B".repeat(43);
    expect(readJoinToken({ hash: `#${other}`, pathname: `/j/${token}` }).token).toBe(other);
  });
});

describe("resolving the join page state", () => {
  it("rewrites a legacy URL before the lookup, and sends the token only in the POST body", async () => {
    const calls: string[] = [];
    const fetchImpl = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      calls.push(`fetch:${String(input)}`);
      expect(String(input)).toBe("/j/lookup");
      expect(init?.method).toBe("POST");
      expect(JSON.parse(String(init?.body))).toEqual({ token });
      expect(init?.credentials).toBe("omit");
      expect(init?.referrerPolicy).toBe("no-referrer");
      return new Response(JSON.stringify({ kind: "email" }), { status: 200 });
    });
    const result = await resolveJoin({
      location: { hash: "", pathname: `/j/${token}` },
      replaceUrl: (url) => calls.push(`replace:${url}`), fetchImpl: fetchImpl as unknown as typeof fetch,
    });
    expect(calls).toEqual([`replace:/j#${token}`, "fetch:/j/lookup"]);
    expect(result).toEqual({ token, landing: "email" });
  });
  it("makes no request and shows the dead end when there is no usable token", async () => {
    const fetchImpl = ok("share");
    expect(await resolveJoin({ location: { hash: "", pathname: "/j" }, replaceUrl: () => {}, fetchImpl: fetchImpl as unknown as typeof fetch }))
      .toEqual({ token: null, landing: "unavailable" });
    expect(fetchImpl).not.toHaveBeenCalled();
  });
  it("shows the neutral page, never expiry, when the lookup fails, is limited or answers nonsense", async () => {
    const run = (fetchImpl: typeof fetch) => resolveJoin({ location: { hash: `#${token}`, pathname: "/j" }, replaceUrl: () => {}, fetchImpl });
    expect((await run(vi.fn(async () => new Response("{}", { status: 429 })) as unknown as typeof fetch)).landing).toBe("unknown");
    expect((await run(vi.fn(async () => { throw new Error("offline"); }) as unknown as typeof fetch)).landing).toBe("unknown");
    expect((await run(ok("expired") as unknown as typeof fetch)).landing).toBe("unknown");
    expect((await run(ok("share") as unknown as typeof fetch)).landing).toBe("share");
    expect((await run(ok("unavailable") as unknown as typeof fetch)).landing).toBe("unavailable");
  });
});

describe("public lookup rate-limit source", () => {
  const source = (headers: Record<string, string>, env: Record<string, string> = {}) =>
    inviteLandingSource(new Headers(headers), env);
  it("is stable per address, differs between addresses and never contains the address", () => {
    const a = source({ "x-real-ip": "203.0.113.7" });
    expect(a).toBe(source({ "x-real-ip": "203.0.113.7" }));
    expect(a).not.toBe(source({ "x-real-ip": "203.0.113.8" }));
    expect(a).not.toContain("203");
  });
  it("buckets IPv6 by /64 and handles an IPv4 literal", () => {
    expect(source({ "x-real-ip": "2001:db8:1:2:aaaa::1" })).toBe(source({ "x-real-ip": "2001:db8:1:2:bbbb::9" }));
    expect(source({ "x-real-ip": "2001:db8:1:2::1" })).not.toBe(source({ "x-real-ip": "2001:db8:1:3::1" }));
  });
  it("expands compressed zeros before taking the /64, so one network has one bucket however it is spelled", () => {
    // `::` inside the first four groups: the same /64 (2001:db8:0:0) in three spellings.
    const net = source({ "x-real-ip": "2001:db8::1" });
    expect(source({ "x-real-ip": "2001:db8:0:0:1::1" })).toBe(net);
    expect(source({ "x-real-ip": "2001:0db8:0000:0000:0000:0000:0000:0001" })).toBe(net);
    expect(source({ "x-real-ip": "2001:DB8::ABCD" })).toBe(net);
    expect(source({ "x-real-ip": "2001:db8:0:0:ffff:ffff:ffff:ffff" })).toBe(net);
    // Different /64s that a first-"::" split would conflate or separate wrongly.
    expect(source({ "x-real-ip": "2001:db8:0:1::1" })).not.toBe(net);
    expect(source({ "x-real-ip": "2001:db8:0:1::1" })).toBe(source({ "x-real-ip": "2001:db8:0:1:0:0:0:99" }));
    expect(source({ "x-real-ip": "2001:db8::" })).toBe(net);
    expect(source({ "x-real-ip": "1::" })).toBe(source({ "x-real-ip": "1:0:0:0:5:6:7:8" }));
    expect(source({ "x-real-ip": "1::" })).not.toBe(source({ "x-real-ip": "2::" }));
    expect(source({ "x-real-ip": "::1" })).toBe(source({ "x-real-ip": "0:0:0:0:0:0:0:1" }));
    expect(source({ "x-real-ip": "::1" })).not.toBe(source({}));
  });
  it("buckets an IPv4-mapped address with the IPv4 address it carries", () => {
    const v4 = source({ "x-real-ip": "203.0.113.7" });
    expect(source({ "x-real-ip": "::ffff:203.0.113.7" })).toBe(v4);
    expect(source({ "x-real-ip": "::FFFF:cb00:7107" })).toBe(v4);
    expect(source({ "x-real-ip": "0:0:0:0:0:ffff:203.0.113.7" })).toBe(v4);
    expect(source({ "x-real-ip": "::ffff:203.0.113.8" })).not.toBe(v4);
    // The IPv4 form is canonical decimal.
    expect(source({ "x-real-ip": "203.000.113.007" })).toBe(v4);
  });
  it("puts malformed addresses in the shared bucket", () => {
    const shared = source({});
    for (const bad of [
      ":::", "1::2::3", "12345::1", "2001:db8:1:2:3:4:5:6:7", "2001:db8:1:2:3:4:5", "2001:db8::1%eth0",
      "g::1", ":1:2:3:4:5:6:7", "1:2:3:4:5:6:7:", "1:2:3:4:5:6:7:8::", "::ffff:999.1.1.1", "::ffff:1.2.3",
      "999.1.1.1", "1.2.3", "1.2.3.4.5", "", ":", "::::", "2001:db8::/64", "[2001:db8::1]",
    ]) {
      expect(source({ "x-real-ip": bad }), JSON.stringify(bad)).toBe(shared);
    }
  });
  it("ignores x-forwarded-for and garbage: they share the one strict bucket", () => {
    const shared = source({});
    expect(source({ "x-forwarded-for": "203.0.113.7" })).toBe(shared);
    expect(source({ "x-real-ip": "not an ip" })).toBe(shared);
    expect(source({ "x-real-ip": "203.0.113.7" }, { ATUM_INVITE_LANDING_TRUSTED_PROXY_HEADER: "x-forwarded-for" }))
      .toBe(source({ "x-real-ip": "203.0.113.7" }));
  });
  it("honours a configured trusted header name", () => {
    expect(source({ "x-vercel-forwarded-for": "198.51.100.9" }, { ATUM_INVITE_LANDING_TRUSTED_PROXY_HEADER: "X-Vercel-Forwarded-For" }))
      .toBe(source({ "x-vercel-forwarded-for": "198.51.100.9" }, { ATUM_INVITE_LANDING_TRUSTED_PROXY_HEADER: "x-vercel-forwarded-for" }));
  });
});

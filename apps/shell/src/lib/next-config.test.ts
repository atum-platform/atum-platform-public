import assert from "node:assert/strict";
import test from "node:test";
import nextConfig, { resolveAtumDeploymentEnvironment } from "../../next.config.ts";

test("explicit public staging survives a stable Vercel production target", () => {
  assert.equal(resolveAtumDeploymentEnvironment({
    NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV: "staging",
    VERCEL_ENV: "production",
  }), "staging");
});

test("server-side Atum staging takes precedence when no public class is set", () => {
  assert.equal(resolveAtumDeploymentEnvironment({
    ATUM_ENVIRONMENT: "staging",
    VERCEL_ENV: "production",
  }), "staging");
});

test("Vercel remains the fallback deployment class", () => {
  assert.equal(resolveAtumDeploymentEnvironment({ VERCEL_ENV: "production" }), "production");
  assert.equal(resolveAtumDeploymentEnvironment({}), "development");
});

test("claim redemption document is private, non-cacheable, non-referring, and non-frameable", async () => {
  assert.equal(typeof nextConfig.headers, "function");
  const entries = await nextConfig.headers!();
  const claim = entries.find((entry) => entry.source === "/link/claim");
  assert.deepEqual(claim?.headers, [
    { key: "Cache-Control", value: "private, no-store" },
    { key: "Referrer-Policy", value: "no-referrer" },
    { key: "Content-Security-Policy", value: "frame-ancestors 'none'" },
    { key: "X-Frame-Options", value: "DENY" },
  ]);
});

test("invite handoff is non-referring, non-indexable, and first-party only (fragment page and legacy path)", async () => {
  assert.equal(typeof nextConfig.headers, "function");
  const entries = await nextConfig.headers!();
  for (const source of ["/j", "/j/:token"]) {
    const invite = entries.find((entry) => entry.source === source);
    assert.ok(invite, `${source} has security headers`);
    const headers = Object.fromEntries(invite.headers.map(({ key, value }) => [key, value]));
    assert.equal(headers["Cache-Control"], "private, no-store");
    assert.equal(headers["Referrer-Policy"], "no-referrer");
    assert.equal(headers["X-Robots-Tag"], "noindex, nofollow, noarchive");
    assert.match(headers["Content-Security-Policy"] ?? "", /default-src 'self'/u);
    // The page POSTs the bearer to its own origin and nowhere else.
    assert.match(headers["Content-Security-Policy"] ?? "", /connect-src 'self';/u);
    assert.doesNotMatch(headers["Content-Security-Policy"] ?? "", /https?:/u);
  }
});

test("Bot API rewrites expose method, compatible file, and tokenless capability routes in order", async () => {
  assert.equal(typeof nextConfig.rewrites, "function");
  assert.deepEqual(await nextConfig.rewrites!(), [
    { source: "/bot:token(atum_[^/]+)/:method", destination: "/api/bot-api/:token/:method" },
    { source: "/file/bot:token(atum_[^/]+)/:path*", destination: "/api/bot-api-file/:token/:path*" },
    { source: "/file/:path*", destination: "/api/bot-api-capability/:path*" },
  ]);
});


test("development request logger suppresses legacy bearer paths before emission", () => {
  const logging = nextConfig.logging;
  assert.ok(logging && logging.incomingRequests && typeof logging.incomingRequests === "object");
  const patterns = logging.incomingRequests.ignore ?? [];
  for (const path of ["/botatum_synthetic-marker/getMe", "/file/botatum_synthetic-marker/media/file",
    "/api/bot-api/synthetic-marker/getMe", "/api/bot-api-file/synthetic-marker/media/file"]) {
    assert.ok(patterns.some(pattern => pattern.test(path)));
  }
  assert.ok(!patterns.some(pattern => pattern.test("/api/health")));
});

import type { NextConfig } from "next";

export function resolveAtumDeploymentEnvironment(
  environment: Readonly<Record<string, string | undefined>>,
): string {
  return environment.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV
    || environment.ATUM_ENVIRONMENT
    || environment.VERCEL_ENV
    || "development";
}

const atumDeploymentEnvironment = resolveAtumDeploymentEnvironment(process.env);
const atumVercelProjectId = process.env.VERCEL_PROJECT_ID || "";

const nextConfig: NextConfig = {
  reactStrictMode: true,
  // Set only by deploy/shell/Dockerfile; Vercel builds leave it unset. The type check is
  // skipped there because it does not fit the production host's build memory ceiling and
  // already runs in CI (`pnpm --filter shell typecheck`).
  ...(process.env.ATUM_SHELL_SELF_HOSTED === "1"
    ? { output: "standalone" as const, typescript: { ignoreBuildErrors: true } }
    : {}),
  // Next's first request-console hop runs only in development. Never emit a legacy bearer URL.
  // Hosted ingress/access logs precede this config and need operator-side filtering.
  logging: {
    incomingRequests: { ignore: [/\/(?:api\/bot-api(?:-file)?\/|(?:file\/)?botatum_)/u] },
  },
  // Repository-owned agent instructions are maintained separately.
  agentRules: false,
  // Mirror only non-sensitive deployment coordinates so browser and server
  // enforce the same project-bound Supabase guard. A dedicated staging project
  // may intentionally use Vercel's stable `production` target.
  env: {
    NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV: atumDeploymentEnvironment,
    NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID: atumVercelProjectId,
  },
  // Playwright may run beside a developer-owned Next process. Giving the test
  // server its own dist directory avoids Next 16's single-directory dev lock.
  distDir: process.env.NEXT_DIST_DIR || ".next",
  async rewrites() {
    return [
      { source: "/bot:token(atum_[^/]+)/:method", destination: "/api/bot-api/:token/:method" },
      { source: "/file/bot:token(atum_[^/]+)/:path*", destination: "/api/bot-api-file/:token/:path*" },
      { source: "/file/:path*", destination: "/api/bot-api-capability/:path*" },
    ];
  },
  async headers() {
    return [
      {
        source: "/link/claim",
        headers: [
          { key: "Cache-Control", value: "private, no-store" },
          { key: "Referrer-Policy", value: "no-referrer" },
          { key: "Content-Security-Policy", value: "frame-ancestors 'none'" },
          { key: "X-Frame-Options", value: "DENY" },
        ],
      },
      ...["/j", "/j/:token"].map((source) => ({
        source,
        headers: [
          { key: "Cache-Control", value: "private, no-store" },
          { key: "Referrer-Policy", value: "no-referrer" },
          { key: "X-Robots-Tag", value: "noindex, nofollow, noarchive" },
          {
            // connect-src 'self': the page POSTs the bearer to /j/lookup (same origin), never anywhere else.
            key: "Content-Security-Policy",
            value: "default-src 'self'; base-uri 'none'; connect-src 'self'; frame-ancestors 'none'; form-action 'none'; img-src 'self' data:; object-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'",
          },
          { key: "X-Frame-Options", value: "DENY" },
        ],
      })),
    ];
  },
};

export default nextConfig;

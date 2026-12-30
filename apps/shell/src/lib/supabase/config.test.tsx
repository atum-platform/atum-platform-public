// Vitest's shell include pattern uses .test.tsx for component-adjacent tests.
import { afterEach, describe, expect, it } from "vitest";
import {
  ATUM_PRODUCTION_SUPABASE_PROJECT_REF,
  ATUM_STAGING_VERCEL_PROJECT_ID,
  assertSupabaseProjectAlignment,
  getSupabaseConfig,
} from "./config";

const originalEnvironment = {
  atum: process.env.ATUM_ENVIRONMENT,
  vercel: process.env.VERCEL_ENV,
  publicDeployment: process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV,
  publicVercelProjectId: process.env.NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID,
  vercelProjectId: process.env.VERCEL_PROJECT_ID,
  url: process.env.NEXT_PUBLIC_SUPABASE_URL,
  anon: process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY,
};

function jwtForProject(ref: string): string {
  const encode = (value: object) => Buffer.from(JSON.stringify(value)).toString("base64url");
  return `${encode({ alg: "HS256", typ: "JWT" })}.${encode({ ref, role: "anon" })}.signature`;
}

afterEach(() => {
  for (const [key, value] of Object.entries({
    ATUM_ENVIRONMENT: originalEnvironment.atum,
    VERCEL_ENV: originalEnvironment.vercel,
    NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV: originalEnvironment.publicDeployment,
    NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID: originalEnvironment.publicVercelProjectId,
    VERCEL_PROJECT_ID: originalEnvironment.vercelProjectId,
    NEXT_PUBLIC_SUPABASE_URL: originalEnvironment.url,
    NEXT_PUBLIC_SUPABASE_ANON_KEY: originalEnvironment.anon,
  })) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
});

describe("Supabase project alignment", () => {
  it("accepts the canonical shared project in hosted production", () => {
    process.env.VERCEL_ENV = "production";
    const url = `https://${ATUM_PRODUCTION_SUPABASE_PROJECT_REF}.supabase.co`;

    expect(assertSupabaseProjectAlignment(url, jwtForProject(ATUM_PRODUCTION_SUPABASE_PROJECT_REF)))
      .toBe(ATUM_PRODUCTION_SUPABASE_PROJECT_REF);
  });

  it("rejects a different project even when its URL and key agree in production", () => {
    process.env.ATUM_ENVIRONMENT = "production";

    expect(() => assertSupabaseProjectAlignment(
      "https://developmentref.supabase.co",
      jwtForProject("developmentref"),
    )).toThrow("canonical shared Supabase project");
  });

  it("enforces the canonical project in the browser's build-time production environment", () => {
    delete process.env.ATUM_ENVIRONMENT;
    delete process.env.VERCEL_ENV;
    process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV = "production";

    expect(() => assertSupabaseProjectAlignment(
      "https://developmentref.supabase.co",
      jwtForProject("developmentref"),
    )).toThrow("canonical shared Supabase project");
  });

  it("allows an explicitly staged stable deployment only on the staging Vercel project", () => {
    process.env.VERCEL_ENV = "production";
    process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV = "staging";
    process.env.NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID = ATUM_STAGING_VERCEL_PROJECT_ID;

    expect(assertSupabaseProjectAlignment(
      "https://developmentref.supabase.co",
      "sb_publishable_future_format",
    )).toBe("developmentref");
  });

  it("does not let a staging label bypass another or unidentified Vercel project", () => {
    process.env.VERCEL_ENV = "production";
    process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV = "staging";

    for (const projectId of ["prj_atum_production", undefined]) {
      if (projectId) process.env.NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID = projectId;
      else delete process.env.NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID;

      expect(() => assertSupabaseProjectAlignment(
        "https://developmentref.supabase.co",
        "sb_publishable_future_format",
      )).toThrow("canonical shared Supabase project");
    }
  });

  it("rejects a key issued by a different project in every environment", () => {
    delete process.env.ATUM_ENVIRONMENT;
    delete process.env.VERCEL_ENV;
    delete process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV;

    expect(() => assertSupabaseProjectAlignment(
      "https://projectone.supabase.co",
      jwtForProject("projecttwo"),
    )).toThrow("belong to different projects");
  });

  it("keeps local development and future non-JWT publishable keys supported", () => {
    delete process.env.ATUM_ENVIRONMENT;
    delete process.env.VERCEL_ENV;
    delete process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV;

    expect(assertSupabaseProjectAlignment(
      "https://localproject.supabase.co",
      "sb_publishable_future_format",
    )).toBe("localproject");
    expect(assertSupabaseProjectAlignment(
      "http://127.0.0.1:54321",
      "local-anon-key",
    )).toBe("local");
  });

  it("rejects loopback Supabase endpoints in hosted production", () => {
    process.env.NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV = "production";

    expect(() => assertSupabaseProjectAlignment(
      "http://127.0.0.1:54321",
      "local-anon-key",
    )).toThrow("Invalid Supabase project URL");
  });

  it("applies the invariant when constructing the browser/server auth config", () => {
    process.env.VERCEL_ENV = "production";
    process.env.NEXT_PUBLIC_SUPABASE_URL = "https://developmentref.supabase.co";
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = jwtForProject("developmentref");

    expect(() => getSupabaseConfig()).toThrow("canonical shared Supabase project");
  });
});

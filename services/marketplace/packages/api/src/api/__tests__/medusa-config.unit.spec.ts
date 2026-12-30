import path from "node:path";

jest.mock("@mercurjs/core", () => ({
  withMercur: (config: unknown) => config,
}));

const loadConfig = (env: Record<string, string | undefined>, argv?: string[]) => {
  const savedEnv = { ...process.env };
  const savedArgv = [...process.argv];
  try {
    for (const key of ["NODE_ENV", "JWT_SECRET", "COOKIE_SECRET", "DATABASE_URL"]) {
      delete process.env[key];
    }
    for (const [key, value] of Object.entries(env)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    if (argv) process.argv = argv;
    let loaded: any;
    jest.isolateModules(() => {
      loaded = require("../../../medusa-config");
    });
    return loaded;
  } finally {
    process.env = savedEnv;
    process.argv = savedArgv;
  }
};

describe("medusa-config production secret fail-closed check", () => {
  it("fails closed in production when JWT_SECRET or COOKIE_SECRET is unset or default", () => {
    const runtimeArgv = ["node", "/app/node_modules/.bin/medusa", "start"];
    expect(() => loadConfig({ NODE_ENV: "production" }, runtimeArgv))
      .toThrow(/JWT_SECRET must be set/);
    expect(() => loadConfig({ NODE_ENV: "production", JWT_SECRET: "supersecret", COOKIE_SECRET: "real-cookie" }, runtimeArgv))
      .toThrow(/JWT_SECRET must be set/);
    expect(() => loadConfig({ NODE_ENV: "production", JWT_SECRET: "real-jwt" }, runtimeArgv))
      .toThrow(/COOKIE_SECRET must be set/);
    expect(() => loadConfig({ NODE_ENV: "production", JWT_SECRET: "real-jwt", COOKIE_SECRET: "supersecret" }, runtimeArgv))
      .toThrow(/COOKIE_SECRET must be set/);
  });

  it("loads in production when both JWT_SECRET and COOKIE_SECRET are configured", () => {
    const config = loadConfig(
      { NODE_ENV: "production", JWT_SECRET: "prod-jwt-secret", COOKIE_SECRET: "prod-cookie-secret" },
      ["node", "/app/node_modules/.bin/medusa", "start"],
    );
    expect(config.projectConfig.http.jwtSecret).toBe("prod-jwt-secret");
    expect(config.projectConfig.http.cookieSecret).toBe("prod-cookie-secret");
  });

  it("allows static Docker build/codegen invocations without runtime secrets only when DATABASE_URL is absent", () => {
    const bin = path.resolve(__dirname, "../../../../../node_modules/.bin");
    for (const argv of [
      ["node", path.join(bin, "vite"), "build"],
      ["node", path.join(bin, "medusa"), "build"],
      ["node", path.join(bin, "mercurjs"), "codegen"],
    ]) {
      expect(() => loadConfig({ NODE_ENV: "production" }, argv)).not.toThrow();
      expect(() => loadConfig({ NODE_ENV: "production", DATABASE_URL: "postgres://db/prod" }, argv))
        .toThrow(/JWT_SECRET must be set/);
    }
  });

  it("rejects custom entrypoints even with a build-like name and arguments", () => {
    for (const argv of [
      ["node", "/app/vite.js", "build"],
      ["bun", "/app/medusa", "build"],
      ["node", "/app/mercurjs", "codegen"],
      ["node", "/app/server.js"],
      ["bun", "/app/server.ts"],
    ]) {
      expect(() => loadConfig({ NODE_ENV: "production" }, argv)).toThrow(/JWT_SECRET must be set/);
    }
  });

  it("retains local development/test fallback outside production", () => {
    const config = loadConfig({ NODE_ENV: "test" }, ["node", "jest"]);
    expect(config.projectConfig.http.jwtSecret).toBe("supersecret");
    expect(config.projectConfig.http.cookieSecret).toBe("supersecret");
  });

  it("explicitly disables Mercur admin-ui and vendor-ui with string appDir", () => {
    const config = loadConfig(
      { NODE_ENV: "production", JWT_SECRET: "prod-jwt-secret", COOKIE_SECRET: "prod-cookie-secret" },
      ["node", "/app/node_modules/.bin/medusa", "start"],
    );
    const modules = config.modules as Array<{ resolve: string; options?: Record<string, unknown> }>;
    for (const resolve of ["@mercurjs/core/modules/admin-ui", "@mercurjs/core/modules/vendor-ui"]) {
      const mod = modules.find((entry) => entry.resolve === resolve);
      expect(mod).toBeDefined();
      expect(mod?.options?.disable).toBe(true);
      expect(typeof mod?.options?.appDir).toBe("string");
      expect((mod?.options?.appDir as string).length).toBeGreaterThan(0);
    }
  });
});

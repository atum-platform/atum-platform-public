// @vitest-environment node
/**
 * Slice 2 DB-backed wire capture and verification harness (lane L2).
 *
 * Kept separate from `test/integration/app-registration.test.ts` (owned by L1)
 * so L1 and L2 stay strictly MECE. Mounts the real Matrix domain handler and
 * `matrixAppWorkspace` over HTTP against a disposable cloned local Supabase
 * database, authenticated through the `spec/mobile-native-api/v1` Mac and iOS
 * domain token fact fixtures.
 *
 * Run on a machine with local Supabase (Mac mini):
 *   node scripts/run-app-manage-wire-seam.mjs --write   # capture exact raw HTTP wire fixtures + re-pin packs
 *   node scripts/run-app-manage-wire-seam.mjs           # verify live bytes & pack digests (fail-closed)
 */
import { execFileSync } from "node:child_process";
import { createServer, type Server } from "node:http";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { Readable } from "node:stream";
import { fileURLToPath } from "node:url";

import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import {
  APP_LAUNCH_NEGOTIATION_HEADER,
  APP_LAUNCH_V2_PROFILE,
  APP_MANAGE_NEGOTIATION_HEADER,
  APP_MANAGE_PROFILE,
  APP_PANEL_NEGOTIATION_HEADER,
  APP_PANEL_PROFILE,
  APP_ROUTE_REVIEW_NEGOTIATION_HEADER,
  APP_ROUTE_REVIEW_NEGOTIATION_VALUE,
  AppCatalogSchema,
  AppManageSchema,
  AppWorkspaceSchema,
} from "@atum/protocol";
import { appRegistrationDigest } from "@/lib/app-registration";
import { matrixAppWorkspace } from "@/lib/matrix-app-workspace";
import { matrixDomainHandler, type MatrixResource, type Rpc } from "@/lib/matrix-authority";
import {
  APP_BOT_V1_HIDDEN_ID,
  APP_BOT_V1_HIDDEN_VERSION_ID,
  APP_BOT_V1_ID,
  APP_BOT_V1_VERSION_ID,
  APP_BOT_V2_ID,
  APP_BOT_V2_VERSION_ID,
  APP_MANAGED_ID,
  APP_MANAGED_VERSION_ID,
  APP_PLAIN_ID,
  APP_PLAIN_VERSION_ID,
  APP_SESSION_FREE_ID,
  APP_SESSION_FREE_VERSION_ID,
  CATALOG_WIRE_FIXTURE_FILES,
  MANAGE_WIRE_FIXTURE_FILES,
  assertDeclaredWireInventory,
  buildReseedManagedAppSql,
  buildWireSeamSeedSql,
  makeBotV1HiddenRegistration,
  makeBotV1Registration,
  makeBotV2Registration,
  makeManagedRegistration,
  makeManagedWithoutDeclarationsRegistration,
  makePlainRegistration,
  makeSessionFreeRegistration,
  verifyWireFixtureBytes,
  writeWireFixtureBytes,
} from "./app-manage-wire-helpers";

const enabled = process.env.ATUM_APP_MANAGE_WIRE_SEAM === "1";
const writeMode = process.env.ATUM_APP_MANAGE_WIRE_WRITE === "1";
const describeSeam = enabled ? describe : describe.skip;

const repoRoot = fileURLToPath(new URL("../../../../", import.meta.url));
const catalogPackRoot = resolve(repoRoot, "spec/app-catalog/v1.2");
const managePackRoot = resolve(repoRoot, "spec/app-manage/v1");

type Facts = { now: number; introspection: Record<string, unknown> };

function required(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`${name}_required`);
  return value;
}

function sql(databaseUrl: string, statement: string, variables: Record<string, string>) {
  const args = Object.entries(variables).flatMap(([name, value]) => ["-v", `${name}=${value}`]);
  return execFileSync("psql", [databaseUrl, "-X", "-t", "-A", "-v", "ON_ERROR_STOP=1", ...args], {
    encoding: "utf8",
    input: statement,
    stdio: ["pipe", "pipe", "pipe"],
  }).trim();
}

function introspectionNow(value: Facts) {
  const shift = Math.floor(Date.now() / 1000) - value.now;
  const moved: Record<string, unknown> = { ...value.introspection };
  for (const key of ["exp", "nbf", "iat"]) {
    if (typeof moved[key] === "number") moved[key] = (moved[key] as number) + shift;
  }
  return moved;
}

function assertOrWriteWire(filePath: string, liveBytes: Buffer, baselineBytes?: Buffer) {
  if (writeMode) {
    writeWireFixtureBytes(filePath, liveBytes, baselineBytes);
    return;
  }
  verifyWireFixtureBytes({ filePath, liveBytes, baselineBytes });
}

describeSeam("slice 2 Matrix catalog about + app_manage real-DB wire seam", () => {
  let service: SupabaseClient;
  let server: Server;
  let baseUrl = "";
  let databaseUrl = "";

  const managed = makeManagedRegistration();
  const managedWithoutDeclarations = makeManagedWithoutDeclarationsRegistration();
  const plain = makePlainRegistration();
  const sessionFree = makeSessionFreeRegistration();
  const botV1 = makeBotV1Registration();
  const botV1Hidden = makeBotV1HiddenRegistration();
  const botV2 = makeBotV2Registration();

  const buildEnvironment = (managedRegistration: ReturnType<typeof makeManagedRegistration>): NodeJS.ProcessEnv => ({
    NODE_ENV: "test",
    ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
    ATUM_APP_LAUNCH_ENABLED: "true",
    ATUM_APP_BOTS_ENABLED: "true",
    ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://api.atum.test",
    ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([managedRegistration, plain, sessionFree, botV1, botV1Hidden, botV2]),
  });

  // Closed deterministic environment so host overrides (e.g. ATUM_DESKTOP_MINIMUM_VERSION) cannot drift bytes.
  let currentEnvironment: NodeJS.ProcessEnv = buildEnvironment(managed);

  beforeAll(async () => {
    const apiUrl = required("ATUM_APP_MANAGE_WIRE_API_URL");
    const serviceKey = required("ATUM_APP_MANAGE_WIRE_SERVICE_ROLE_KEY");
    databaseUrl = required("ATUM_APP_MANAGE_WIRE_DATABASE_URL");

    // Closed deterministic environment so host overrides (e.g. ATUM_DESKTOP_MINIMUM_VERSION) cannot drift bytes.
    currentEnvironment = buildEnvironment(managed);

    service = createClient(apiUrl, serviceKey, { auth: { autoRefreshToken: false, persistSession: false } });

    sql(databaseUrl, buildWireSeamSeedSql(), {
      managed_app: APP_MANAGED_ID,
      managed_ver: APP_MANAGED_VERSION_ID,
      managed_digest: appRegistrationDigest(managed),
      plain_app: APP_PLAIN_ID,
      plain_ver: APP_PLAIN_VERSION_ID,
      plain_digest: appRegistrationDigest(plain),
      session_free_app: APP_SESSION_FREE_ID,
      session_free_ver: APP_SESSION_FREE_VERSION_ID,
      session_free_digest: appRegistrationDigest(sessionFree),
      bot_v1_app: APP_BOT_V1_ID,
      bot_v1_ver: APP_BOT_V1_VERSION_ID,
      bot_v1_digest: appRegistrationDigest(botV1),
      bot_v1_hidden_app: APP_BOT_V1_HIDDEN_ID,
      bot_v1_hidden_ver: APP_BOT_V1_HIDDEN_VERSION_ID,
      bot_v1_hidden_digest: appRegistrationDigest(botV1Hidden),
      bot_v2_app: APP_BOT_V2_ID,
      bot_v2_ver: APP_BOT_V2_VERSION_ID,
      bot_v2_digest: appRegistrationDigest(botV2),
    });

    const mobileSpecRoot = new URL("../../../../spec/mobile-native-api/v1/", import.meta.url);
    const mobileContract = JSON.parse(readFileSync(new URL("contract.json", mobileSpecRoot), "utf8")) as {
      placeholders: Record<"issuer" | "ios_domain_client_id" | "mac_domain_client_id", string>;
    };
    const macFacts = JSON.parse(readFileSync(new URL("fixtures/native-mac-domain-token.facts.json", mobileSpecRoot), "utf8")) as Facts;
    const iosFacts = JSON.parse(readFileSync(new URL("fixtures/native-ios-domain-token.facts.json", mobileSpecRoot), "utf8")) as Facts;

    const rpc: Rpc = async (name, args) => {
      const { data, error } = await service.schema("atum").rpc(name, args);
      if (error) throw new Error(error.message);
      return data;
    };
    const handle = matrixDomainHandler(
      {
        issuer: mobileContract.placeholders.issuer,
        nativeClientId: mobileContract.placeholders.mac_domain_client_id,
        iosDomainClientId: mobileContract.placeholders.ios_domain_client_id,
      },
      {
        async introspect(token: string) {
          return token === "ios-token" ? introspectionNow(iosFacts) : introspectionNow(macFacts);
        },
        async session() { throw new Error("unused"); },
        async userStatus() { throw new Error("unused"); },
        async agentUser() { throw new Error("unused"); },
      },
      rpc,
      undefined,
      matrixAppWorkspace(() => service, () => currentEnvironment),
    );

    server = createServer(async (incoming, outgoing) => {
      try {
        const url = `https://api.atum.test${incoming.url ?? "/"}`;
        const pathname = new URL(url).pathname;
        let resource: MatrixResource | null = null;
        if (pathname === "/api/matrix/v1/apps") {
          resource = "apps";
        } else {
          const match = /^\/api\/matrix\/v1\/apps\/([^/]+)\/manifest$/u.exec(pathname);
          if (match) resource = { kind: "app", slug: match[1]!, action: "manifest" };
        }
        const response = resource
          ? await handle(new Request(url, {
            headers: incoming.headers as HeadersInit,
            ...(incoming.method ? { method: incoming.method } : {}),
          }), resource)
          : new Response("not found", { status: 404 });
        outgoing.writeHead(response.status, Object.fromEntries(response.headers));
        if (response.body) Readable.fromWeb(response.body as import("node:stream/web").ReadableStream).pipe(outgoing);
        else outgoing.end();
      } catch {
        outgoing.writeHead(500).end();
      }
    });
    await new Promise<void>((resolveListen, reject) => {
      server.once("error", reject);
      server.listen(0, "127.0.0.1", resolveListen);
    });
    const address = server.address();
    if (!address || typeof address === "string") throw new Error("server_address_missing");
    baseUrl = `http://127.0.0.1:${address.port}`;
  });

  afterAll(async () => {
    if (server) await new Promise<void>((resolveClose) => server.close(() => resolveClose()));
  });

  it("captures or verifies desktop and iOS catalog responses with about, non-about, and Bot API apps", async () => {
    assertDeclaredWireInventory(catalogPackRoot, CATALOG_WIRE_FIXTURE_FILES);

    for (const [client, token, relativeFile] of [
      ["desktop", "mac-token", "fixtures/wire/desktop-catalog-about.json"],
      ["ios", "ios-token", "fixtures/wire/ios-catalog-about.json"],
    ] as const) {
      const response = await fetch(`${baseUrl}/api/matrix/v1/apps`, {
        headers: { authorization: `Bearer ${token}` },
      });
      expect(response.status, client).toBe(200);
      // Capture exact response bytes before parsing a copy for assertions.
      const bytes = Buffer.from(await response.arrayBuffer());
      const parsed = AppCatalogSchema.parse(JSON.parse(bytes.toString("utf8")));
      const managed = parsed.apps.find((entry) => entry.app === "wiremanaged");
      const plain = parsed.apps.find((entry) => entry.app === "wire-plain");
      const botV1 = parsed.apps.find((entry) => entry.app === "wirebotv1");
      const botV1Hidden = parsed.apps.find((entry) => entry.app === "wirebotv1hidden");
      const botV2 = parsed.apps.find((entry) => entry.app === "wirebotv2");
      expect(managed?.developer_name).toBe("Wire Fixture Studio");
      expect(managed?.terms_url).toBe("https://wire-managed.example/legal/terms");
      expect(plain).not.toHaveProperty("terms_url");
      expect(botV1?.bot?.transport_mode).toBe("bot_api");
      expect(botV1Hidden?.bot).toBeNull();
      expect(botV2?.bot?.transport_mode).toBe("bot_api");
      assertOrWriteWire(resolve(catalogPackRoot, relativeFile), bytes);
    }
  });

  it("captures or verifies desktop and iOS manifest responses across manage negotiation, R3-A1 Bot API rules, and DB-backed no-header byte parity", async () => {
    assertDeclaredWireInventory(managePackRoot, MANAGE_WIRE_FIXTURE_FILES);

    const cases: Array<{
      name: string;
      slug: string;
      token: "mac-token" | "ios-token";
      headers: Record<string, string>;
      relativeFile: (typeof MANAGE_WIRE_FIXTURE_FILES)[number];
      expectManage: Record<string, unknown> | null;
      verifyNoHeaderAgainstUndeclared?: boolean;
      expectBotMode?: "bot_api" | "legacy_turn" | null;
    }> = [
      {
        name: "desktop without manage header (DB-backed byte-identical with vs without about/manage)",
        slug: "wiremanaged",
        token: "mac-token",
        headers: { [APP_PANEL_NEGOTIATION_HEADER]: APP_PANEL_PROFILE },
        relativeFile: "fixtures/wire/desktop-manifest-no-manage-header.json",
        expectManage: null,
        verifyNoHeaderAgainstUndeclared: true,
        expectBotMode: "legacy_turn",
      },
      {
        name: "desktop with manage header",
        slug: "wiremanaged",
        token: "mac-token",
        headers: {
          [APP_PANEL_NEGOTIATION_HEADER]: APP_PANEL_PROFILE,
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
        },
        relativeFile: "fixtures/wire/desktop-manifest-manage.json",
        expectManage: { profile: APP_MANAGE_PROFILE, account_route_id: "account", settings_route_id: "settings" },
        expectBotMode: "legacy_turn",
      },
      {
        name: "iOS with review and manage headers (variant id)",
        slug: "wiremanaged",
        token: "ios-token",
        headers: {
          [APP_PANEL_NEGOTIATION_HEADER]: APP_PANEL_PROFILE,
          [APP_ROUTE_REVIEW_NEGOTIATION_HEADER]: APP_ROUTE_REVIEW_NEGOTIATION_VALUE,
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
        },
        relativeFile: "fixtures/wire/ios-manifest-review-manage.json",
        expectManage: { profile: APP_MANAGE_PROFILE, account_route_id: "account-reader", settings_route_id: "settings" },
        expectBotMode: "legacy_turn",
      },
      {
        name: "iOS with manage header without review (Rule 2: no sibling)",
        slug: "wiremanaged",
        token: "ios-token",
        headers: {
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
        },
        relativeFile: "fixtures/wire/ios-manifest-manage-without-review.json",
        expectManage: null,
        expectBotMode: "legacy_turn",
      },
      {
        name: "desktop legacy_turn with session-free role dropped (Rule 5)",
        slug: "wiresessionfree",
        token: "mac-token",
        headers: {
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
        },
        relativeFile: "fixtures/wire/desktop-manifest-dropped-session-free.json",
        expectManage: { profile: APP_MANAGE_PROFILE, account_route_id: "account" },
        expectBotMode: "legacy_turn",
      },
      {
        name: "iOS reviewed with unlisted roles dropped (Rule 4)",
        slug: "wiresessionfree",
        token: "ios-token",
        headers: {
          [APP_ROUTE_REVIEW_NEGOTIATION_HEADER]: APP_ROUTE_REVIEW_NEGOTIATION_VALUE,
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
        },
        relativeFile: "fixtures/wire/ios-manifest-dropped-unlisted.json",
        expectManage: null,
        expectBotMode: "legacy_turn",
      },
      {
        name: "desktop enrolled Bot API v1 app drops roles (R3-A1)",
        slug: "wirebotv1",
        token: "mac-token",
        headers: {
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
        },
        relativeFile: "fixtures/wire/desktop-manifest-bot-api-v1-dropped.json",
        expectManage: null,
        expectBotMode: "bot_api",
      },
      {
        name: "iOS reviewed enrolled Bot API v1 app drops roles (R3-A1)",
        slug: "wirebotv1",
        token: "ios-token",
        headers: {
          [APP_ROUTE_REVIEW_NEGOTIATION_HEADER]: APP_ROUTE_REVIEW_NEGOTIATION_VALUE,
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
        },
        relativeFile: "fixtures/wire/ios-manifest-bot-api-v1-dropped.json",
        expectManage: null,
        expectBotMode: "bot_api",
      },
      {
        name: "desktop enrolled Bot API v2 app emits roles (R3-A1 positive)",
        slug: "wirebotv2",
        token: "mac-token",
        headers: {
          [APP_PANEL_NEGOTIATION_HEADER]: APP_PANEL_PROFILE,
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
          [APP_LAUNCH_NEGOTIATION_HEADER]: APP_LAUNCH_V2_PROFILE,
        },
        relativeFile: "fixtures/wire/desktop-manifest-bot-api-v2-manage.json",
        expectManage: { profile: APP_MANAGE_PROFILE, account_route_id: "account", settings_route_id: "settings" },
        expectBotMode: "bot_api",
      },
      {
        name: "iOS reviewed enrolled Bot API v2 app emits variant + settings (R3-A1 positive)",
        slug: "wirebotv2",
        token: "ios-token",
        headers: {
          [APP_PANEL_NEGOTIATION_HEADER]: APP_PANEL_PROFILE,
          [APP_ROUTE_REVIEW_NEGOTIATION_HEADER]: APP_ROUTE_REVIEW_NEGOTIATION_VALUE,
          [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
          [APP_LAUNCH_NEGOTIATION_HEADER]: APP_LAUNCH_V2_PROFILE,
        },
        relativeFile: "fixtures/wire/ios-manifest-bot-api-v2-manage.json",
        expectManage: { profile: APP_MANAGE_PROFILE, account_route_id: "account-reader", settings_route_id: "settings" },
        expectBotMode: "bot_api",
      },
    ];

    expect(cases.map((item) => item.relativeFile).sort()).toEqual([...MANAGE_WIRE_FIXTURE_FILES].sort());

    let noHeaderWithDeclarationsBytes: Buffer | null = null;
    for (const item of cases) {
      const response = await fetch(`${baseUrl}/api/matrix/v1/apps/${item.slug}/manifest`, {
        headers: { authorization: `Bearer ${item.token}`, ...item.headers },
      });
      expect(response.status, item.name).toBe(200);
      expect(response.headers.get("vary"), item.name).toContain(APP_MANAGE_NEGOTIATION_HEADER);
      // Capture exact response bytes before parsing a copy for assertions.
      const bytes = Buffer.from(await response.arrayBuffer());
      const body = JSON.parse(bytes.toString("utf8"));
      expect(AppWorkspaceSchema.safeParse(body).success, item.name).toBe(true);
      expect(body.descriptor).not.toHaveProperty("terms_url");
      if (item.expectBotMode === "bot_api" || item.expectBotMode === "legacy_turn") {
        expect(body.descriptor.bot?.transport_mode, item.name).toBe(item.expectBotMode);
      } else {
        expect(body.descriptor.bot, item.name).toBeNull();
      }
      if (item.expectManage === null) {
        expect(body, item.name).not.toHaveProperty("app_manage");
      } else {
        expect(AppManageSchema.parse(body.app_manage), item.name).toEqual(item.expectManage);
      }
      if (item.verifyNoHeaderAgainstUndeclared) {
        noHeaderWithDeclarationsBytes = bytes;
        continue;
      }
      assertOrWriteWire(resolve(managePackRoot, item.relativeFile), bytes);
    }

    // DB-backed no-header byte-equality proof (P1-4(i)): reseed `wiremanaged` on the
    // exact same disposable database with `presentation.about` and `surface.manage` removed
    // (identical app id, version id, launch, panel, policy, eligibility, bot enrollment, token, headers),
    // assert exact byte-for-byte equality with the with-declarations capture in BOTH verify
    // and --write mode, and commit/verify only the with-declarations capture as the fixture.
    expect(noHeaderWithDeclarationsBytes).not.toBeNull();
    try {
      sql(databaseUrl, buildReseedManagedAppSql(), {
        managed_app: APP_MANAGED_ID,
        managed_ver: APP_MANAGED_VERSION_ID,
        managed_digest: appRegistrationDigest(managedWithoutDeclarations),
      });
      currentEnvironment = buildEnvironment(managedWithoutDeclarations);

      const undeclaredResponse = await fetch(`${baseUrl}/api/matrix/v1/apps/wiremanaged/manifest`, {
        headers: {
          authorization: "Bearer mac-token",
          [APP_PANEL_NEGOTIATION_HEADER]: APP_PANEL_PROFILE,
        },
      });
      expect(undeclaredResponse.status, "wiremanaged without about/manage").toBe(200);
      const undeclaredBytes = Buffer.from(await undeclaredResponse.arrayBuffer());
      expect(Buffer.compare(noHeaderWithDeclarationsBytes!, undeclaredBytes)).toBe(0);

      assertOrWriteWire(
        resolve(managePackRoot, "fixtures/wire/desktop-manifest-no-manage-header.json"),
        noHeaderWithDeclarationsBytes!,
        undeclaredBytes,
      );
    } finally {
      sql(databaseUrl, buildReseedManagedAppSql(), {
        managed_app: APP_MANAGED_ID,
        managed_ver: APP_MANAGED_VERSION_ID,
        managed_digest: appRegistrationDigest(managed),
      });
      currentEnvironment = buildEnvironment(managed);
    }

    // Real-DB P1-1 check: wirebotv1hidden is enrolled and registered in bot_api_apps
    // without a bound Matrix identity (descriptor.bot === null); lock-free fail-closed Rule 5
    // drops v1 roles on BOTH readers.
    for (const [reader, token, headers] of [
      ["desktop", "mac-token", { [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE }],
      ["ios", "ios-token", {
        [APP_ROUTE_REVIEW_NEGOTIATION_HEADER]: APP_ROUTE_REVIEW_NEGOTIATION_VALUE,
        [APP_MANAGE_NEGOTIATION_HEADER]: APP_MANAGE_PROFILE,
      }],
    ] as const) {
      const response = await fetch(`${baseUrl}/api/matrix/v1/apps/wirebotv1hidden/manifest`, {
        headers: { authorization: `Bearer ${token}`, ...headers },
      });
      expect(response.status, `wirebotv1hidden:${reader}`).toBe(200);
      const body = JSON.parse(Buffer.from(await response.arrayBuffer()).toString("utf8"));
      expect(body.descriptor.bot, `wirebotv1hidden:${reader}`).toBeNull();
      expect(body, `wirebotv1hidden:${reader}`).not.toHaveProperty("app_manage");
    }

    // In verify mode (including CI), validate both frozen pack digests and schemas without re-pinning.
    if (!writeMode) {
      execFileSync("node", ["spec/_tools/contract_pack.mjs", "spec/app-catalog/v1.2", "spec/app-manage/v1"], {
        cwd: repoRoot,
        stdio: "pipe",
      });
      execFileSync("python3", ["spec/_tools/contract_pack.py", "spec/app-catalog/v1.2", "spec/app-manage/v1"], {
        cwd: repoRoot,
        stdio: "pipe",
      });
    }
  });
});

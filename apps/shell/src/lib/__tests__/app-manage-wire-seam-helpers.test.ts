// @vitest-environment node
import { execFileSync } from "node:child_process";
import { createServer } from "node:http";
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { Readable } from "node:stream";
import { fileURLToPath } from "node:url";

import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { APP_PANEL_NEGOTIATION_HEADER, APP_PANEL_PROFILE } from "@atum/protocol";
import { appRegistrationDigest } from "../app-registration";
import { matrixAppWorkspace } from "../matrix-app-workspace";
import { matrixDomainHandler } from "../matrix-authority";
import {
  APP_MANAGED_ID,
  APP_MANAGED_VERSION_ID,
  CATALOG_WIRE_FIXTURE_FILES,
  MANAGE_WIRE_FIXTURE_FILES,
  SLICE2_VOLATILE_FIELDS,
  assertDeclaredWireInventory,
  buildReseedManagedAppSql,
  buildWireSeamSeedSql,
  makeBotV1HiddenRegistration,
  makeBotV1Registration,
  makeBotV2Registration,
  makeManagedRegistration,
  makeSessionFreeRegistration,
  makeManagedWithoutDeclarationsRegistration,
  normalizeSlice2Volatile,
  verifyWireFixtureBytes,
  writeWireFixtureBytes,
} from "../../../test/integration/app-manage-wire-helpers";
// @ts-expect-error -- .mjs CLI script has no declaration file
import { parseSupabaseStatusEnv, replaceDatabase, resolveSeamSupabaseTarget } from "../../../../../scripts/run-app-manage-wire-seam.mjs";

const repoRoot = fileURLToPath(new URL("../../../../../", import.meta.url));

describe("Slice 2 wire seam CI wiring, setup, and exact-byte invariants (P1-2, P1-3, P1-4)", () => {
  it("P1-2: wires both new contract packs and the Slice 2 wire seam into CI and fails closed when fixtures are missing", () => {
    const pkg = JSON.parse(readFileSync(resolve(repoRoot, "package.json"), "utf8")) as {
      scripts: Record<string, string>;
    };
    const ciYml = readFileSync(resolve(repoRoot, ".github/workflows/ci.yml"), "utf8");

    expect(pkg.scripts["test:app-manage-wire-seam"]).toBe("node scripts/run-app-manage-wire-seam.mjs");
    expect(pkg.scripts["verify:app-manage-contracts"]).toContain("spec/app-catalog/v1.2 spec/app-manage/v1");
    expect(ciYml).toContain("pnpm verify:app-manage-contracts");
    expect(ciYml).toContain('SUPABASE_TEST_WORKDIR="$CI_SUPABASE_WORKDIR" pnpm test:app-manage-wire-seam');

    // Both packs declare the exact expected DB wire fixture inventories in pack_files and fixtures
    // (no mocked parent baseline inside spec/app-manage/v1/fixtures/wire/).
    assertDeclaredWireInventory(resolve(repoRoot, "spec/app-catalog/v1.2"), CATALOG_WIRE_FIXTURE_FILES);
    assertDeclaredWireInventory(resolve(repoRoot, "spec/app-manage/v1"), MANAGE_WIRE_FIXTURE_FILES);

    // Omitting any expected fixture from contract.json or deleting a wire fixture from a temporary
    // copy of either pack fails inventory verification and BOTH pack validators closed — passing
    // both before and after the real packs are captured and pinned.
    const scratchDir = mkdtempSync(join(tmpdir(), "atum-manage-inv-"));
    try {
      const missingOne = JSON.parse(readFileSync(resolve(repoRoot, "spec/app-manage/v1/contract.json"), "utf8")) as {
        pack_files: string[];
        fixtures: Array<{ file: string }>;
      };
      missingOne.pack_files = missingOne.pack_files.filter((file) => file !== "fixtures/wire/desktop-manifest-manage.json");
      writeFileSync(join(scratchDir, "contract.json"), JSON.stringify(missingOne));
      expect(() => assertDeclaredWireInventory(scratchDir, MANAGE_WIRE_FIXTURE_FILES)).toThrow(
        /pack_files wire inventory mismatch/u,
      );

      // Missing wire fixture file on disk fails verifyWireFixtureBytes closed.
      expect(() =>
        verifyWireFixtureBytes({
          filePath: join(scratchDir, "missing-fixture.json"),
          liveBytes: Buffer.from("{}", "utf8"),
        }),
      ).toThrow(/missing_wire_fixture/u);

      // Deliberately incomplete temporary copy of each pack fails BOTH pack validators closed
      // regardless of whether the real packs in spec/ have been captured yet.
      for (const [packRel, dropFile, copyName] of [
        ["spec/app-catalog/v1.2", "fixtures/wire/desktop-catalog-about.json", "catalog-incomplete"],
        ["spec/app-manage/v1", "fixtures/wire/desktop-manifest-manage.json", "manage-incomplete"],
      ] as const) {
        const tempPack = join(scratchDir, copyName);
        cpSync(resolve(repoRoot, packRel), tempPack, { recursive: true });
        rmSync(join(tempPack, dropFile), { force: true });
        for (const [cmd, args] of [
          ["python3", ["spec/_tools/contract_pack.py", tempPack]],
          ["node", ["spec/_tools/contract_pack.mjs", tempPack]],
        ] as const) {
          expect(() => execFileSync(cmd, [...args], { cwd: repoRoot, stdio: "pipe" })).toThrow();
        }
      }
    } finally {
      rmSync(scratchDir, { recursive: true, force: true });
    }
  });

  it("P1-3: derives CI database port like run-app-registration-seam and seeds canonical launch digests + enrolled Bot API apps", () => {
    // Local default port
    const localTarget = resolveSeamSupabaseTarget({});
    expect(localTarget).toEqual({
      ci: false,
      ciWorkdir: null,
      projectId: "atum-chat",
      databaseContainer: "supabase_db_atum-chat",
      network: "supabase_network_atum-chat",
      sourceDatabasePort: "55322",
    });

    // CI port discovery via supabase status -o env (CI starts Postgres on 56322)
    const statusRaw = [
      'API_URL="http://127.0.0.1:56321"',
      'DB_URL="postgresql://postgres:postgres@127.0.0.1:56322/postgres"',
    ].join("\n");
    const ciTarget = resolveSeamSupabaseTarget(
      { SUPABASE_TEST_WORKDIR: "/tmp/ci-workdir", CI_SUPABASE_PROJECT_ID: "atum-ci-99-1" },
      () => parseSupabaseStatusEnv(statusRaw),
    );
    expect(ciTarget).toEqual({
      ci: true,
      ciWorkdir: "/tmp/ci-workdir",
      projectId: "atum-ci-99-1",
      databaseContainer: "supabase_db_atum-ci-99-1",
      network: "supabase_network_atum-ci-99-1",
      sourceDatabasePort: "56322",
    });
    expect(replaceDatabase("postgresql://postgres:pw@db:5432/postgres", "atum_appmanage_1")).toBe(
      "postgresql://postgres:pw@db:5432/atum_appmanage_1",
    );

    // Incomplete CI environment fails closed.
    expect(() => resolveSeamSupabaseTarget({ CI_SUPABASE_PROJECT_ID: "atum-ci-1-1" })).toThrow(
      "ci_supabase_environment_incomplete",
    );
    expect(() => resolveSeamSupabaseTarget({ SUPABASE_TEST_WORKDIR: "/tmp/ci-workdir" })).toThrow(
      "ci_supabase_environment_incomplete",
    );
    expect(() =>
      resolveSeamSupabaseTarget(
        { SUPABASE_TEST_WORKDIR: "/tmp/ci-workdir", CI_SUPABASE_PROJECT_ID: "atum-ci-99-1" },
        () => ({ DB_URL: "postgresql://postgres:postgres@127.0.0.1/postgres" }),
      ),
    ).toThrow("source_database_port_unavailable");

    // Canonical SQL seed checks: no hardcoded launch digests, explicit launch_policy +
    // configure_app_launch_eligibility (cohort_gated = false) for all 6 apps, v1 launch +
    // legacy_turn bot enrollment for managed/session-free fixtures, and canonical Bot API enrollment.
    const seedSql = buildWireSeamSeedSql();
    expect(seedSql).not.toContain("repeat('c', 64)");
    expect(seedSql).not.toMatch(/register_app_launch_endpoint\([^;]*repeat\(/u);
    expect(seedSql.match(/atum\.app_launch_declaration_digest\(/gu)?.length).toBe(4);
    expect(seedSql.match(/atum\.register_bot_panel_launch\(/gu)?.length).toBe(1);
    expect(seedSql.match(/launch_policy = 'linked_only'/gu)?.length).toBe(6);
    expect(seedSql.match(/atum\.configure_app_launch_eligibility\([^;]+,\s*true,\s*'[^']+',\s*false\)/gu)?.length).toBe(6);
    expect(seedSql).toContain("atum.set_app_launch_endpoint_enabled(id, true)");
    expect(seedSql).toContain("atum.app_bot_enroll('wire-seam', :'managed_app'::uuid");
    expect(seedSql).toContain("atum.app_bot_provision('wire-seam', 'wiremanaged'");
    expect(seedSql).not.toContain("atum.bot_api_app_register(:'managed_app'::uuid)");
    expect(seedSql).toContain("atum.app_bot_enroll('wire-seam', :'session_free_app'::uuid");
    expect(seedSql).toContain("atum.app_bot_provision('wire-seam', 'wiresessionfree'");
    expect(seedSql).not.toContain("atum.bot_api_app_register(:'session_free_app'::uuid)");
    expect(seedSql).toContain("atum.app_bot_enroll('wire-seam', :'bot_v1_app'::uuid");
    expect(seedSql).toContain("atum.app_bot_provision('wire-seam', 'wirebotv1'");
    expect(seedSql).toContain("atum.bot_api_app_register(:'bot_v1_app'::uuid)");
    expect(seedSql).toContain("atum.app_bot_enroll('wire-seam', :'bot_v1_hidden_app'::uuid");
    expect(seedSql).not.toContain("atum.app_bot_provision('wire-seam', 'wirebotv1hidden'");
    expect(seedSql).toContain("atum.bot_api_app_register(:'bot_v1_hidden_app'::uuid)");
    expect(seedSql).toContain("atum.app_bot_enroll('wire-seam', :'bot_v2_app'::uuid");
    expect(seedSql).toContain("atum.app_bot_provision('wire-seam', 'wirebotv2'");
    expect(seedSql).toContain("atum.bot_api_app_register(:'bot_v2_app'::uuid)");

    // Reseed SQL for the DB-backed no-header equality proof preserves app_id, app_bots row,
    // eligibility, version, launch, panel, and policy while swapping only manifest_digest.
    const reseedSql = buildReseedManagedAppSql();
    expect(reseedSql).toContain("atum.register_app_launch_endpoint(");
    expect(reseedSql).toContain("atum.app_launch_declaration_digest(");
    expect(reseedSql).toContain("atum.register_app_panel(");
    expect(reseedSql).toContain("launch_policy = 'linked_only'");
    expect(reseedSql).toContain("atum.set_app_launch_endpoint_enabled(id, true)");
    expect(reseedSql).toContain("delete from atum.app_trust_events where app_version_id = :'managed_ver'::uuid;");
    expect(reseedSql).not.toContain("delete from atum.apps");

    // Registration swap helper strips ONLY presentation.about and surface.manage.
    const withDecls = makeManagedRegistration();
    const withoutDecls = makeManagedWithoutDeclarationsRegistration();
    expect(withDecls.appId).toBe(withoutDecls.appId);
    expect(withoutDecls.presentation?.about).toBeUndefined();
    expect(withoutDecls.surface?.manage).toBeUndefined();
    expect(appRegistrationDigest(withDecls)).not.toBe(appRegistrationDigest(withoutDecls));

    // Enrolled bot slugs must satisfy 0629 `app_bot_enroll` hyphen-free regex.
    for (const registration of [
      makeManagedRegistration(),
      makeSessionFreeRegistration(),
      makeBotV1Registration(),
      makeBotV1HiddenRegistration(),
      makeBotV2Registration(),
    ]) {
      expect(registration.specialist.id).toMatch(/^[a-z][a-z0-9]{1,62}$/u);
    }
  });

  it("P1-4(ii): preserves exact raw HTTP bytes, rejects whitespace/key-order drift, and matches parent 7adc66677 (mocked service inputs) byte-for-byte without manage header", async () => {
    expect(SLICE2_VOLATILE_FIELDS).toEqual([]);

    // Verify exact byte preservation vs whitespace/reordered-key drift.
    const scratchDir = mkdtempSync(join(tmpdir(), "atum-manage-bytes-"));
    try {
      const fixtureFile = join(scratchDir, "sample.json");
      const raw = Buffer.from('{"a":1,"b":2}', "utf8");
      writeWireFixtureBytes(fixtureFile, raw, raw);
      expect(Buffer.compare(readFileSync(fixtureFile), raw)).toBe(0);
      expect(readFileSync(fixtureFile).at(-1)).not.toBe(0x0a);

      verifyWireFixtureBytes({ filePath: fixtureFile, liveBytes: raw, baselineBytes: raw });
      // Pretty-printed or trailing-newline or key-reordered responses MUST fail exact byte verification.
      expect(() =>
        verifyWireFixtureBytes({ filePath: fixtureFile, liveBytes: Buffer.from('{"a":1,"b":2}\n', "utf8") }),
      ).toThrow(/wire_fixture_byte_mismatch/u);
      expect(() =>
        verifyWireFixtureBytes({ filePath: fixtureFile, liveBytes: Buffer.from('{"b":2,"a":1}', "utf8") }),
      ).toThrow(/wire_fixture_byte_mismatch/u);
      // Writing a regressed no-header capture that differs from baselineBytes MUST fail closed.
      expect(() =>
        writeWireFixtureBytes(fixtureFile, Buffer.from('{"a":1,"b":3}', "utf8"), raw),
      ).toThrow(/baseline_byte_mismatch/u);
    } finally {
      rmSync(scratchDir, { recursive: true, force: true });
    }

    // Explicit volatile-field normalizer normalizes only listed paths after pattern validation.
    expect(
      normalizeSlice2Volatile(
        { id: "19000000-0000-4000-8000-000000000001", nested: { ts: "2026-12-13T00:00:00Z" } },
        [{ path: "nested.ts", pattern: /^\d{4}-\d{2}-\d{2}T/u, placeholder: "<timestamp>" }],
      ),
    ).toEqual({ id: "19000000-0000-4000-8000-000000000001", nested: { ts: "<timestamp>" } });

    // Unit-level serialization proof (parent 7adc66677, mocked service inputs):
    // wire-managed WITH presentation.about AND surface.manage requested WITHOUT
    // Atum-App-Manage-Profile MUST match the 2,267-byte unit fixture captured from
    // parent commit 7adc66677 over identical mocked service inputs byte-for-byte.
    const parentMockedFixturePath = resolve(
      repoRoot,
      "apps/shell/src/lib/__tests__/fixtures/desktop-manifest-no-manage-header.parent-7adc66677.mocked-service.json",
    );
    const parentMockedBytes = readFileSync(parentMockedFixturePath);
    expect(parentMockedBytes.length).toBe(2267);
    expect(parentMockedBytes.at(-1)).not.toBe(0x0a);

    const managed = makeManagedRegistration("wire-managed");
    const digest = appRegistrationDigest(managed);
    const environment: NodeJS.ProcessEnv = {
      NODE_ENV: "test",
      ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
      ATUM_APP_LAUNCH_ENABLED: "true",
      ATUM_APP_BOTS_ENABLED: "true",
      ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://api.atum.test",
      ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([managed]),
    };

    const rpc = async (name: string) => {
      if (name === "check_rate_limit") return { data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null };
      if (name === "roster_policy_effective") return { data: { audience: "public", entries: [] }, error: null };
      if (name === "matrix_app_connection_state") return { data: { state: "never_linked", readiness: "not_linked", connection_required: true, available: true }, error: null };
      if (name === "app_bot_catalog") return { data: [], error: null };
      if (name === "app_launch_declaration") return {
        data: {
          app_version_id: APP_MANAGED_VERSION_ID,
          path: "/atum/launch",
          profile: "atum.app-launch/1",
          embed: null,
          session_route_ids: ["home", "account", "account-reader", "settings"],
        },
        error: null,
      };
      if (name === "app_network_declaration") return { data: null, error: null };
      if (name === "app_panel_declaration") return {
        data: { app_version_id: APP_MANAGED_VERSION_ID, panel: { profile: "atum.app-panel/1", pages: [{ route_id: "home", glyph: "house" }] } },
        error: null,
      };
      throw new Error(`unexpected RPC ${name}`);
    };

    const service = {
      schema: () => ({
        rpc,
        from: (table: string) => {
          const query = {
            select: () => query,
            eq: () => query,
            maybeSingle: async () => ({
              data: table === "apps"
                ? { id: APP_MANAGED_ID, slug: "wire-managed", status: "active", active_version_id: APP_MANAGED_VERSION_ID, room_context_profile: null, advisory_context_profile: null, verification_tier: "verified" }
                : { id: APP_MANAGED_VERSION_ID, app_id: APP_MANAGED_ID, status: "approved", conformance_status: "passed", manifest_digest: digest, runtime_kind: "remote" },
              error: null,
            }),
          };
          return query;
        },
      }),
    };

    const mobileSpecRoot = resolve(repoRoot, "spec/mobile-native-api/v1");
    const mobileContract = JSON.parse(readFileSync(resolve(mobileSpecRoot, "contract.json"), "utf8")) as {
      placeholders: Record<"issuer" | "ios_domain_client_id" | "mac_domain_client_id", string>;
    };
    const macFacts = JSON.parse(readFileSync(resolve(mobileSpecRoot, "fixtures/native-mac-domain-token.facts.json"), "utf8")) as {
      now: number;
      introspection: Record<string, unknown>;
    };
    const shift = Math.floor(Date.now() / 1000) - macFacts.now;
    const moved: Record<string, unknown> = { ...macFacts.introspection };
    for (const key of ["exp", "nbf", "iat"]) {
      if (typeof moved[key] === "number") moved[key] = (moved[key] as number) + shift;
    }

    const handle = matrixDomainHandler(
      {
        issuer: mobileContract.placeholders.issuer,
        nativeClientId: mobileContract.placeholders.mac_domain_client_id,
        iosDomainClientId: mobileContract.placeholders.ios_domain_client_id,
      },
      {
        async introspect() { return moved; },
        async session() { throw new Error("unused"); },
        async userStatus() { throw new Error("unused"); },
        async agentUser() { throw new Error("unused"); },
      } as never,
      async (name: string) => {
        if (name === "matrix_resolve_principal") {
          return { principal: "19000000-0000-4000-8000-000000000099", issuer: mobileContract.placeholders.issuer, subject: String(moved.sub) };
        }
        throw new Error(`unexpected identity RPC ${name}`);
      },
      undefined,
      matrixAppWorkspace(() => service as never, () => environment),
    );

    const server = createServer(async (incoming, outgoing) => {
      const url = `https://api.atum.test${incoming.url ?? "/"}`;
      const response = await handle(
        new Request(url, { headers: incoming.headers as HeadersInit, method: incoming.method ?? "GET" }),
        { kind: "app", slug: "wire-managed", action: "manifest" },
      );
      outgoing.writeHead(response.status, Object.fromEntries(response.headers));
      if (response.body) Readable.fromWeb(response.body as import("node:stream/web").ReadableStream).pipe(outgoing);
      else outgoing.end();
    });
    await new Promise<void>((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
    const addr = server.address() as { port: number };
    try {
      const response = await fetch(`http://127.0.0.1:${addr.port}/api/matrix/v1/apps/wire-managed/manifest`, {
        headers: {
          authorization: "Bearer mac-token",
          [APP_PANEL_NEGOTIATION_HEADER]: APP_PANEL_PROFILE,
        },
      });
      expect(response.status).toBe(200);
      const liveBytes = Buffer.from(await response.arrayBuffer());
      // Exact byte-for-byte parity with parent commit 7adc66677 (mocked service inputs).
      expect(Buffer.compare(liveBytes, parentMockedBytes)).toBe(0);
    } finally {
      await new Promise<void>((resolveClose) => server.close(() => resolveClose()));
    }
  });
});

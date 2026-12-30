// @vitest-environment node
import { createHash } from "node:crypto";
import { mkdtempSync, renameSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { IDENTITY_FORWARD_WIRE, IDENTITY_FORWARD_WIRE_HEADER, WORK_RELAY_OPENCODE_GO_HEADER } from "@atum/protocol";
import type { ConnectionServices } from "../connection-device-flow";
import * as connectionRegistry from "../connection-device-flow";
import * as hermes from "../hermes-signup";
import * as hostWorkRoutes from "../host-work";
import * as work from "../work-route";

vi.mock("server-only", () => ({}));

const spies = vi.hoisted(() => ({
  matrixAuthorityConfig: vi.fn(),
  masAuthority: vi.fn(),
  matrixDomainHandler: vi.fn(),
  invalidateMatrixDomainNamedIdentity: vi.fn(),
  accountDeletionHandler: vi.fn(),
  matrixDriveShares: vi.fn(),
  driveShareStorageConfig: vi.fn(),
  hostGoogle: vi.fn(),
  hostFiles: vi.fn(),
  hostWorkSubscriptions: vi.fn(),
  hostWorkBundle: vi.fn(),
  hostChatMemory: vi.fn(),
  matrixContacts: vi.fn(),
  ownerChatsMcp: vi.fn(),
  matrixWorkPhone: vi.fn(),
  matrixCompanyWork: vi.fn(),
  matrixChatMemory: vi.fn(),
  matrixCloudController: vi.fn(),
  companyHostRoute: vi.fn(),
  chatViewSessions: vi.fn(),
  readProjectSourceCheckpoint: vi.fn(),
  companyBoardEvidenceVerifier: vi.fn(),
  supabaseClient: vi.fn(),
  readFile: vi.fn(),
}));

vi.mock("node:fs/promises", async (original) => {
  const mod = await original<typeof import("node:fs/promises")>();
  spies.readFile.mockImplementation((...args: Parameters<typeof mod.readFile>) => mod.readFile(...args));
  return { ...mod, readFile: spies.readFile };
});

vi.mock("../matrix-authority", async (original) => {
  const mod = await original<typeof import("../matrix-authority")>();
  spies.matrixAuthorityConfig.mockImplementation(mod.matrixAuthorityConfig);
  spies.masAuthority.mockImplementation(() => ({
    introspect: vi.fn(),
    agentUser: vi.fn(),
    session: vi.fn(),
    userStatus: vi.fn(),
    fenceAccount: vi.fn(),
  }));
  spies.matrixDomainHandler.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return {
    ...mod,
    matrixAuthorityConfig: spies.matrixAuthorityConfig,
    masAuthority: spies.masAuthority,
    matrixDomainHandler: spies.matrixDomainHandler,
    invalidateMatrixDomainNamedIdentity: spies.invalidateMatrixDomainNamedIdentity,
  };
});

vi.mock("../account-deletion", async (original) => {
  const mod = await original<typeof import("../account-deletion")>();
  spies.accountDeletionHandler.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, accountDeletionHandler: spies.accountDeletionHandler };
});

vi.mock("../matrix-drive-shares", async (original) => {
  const mod = await original<typeof import("../matrix-drive-shares")>();
  spies.driveShareStorageConfig.mockImplementation(mod.driveShareStorageConfig);
  spies.matrixDriveShares.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return {
    ...mod,
    driveShareStorageConfig: spies.driveShareStorageConfig,
    matrixDriveShares: spies.matrixDriveShares,
  };
});

vi.mock("../host-google", async (original) => {
  const mod = await original<typeof import("../host-google")>();
  spies.hostGoogle.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, hostGoogle: spies.hostGoogle };
});

vi.mock("../host-files", async (original) => {
  const mod = await original<typeof import("../host-files")>();
  spies.hostFiles.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, hostFiles: spies.hostFiles };
});

vi.mock("../host-work", async (original) => {
  const mod = await original<typeof import("../host-work")>();
  spies.hostWorkSubscriptions.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  spies.hostWorkBundle.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return {
    ...mod,
    hostWorkSubscriptions: spies.hostWorkSubscriptions,
    hostWorkBundle: spies.hostWorkBundle,
  };
});

vi.mock("../host-chat-memory", async (original) => {
  const mod = await original<typeof import("../host-chat-memory")>();
  spies.hostChatMemory.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, hostChatMemory: spies.hostChatMemory };
});

vi.mock("../matrix-contacts", async (original) => {
  const mod = await original<typeof import("../matrix-contacts")>();
  spies.matrixContacts.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, matrixContacts: spies.matrixContacts };
});

vi.mock("../owner-chats-mcp", async (original) => {
  const mod = await original<typeof import("../owner-chats-mcp")>();
  spies.ownerChatsMcp.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, ownerChatsMcp: spies.ownerChatsMcp };
});

vi.mock("../work-phone", async (original) => {
  const mod = await original<typeof import("../work-phone")>();
  spies.matrixWorkPhone.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, matrixWorkPhone: spies.matrixWorkPhone };
});

vi.mock("../company-work", async (original) => {
  const mod = await original<typeof import("../company-work")>();
  spies.matrixCompanyWork.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, matrixCompanyWork: spies.matrixCompanyWork };
});

vi.mock("../chat-memory-route", async (original) => {
  const mod = await original<typeof import("../chat-memory-route")>();
  spies.matrixChatMemory.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, matrixChatMemory: spies.matrixChatMemory };
});

vi.mock("../matrix-cloud-controller", async (original) => {
  const mod = await original<typeof import("../matrix-cloud-controller")>();
  spies.matrixCloudController.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, matrixCloudController: spies.matrixCloudController };
});

vi.mock("../company-host.ts", async (original) => {
  const mod = await original<typeof import("../company-host.ts")>();
  spies.companyHostRoute.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  return { ...mod, companyHostRoute: spies.companyHostRoute };
});

vi.mock("../chat-view-session.ts", async (original) => {
  const mod = await original<typeof import("../chat-view-session.ts")>();
  spies.chatViewSessions.mockImplementation(() => ({
    http: vi.fn(() => vi.fn()),
    matrixUserId: vi.fn(),
    forget: vi.fn(),
  }));
  return { ...mod, chatViewSessions: spies.chatViewSessions };
});

vi.mock("../company-project-source-checkpoint.ts", async (original) => {
  const mod = await original<typeof import("../company-project-source-checkpoint.ts")>();
  spies.readProjectSourceCheckpoint.mockImplementation(async () => ({ streamPosition: 42, token: "s42" }));
  return { ...mod, readProjectSourceCheckpoint: spies.readProjectSourceCheckpoint };
});

vi.mock("../company-verified-event", async (original) => {
  const mod = await original<typeof import("../company-verified-event")>();
  spies.companyBoardEvidenceVerifier.mockImplementation(() => vi.fn(async () => ({ verified: true })));
  return { ...mod, companyBoardEvidenceVerifier: spies.companyBoardEvidenceVerifier };
});

vi.mock("../supabase/service", () => ({
  createServiceRoleClient: spies.supabaseClient,
}));

import {
  handleAccountDeletion,
  handleDriveShares,
  handleHostChatMemory,
  handleHostFiles,
  handleHostGoogle,
  handleHostMatrixToken,
  handleHostWorkBundle,
  handleHostWorkEnrollments,
  handleHostWorkSubscriptions,
  handleMatrixBrowserDomain,
  handleMatrixChatMemory,
  handleMatrixCloudController,
  handleMatrixCompanyHost,
  handleMatrixCompanyHostBinding,
  handleMatrixCompanyWork,
  handleMatrixContacts,
  handleMatrixDomain,
  handleMatrixWorkPhone,
  handleOwnerChatsMcp,
} from "../matrix-domain-server";

const SECRETS = {
  introspection: "SECRET_INTROSPECTION_SENTINEL_11111111111111",
  operator: "SECRET_OPERATOR_SENTINEL_222222222222222222",
  adminAccess: "SECRET_ADMIN_ACCESS_SENTINEL_33333333333333",
  roomVerifier: "SECRET_ROOM_VERIFIER_SENTINEL_4444444444444",
  deletionToken: "SECRET_DELETION_TOKEN_SENTINEL_555555555555",
  driveShareKey: "SECRET_DRIVE_SHARE_KEY_SENTINEL_6666666666666",
} as const;

function stubConfiguredEnv(overrides: Record<string, string> = {}) {
  const defaults: Record<string, string> = {
    ATUM_MATRIX_DOMAIN_ENABLED: "true",
    ATUM_MATRIX_ISSUER: "https://mas.example/",
    ATUM_MATRIX_NATIVE_CLIENT_ID: "native",
    ATUM_MATRIX_INTROSPECTION_CLIENT_ID: "reader",
    ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET: SECRETS.introspection,
    ATUM_MATRIX_OPERATOR_CLIENT_ID: "operator",
    ATUM_MATRIX_OPERATOR_CLIENT_SECRET: SECRETS.operator,
    ATUM_MATRIX_ADMIN_BASE_URL: "https://admin.example/",
    ATUM_MATRIX_ADMIN_ACCESS_CLIENT_ID: "admin-access-id",
    ATUM_MATRIX_ADMIN_ACCESS_CLIENT_SECRET: SECRETS.adminAccess,
    ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN: SECRETS.roomVerifier,
    ATUM_ACCOUNT_DELETION_SYNAPSE_ADMIN_TOKEN: SECRETS.deletionToken,
    ATUM_MATRIX_BROWSER_CLIENT_ID: "browser-domain",
    ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: "browser-matrix",
    ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID: "drive-companion",
    ATUM_MATRIX_BROWSER_ORIGINS: '["https://web.atum.test"]',
    ATUM_ACCOUNT_DELETION_ENABLED: "true",
    ATUM_IDENTITY_FORWARD_ENABLED: "true",
    ATUM_DRIVE_SHARE_METADATA_KEY: SECRETS.driveShareKey,
    ATUM_DRIVE_SHARE_ORIGIN: "https://drive.example/",
    ATUM_MATRIX_CONTACTS_ENABLED: "true",
    ATUM_CHAT_MEMORY_ENABLED: "true",
  };
  for (const [key, value] of Object.entries({ ...defaults, ...overrides })) {
    vi.stubEnv(key, value);
  }
}

function makeServices(): ConnectionServices {
  return { authenticateSupervisor: vi.fn() } as unknown as ConnectionServices;
}

afterEach(async () => {
  vi.unstubAllEnvs();
  vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "false");
  vi.stubEnv("ATUM_IDENTITY_FORWARD_ENABLED", "false");
  await handleMatrixDomain(new Request("https://api.example/api/matrix/v1/me"), "me");
  await handleDriveShares(
    new Request("https://api.example/api/matrix/v1/drive/shares", {
      headers: { authorization: "Bearer tok", [IDENTITY_FORWARD_WIRE_HEADER]: IDENTITY_FORWARD_WIRE },
    }),
    "list",
  );
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
  for (const spy of Object.values(spies)) spy.mockClear();
  spies.matrixCloudController.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  spies.companyHostRoute.mockImplementation(() => vi.fn(async () => Response.json({ ok: true })));
  spies.chatViewSessions.mockImplementation(() => ({
    http: vi.fn(() => vi.fn()),
    matrixUserId: vi.fn(),
    forget: vi.fn(),
  }));
});

describe("matrix-domain-server hot-path caching", () => {
  it("reuses parsed config, MAS client, and route handlers across repeated requests with unchanged env", async () => {
    stubConfiguredEnv();
    const services = makeServices();
    vi.spyOn(connectionRegistry, "connectionServices").mockReturnValue(services);

    const req = () => new Request("https://api.example/api/matrix/v1/me", { headers: { authorization: "Bearer tok" } });
    const browserReq = () => new Request("https://api.example/api/matrix/web/v1/me", {
      headers: { authorization: "Bearer tok", origin: "https://web.atum.test" },
    });
    const driveReq = () => new Request("https://api.example/api/matrix/v1/drive/shares", {
      headers: { authorization: "Bearer tok", [IDENTITY_FORWARD_WIRE_HEADER]: IDENTITY_FORWARD_WIRE },
    });

    // Warm + repeat across authority-scoped routes
    expect((await handleMatrixDomain(req(), "me")).status).toBe(200);
    expect((await handleMatrixDomain(req(), "me")).status).toBe(200);
    expect((await handleMatrixBrowserDomain(browserReq(), "me")).status).toBe(200);
    expect((await handleMatrixBrowserDomain(browserReq(), "me")).status).toBe(200);
    expect((await handleAccountDeletion(req())).status).toBe(200);
    expect((await handleAccountDeletion(req())).status).toBe(200);
    expect((await handleDriveShares(driveReq(), "list")).status).toBe(200);
    expect((await handleDriveShares(driveReq(), "list")).status).toBe(200);
    expect((await handleMatrixContacts(req(), "collection")).status).toBe(200);
    expect((await handleMatrixContacts(req(), "collection")).status).toBe(200);
    expect((await handleOwnerChatsMcp(req())).status).toBe(200);
    expect((await handleOwnerChatsMcp(req())).status).toBe(200);
    expect((await handleMatrixWorkPhone(req(), { kind: "registration" })).status).toBe(200);
    expect((await handleMatrixWorkPhone(req(), { kind: "registration" })).status).toBe(200);
    expect((await handleMatrixCompanyWork(req(), { kind: "summary", companyId: "00000000-0000-4000-8000-000000000001" })).status).toBe(200);
    expect((await handleMatrixCompanyWork(req(), { kind: "summary", companyId: "00000000-0000-4000-8000-000000000001" })).status).toBe(200);
    expect((await handleMatrixChatMemory(req())).status).toBe(200);
    expect((await handleMatrixChatMemory(req())).status).toBe(200);
    expect((await handleHostChatMemory(req(), ["list"])).status).toBe(200);
    expect((await handleHostChatMemory(req(), ["list"])).status).toBe(200);

    // Warm + repeat across service-scoped host routes (including OpenCode-Go true/false slots)
    expect((await handleHostGoogle(req())).status).toBe(200);
    expect((await handleHostGoogle(req())).status).toBe(200);
    expect((await handleHostFiles(req())).status).toBe(200);
    expect((await handleHostFiles(req())).status).toBe(200);
    expect((await handleHostWorkSubscriptions(req())).status).toBe(200);
    expect((await handleHostWorkSubscriptions(req())).status).toBe(200);
    const goReq = () => new Request("https://api.example/api/matrix/v1/cloud/host/work-subscriptions", {
      headers: { [WORK_RELAY_OPENCODE_GO_HEADER]: "1" },
    });
    expect((await handleHostWorkSubscriptions(goReq())).status).toBe(200);
    expect((await handleHostWorkSubscriptions(goReq())).status).toBe(200);
    expect((await handleHostWorkBundle(req())).status).toBe(200);
    expect((await handleHostWorkBundle(req())).status).toBe(200);
    expect((await handleHostWorkBundle(goReq())).status).toBe(200);
    expect((await handleHostWorkBundle(goReq())).status).toBe(200);

    expect(spies.matrixAuthorityConfig).toHaveBeenCalledTimes(1);
    expect(spies.masAuthority).toHaveBeenCalledTimes(1);
    expect(spies.matrixDomainHandler).toHaveBeenCalledTimes(2); // 1 native + 1 browser
    expect(spies.accountDeletionHandler).toHaveBeenCalledTimes(1);
    expect(spies.driveShareStorageConfig).toHaveBeenCalledTimes(1);
    expect(spies.matrixDriveShares).toHaveBeenCalledTimes(1);
    expect(spies.matrixContacts).toHaveBeenCalledTimes(1);
    expect(spies.ownerChatsMcp).toHaveBeenCalledTimes(1);
    expect(spies.matrixWorkPhone).toHaveBeenCalledTimes(1);
    expect(spies.matrixCompanyWork).toHaveBeenCalledTimes(1);
    expect(spies.matrixChatMemory).toHaveBeenCalledTimes(1);
    expect(spies.hostChatMemory).toHaveBeenCalledTimes(1);
    expect(spies.hostGoogle).toHaveBeenCalledTimes(1);
    expect(spies.hostFiles).toHaveBeenCalledTimes(1);
    expect(spies.hostWorkSubscriptions).toHaveBeenCalledTimes(2); // false + true
    expect(spies.hostWorkBundle).toHaveBeenCalledTimes(2); // false + true
  });

  it("immediately invalidates and rebuilds when any authority, drive-share, or service dependency rotates", async () => {
    stubConfiguredEnv();
    const servicesA = makeServices();
    const servicesB = makeServices();
    const connSpy = vi.spyOn(connectionRegistry, "connectionServices").mockReturnValue(servicesA);
    const req = () => new Request("https://api.example/api/matrix/v1/me", { headers: { authorization: "Bearer tok" } });
    const driveReq = () => new Request("https://api.example/api/matrix/v1/drive/shares", {
      headers: { authorization: "Bearer tok", [IDENTITY_FORWARD_WIRE_HEADER]: IDENTITY_FORWARD_WIRE },
    });

    await handleMatrixDomain(req(), "me");
    await handleMatrixContacts(req(), "collection");
    await handleHostChatMemory(req(), ["list"]);
    await handleDriveShares(driveReq(), "list");
    await handleHostGoogle(req());

    expect(spies.matrixAuthorityConfig).toHaveBeenCalledTimes(1);
    expect(spies.masAuthority).toHaveBeenCalledTimes(1);
    expect(spies.matrixContacts).toHaveBeenCalledTimes(1);
    expect(spies.hostChatMemory).toHaveBeenCalledTimes(1);
    expect(spies.matrixDriveShares).toHaveBeenCalledTimes(1);
    expect(spies.hostGoogle).toHaveBeenCalledTimes(1);

    // 1. Rotating a secret env var invalidates authority config, MAS client, and every MAS-scoped handler.
    vi.stubEnv("ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET", "ROTATED_INTROSPECTION_SECRET_99999999999999");
    await handleMatrixDomain(req(), "me");
    await handleMatrixContacts(req(), "collection");
    await handleHostChatMemory(req(), ["list"]);
    expect(spies.matrixAuthorityConfig).toHaveBeenCalledTimes(2);
    expect(spies.masAuthority).toHaveBeenCalledTimes(2);
    expect(spies.matrixDomainHandler).toHaveBeenCalledTimes(2);
    expect(spies.matrixContacts).toHaveBeenCalledTimes(2);
    expect(spies.hostChatMemory).toHaveBeenCalledTimes(2);

    // 2. Rotating drive-share key invalidates drive-share storage & handler without rebuilding MAS.
    vi.stubEnv("ATUM_DRIVE_SHARE_METADATA_KEY", "ROTATED_DRIVE_SHARE_KEY_888888888888888888888");
    await handleDriveShares(driveReq(), "list");
    expect(spies.driveShareStorageConfig).toHaveBeenCalledTimes(2);
    expect(spies.matrixDriveShares).toHaveBeenCalledTimes(2);
    expect(spies.masAuthority).toHaveBeenCalledTimes(2);

    // 3. Swapping registered ConnectionServices invalidates host handlers without rebuilding MAS.
    connSpy.mockReturnValue(servicesB);
    await handleHostGoogle(req());
    await handleHostChatMemory(req(), ["list"]);
    expect(spies.hostGoogle).toHaveBeenCalledTimes(2);
    expect(spies.hostChatMemory).toHaveBeenCalledTimes(3);
    expect(spies.masAuthority).toHaveBeenCalledTimes(2);

    // 4. Disabling domain immediately fails closed and drops cached MAS/handlers.
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "false");
    expect((await handleMatrixDomain(req(), "me")).status).toBe(503);
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "true");
    expect((await handleMatrixDomain(req(), "me")).status).toBe(200);
    expect(spies.masAuthority).toHaveBeenCalledTimes(3);
    expect(spies.matrixDomainHandler).toHaveBeenCalledTimes(3);
  });

  it("fails closed on a malformed platform signer after warmup and recovers on repair", async () => {
    stubConfiguredEnv();
    const request = () => handleMatrixDomain(new Request("https://api.example/api/matrix/v1/me"), "me");
    for (const key of ["ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID", "ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY"]) {
      vi.stubEnv(key, undefined);
    }
    expect((await request()).status).toBe(200);
    vi.stubEnv("ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID", "invalid");
    expect((await request()).status).toBe(503);
    vi.stubEnv("ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID", undefined);
    expect((await request()).status).toBe(200);
    vi.stubEnv("ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY", "invalid");
    expect((await request()).status).toBe(503);
    vi.stubEnv("ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY", undefined);
    expect((await request()).status).toBe(200);
    expect(spies.masAuthority).toHaveBeenCalledTimes(1);
  });

  it("does not keep revoked custody in warmed host handlers when process.env is replaced", async () => {
    stubConfiguredEnv({ ATUM_COMPANY_S2_RUNTIME_ENABLED: "false", ATUM_PROVIDER_CONNECTION_SEALING_KEY: "fixture" });
    vi.spyOn(connectionRegistry, "connectionServices").mockReturnValue(makeServices());
    vi.spyOn(hermes, "hermesMatrixToken").mockImplementation((_rpc, env) =>
      async () => ({ available: !!env?.ATUM_PROVIDER_CONNECTION_SEALING_KEY }));
    vi.spyOn(work, "workAgentEnrollments").mockImplementation((_rpc, env) =>
      async () => ({ enrollments: env.ATUM_PROVIDER_CONNECTION_SEALING_KEY ? [1] : [] }));
    const enrollmentRoute = vi.spyOn(hostWorkRoutes, "hostWork").mockImplementation(deps =>
      async () => Response.json(await deps.enrollments("test")));
    const read = async () => {
      const request = new Request("https://api.example/");
      await handleHostMatrixToken(request);
      const token = await spies.hostGoogle.mock.calls.at(-1)![0].hostToken("test");
      const result = await (await handleHostWorkEnrollments(request)).json();
      return [token.available, result.enrollments.length];
    };
    const original = process.env;
    try {
      expect(await read()).toEqual([true, 1]);
      process.env = { ...original, ATUM_PROVIDER_CONNECTION_SEALING_KEY: undefined };
      expect(await read()).toEqual([false, 0]);
      expect(enrollmentRoute).toHaveBeenCalledTimes(1);
    } finally {
      process.env = original;
    }
  });

  it("never serializes secrets into cache keys or logs", async () => {
    stubConfiguredEnv();
    const services = makeServices();
    vi.spyOn(connectionRegistry, "connectionServices").mockReturnValue(services);

    const realStringify = JSON.stringify;
    const stringifiedPayloads: string[] = [];
    const stringifySpy = vi.spyOn(JSON, "stringify").mockImplementation((...args: Parameters<typeof JSON.stringify>) => {
      const output = realStringify(...args);
      if (typeof output === "string") stringifiedPayloads.push(output);
      return output;
    });
    const logPayloads: string[] = [];
    const captureLog = (...args: unknown[]) => {
      logPayloads.push(args.map(a => (typeof a === "string" ? a : String(a))).join(" "));
    };
    vi.spyOn(console, "log").mockImplementation(captureLog);
    vi.spyOn(console, "warn").mockImplementation(captureLog);
    vi.spyOn(console, "error").mockImplementation(captureLog);

    const req = () => new Request("https://api.example/api/matrix/v1/me", { headers: { authorization: "Bearer tok" } });
    const browserReq = () => new Request("https://api.example/api/matrix/web/v1/me", {
      headers: { authorization: "Bearer tok", origin: "https://web.atum.test" },
    });
    const driveReq = () => new Request("https://api.example/api/matrix/v1/drive/shares", {
      headers: { authorization: "Bearer tok", [IDENTITY_FORWARD_WIRE_HEADER]: IDENTITY_FORWARD_WIRE },
    });

    // Cold + warm + rotated calls
    await handleMatrixDomain(req(), "me");
    await handleMatrixDomain(req(), "me");
    await handleMatrixBrowserDomain(browserReq(), "me");
    await handleAccountDeletion(req());
    await handleDriveShares(driveReq(), "list");
    await handleMatrixContacts(req(), "collection");
    await handleHostGoogle(req());

    vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_SECRET", "ROTATED_OPERATOR_SECRET_7777777777777777777");
    await handleMatrixDomain(req(), "me");

    stringifySpy.mockRestore();
    const allCaptured = [...stringifiedPayloads, ...logPayloads].join("\n");
    for (const secret of [...Object.values(SECRETS), "ROTATED_OPERATOR_SECRET_7777777777777777777"]) {
      expect(allCaptured).not.toContain(secret);
    }
  });

  it("evicts cached named identities on native and browser handlers when account deletion fences a user", async () => {
    stubConfiguredEnv();
    const nativeHandler = vi.fn(async () => Response.json({ ok: true }));
    const browserHandler = vi.fn(async () => Response.json({ ok: true }));
    spies.matrixDomainHandler
      .mockImplementationOnce(() => nativeHandler)
      .mockImplementationOnce(() => browserHandler);
    spies.invalidateMatrixDomainNamedIdentity.mockClear();

    let capturedFence: ((issuer: string, subject: string) => Promise<void>) | undefined;
    spies.accountDeletionHandler.mockImplementationOnce((deps: { fenceMatrix: (issuer: string, subject: string) => Promise<void> }) => {
      capturedFence = deps.fenceMatrix;
      return vi.fn(async () => Response.json({ ok: true }));
    });

    const req = () => new Request("https://api.example/api/matrix/v1/me", { headers: { authorization: "Bearer tok" } });
    const browserReq = () => new Request("https://api.example/api/matrix/web/v1/me", {
      headers: { authorization: "Bearer tok", origin: "https://web.atum.test" },
    });
    await handleMatrixDomain(req(), "me");
    await handleMatrixBrowserDomain(browserReq(), "me");
    await handleAccountDeletion(req());

    expect(capturedFence).toBeDefined();
    await capturedFence!("https://mas.example/", "deleted-subject");
    expect(spies.invalidateMatrixDomainNamedIdentity).toHaveBeenCalledWith(nativeHandler, "https://mas.example/", "deleted-subject");
    expect(spies.invalidateMatrixDomainNamedIdentity).toHaveBeenCalledWith(browserHandler, "https://mas.example/", "deleted-subject");
  });

  it("caches matrixCloudController keyed by DOMAIN_SIGNER_ENV_KEYS and clears on signer change or clearMasHandlers", async () => {
    stubConfiguredEnv();
    for (const key of ["ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID", "ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY"]) {
      vi.stubEnv(key, undefined);
    }
    const call = () => handleMatrixCloudController(
      new Request("https://api.example/api/matrix/v1/cloud/controller/assignments"),
      ["assignments"],
    );

    expect((await call()).status).toBe(200);
    expect((await call()).status).toBe(200);
    expect(spies.matrixCloudController).toHaveBeenCalledTimes(1);
    expect(spies.masAuthority).toHaveBeenCalledTimes(1);

    // Malformed signer env invalidates cloudController without rebuilding MAS and fails closed.
    vi.stubEnv("ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID", "invalid");
    expect((await call()).status).toBe(503);
    vi.stubEnv("ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID", undefined);
    expect((await call()).status).toBe(200);
    expect(spies.matrixCloudController).toHaveBeenCalledTimes(2);
    expect(spies.masAuthority).toHaveBeenCalledTimes(1);

    // Rotating a MAS secret triggers clearMasHandlers() and rebuilds cloudController.
    vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_SECRET", "ROTATED_OPERATOR_SECRET_CLOUD_CTRL_1111111111");
    expect((await call()).status).toBe(200);
    expect((await call()).status).toBe(200);
    expect(spies.matrixCloudController).toHaveBeenCalledTimes(3);
    expect(spies.masAuthority).toHaveBeenCalledTimes(2);
  });

  it("caches companyHostRoute per mode, caches bridge config by (path, mtimeMs), shares chatViewSessions, and binds per-request evidence", async () => {
    stubConfiguredEnv({ ATUM_MATRIX_HOMESERVER_URL: "https://chat.example/" });
    const rpc = vi.fn(async (name: string) => {
      if (name === "company_host_checkpoint") {
        return {
          data: {
            roomId: "!proj:example",
            readerUserId: "@agent:example",
            principal: "17100000-0000-4000-8000-0000000000aa",
            issuer: "https://mas.example/",
            masUser: "AGENT01",
          },
          error: null,
        };
      }
      return { data: {}, error: null };
    });
    spies.supabaseClient.mockReturnValue({ schema: () => ({ rpc }) });

    const capturedDeps: Record<string, any> = {};
    const observedSources: unknown[] = [];
    const verifyFn = vi.fn(async (_payload: unknown, _auth: unknown, source?: unknown) => {
      observedSources.push(source);
      return { verified: true };
    });
    spies.companyBoardEvidenceVerifier.mockImplementation(() => verifyFn);
    spies.companyHostRoute.mockImplementation((deps: any, mode: string) => {
      capturedDeps[mode] = deps;
      return vi.fn(async (req: Request) => {
        if (req.headers.get("x-test-verify") === "1") {
          await Promise.resolve();
          await deps.verifyEvidence(
            {
              binding: { agent: "17100000-0000-4000-8000-0000000000aa" },
              processCredentialId: "a".repeat(64),
              source: { kind: "owner_turn", room: "!r:example", event: "$e1" },
              call: { payload: {} },
            },
            "cred-1",
          );
        }
        return Response.json({ ok: true, mode });
      });
    });

    const req = (headers: Record<string, string> = {}) =>
      new Request("https://api.example/api/matrix/v1/cloud/host/company", { method: "POST", headers });

    // Warm the shared MAS client first so route caching stays pinned to the active MAS scope.
    expect((await handleMatrixDomain(req(), "me")).status).toBe(200);

    // Route cache hit per mode + distinct modes cached independently.
    expect((await handleMatrixCompanyHost(req())).status).toBe(200);
    expect((await handleMatrixCompanyHost(req())).status).toBe(200);
    expect((await handleMatrixCompanyHostBinding(req())).status).toBe(200);
    expect((await handleMatrixCompanyHostBinding(req())).status).toBe(200);
    expect(spies.companyHostRoute).toHaveBeenCalledTimes(2);

    // Per-request AsyncLocalStorage binding ensures cached execute route sees current request headers.
    await Promise.all([
      handleMatrixCompanyHost(req({ "x-test-verify": "1" })),
      handleMatrixCompanyHost(req({ "x-test-verify": "1", "x-atum-company-task-source": "{}" })),
    ]);
    expect(observedSources).toEqual([undefined, { kind: "owner_turn", room: "!r:example", event: "$e1" }]);

    // Bridge config caching by (path, mtimeMs, size) without sync reads + invalidation on change/error/clear.
    const dir = mkdtempSync(join(tmpdir(), "atum-bridge-cache-"));
    const cfgPath = join(dir, "bridge.json");
    const computerA = "17100000-0000-4000-8000-000000000001";
    const computerB = "17100000-0000-4000-8000-000000000002";
    const incarnation = "17100000-0000-4000-8000-000000000003";
    const owner = "17100000-0000-4000-8000-000000000004";
    const digest = createHash("sha256").update("host-secret").digest("hex");
    spies.readFile.mockClear();
    try {
      writeFileSync(cfgPath, JSON.stringify({ enrollments: [{ computer: computerA, incarnation, digest, owners: [owner] }] }), "utf8");
      vi.stubEnv("ATUM_HOST_BRIDGE_CONFIG", cfgPath);

      const first = await capturedDeps.execute.enrollments(false);
      const second = await capturedDeps.execute.enrollments(false);
      expect(first).toEqual([{ computer: computerA, incarnation, digest, owners: [owner] }]);
      expect(second).toBe(first);
      expect(spies.readFile).toHaveBeenCalledTimes(1);

      // Update file content + bump mtime -> invalidates and re-reads.
      writeFileSync(cfgPath, JSON.stringify({ enrollments: [{ computer: computerB, incarnation, digest, owners: [owner] }] }), "utf8");
      const future = new Date(Date.now() + 5_000);
      utimesSync(cfgPath, future, future);
      const updated = await capturedDeps.execute.enrollments(false);
      expect(updated).toEqual([{ computer: computerB, incarnation, digest, owners: [owner] }]);
      expect(spies.readFile).toHaveBeenCalledTimes(2);

      // An atomic replacement can revoke a host while preserving size and mtime.
      const replacement = join(dir, "replacement.json");
      writeFileSync(replacement, JSON.stringify({ enrollments: first }), "utf8");
      utimesSync(replacement, future, future);
      renameSync(replacement, cfgPath);
      expect(await capturedDeps.execute.enrollments(false)).toEqual(first);

      // Stat/read error clears cache and rejects cleanly instead of serving stale enrollments.
      rmSync(cfgPath, { force: true });
      await expect(capturedDeps.execute.enrollments(false)).rejects.toThrow();

      // Re-create file and verify clearMasHandlers() resets cached routes, bridge config, and chatViewSessions.
      writeFileSync(cfgPath, JSON.stringify({ enrollments: [{ computer: computerA, incarnation, digest, owners: [owner] }] }), "utf8");
      await capturedDeps.execute.enrollments(false);
      expect(spies.readFile).toHaveBeenCalledTimes(4);

      // Shared chatViewSessions across repeated refreshCheckpoint calls.
      const checkpointInput = { binding: { agent: "17100000-0000-4000-8000-0000000000aa" } };
      await capturedDeps.execute.refreshCheckpoint(checkpointInput, "cred-1");
      await capturedDeps.execute.refreshCheckpoint(checkpointInput, "cred-1");
      expect(spies.chatViewSessions).toHaveBeenCalledTimes(1);

      // Homeserver URL change rebuilds checkpoint chatViewSessions.
      vi.stubEnv("ATUM_MATRIX_HOMESERVER_URL", "https://chat-next.example/");
      await capturedDeps.execute.refreshCheckpoint(checkpointInput, "cred-1");
      expect(spies.chatViewSessions).toHaveBeenCalledTimes(2);

      // clearMasHandlers() (triggered by disabling domain) drops cached companyHost routes, bridge config, and sessions.
      vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "false");
      expect((await handleMatrixDomain(req(), "me")).status).toBe(503);
      vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "true");
      expect((await handleMatrixCompanyHost(req())).status).toBe(200);
      expect(spies.companyHostRoute).toHaveBeenCalledTimes(3);
      await capturedDeps.execute.enrollments(false);
      expect(spies.readFile).toHaveBeenCalledTimes(5);
      await capturedDeps.execute.refreshCheckpoint(checkpointInput, "cred-1");
      expect(spies.chatViewSessions).toHaveBeenCalledTimes(3);
      const pending = capturedDeps.execute.refreshCheckpoint(checkpointInput, "cred-1");
      vi.stubEnv("ATUM_MATRIX_OPERATOR_CLIENT_SECRET", "ROTATED_OPERATOR_SECRET_CHECKPOINT_11111");
      await expect(pending).rejects.toThrow();
      expect(spies.chatViewSessions).toHaveBeenCalledTimes(3);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

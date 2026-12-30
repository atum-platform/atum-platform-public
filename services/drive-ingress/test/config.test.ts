import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { FIRST_PARTY_CLIENT_IDS, driveIngressConfig } from "../src/ingress.ts";
import { driveProvisionConfig } from "../src/provision.ts";

const env = {
  ATUM_DRIVE_MAS_ISSUER: "https://authority.test/",
  ATUM_DRIVE_COMPANION_CLIENT_ID: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
  ATUM_DRIVE_IOS_CLIENT_ID: "01M4SYXQ8KGGTZFVC9F484ZAA6",
  ATUM_DRIVE_INTROSPECTION_CLIENT_ID: "introspection-client",
  ATUM_DRIVE_INTROSPECTION_CLIENT_SECRET: "fixture-secret",
  ATUM_MATRIX_NATIVE_CLIENT_ID: "native-client",
  ATUM_MATRIX_OPERATOR_CLIENT_ID: "operator-client",
  ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: "ios-matrix-client",
  ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: "ios-domain-client",
  ATUM_MATRIX_BROWSER_CLIENT_ID: "browser-domain-client",
  ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: "browser-matrix-client",
  ATUM_DRIVE_OPENCLOUD_ORIGIN: "http://opencloud:9200/",
  ATUM_DRIVE_PUBLIC_ORIGIN: "https://drive.test/",
  ATUM_DRIVE_OPENCLOUD_TRANSFER_ORIGIN: "http://127.0.0.1:9140/",
  ATUM_DRIVE_SUPABASE_URL: "https://platform.test/",
  ATUM_DRIVE_SUPABASE_SERVICE_ROLE_KEY: "fixture-key",
  ATUM_DRIVE_SUPABASE_API_KEY: "public-api-key",
  ATUM_DRIVE_AUTHORITY_TOKEN: `header.${Buffer.from(JSON.stringify({role:"atum_drive_ingress",exp:Date.now()/1000+300})).toString("base64url")}.fixture-signature`,
  ATUM_DRIVE_ALLOWED_SUBJECTS: "everyone",
  ATUM_DRIVE_GRAPH_ORIGIN: "http://127.0.0.1:9120/",
  ATUM_DRIVE_CS3_GATEWAY_URL: "http://127.0.0.1:9142/",
  ATUM_DRIVE_SERVICE_ACCOUNT_ID: "service-id",
  ATUM_DRIVE_SERVICE_ACCOUNT_SECRET: "fixture-secret",
  ATUM_DRIVE_MACHINE_AUTH_KEY: "fixture-machine-key",
};

test("Drive startup refuses either accepted audience shared with any other MAS client", () => {
  assert.equal(driveIngressConfig(env).openCloudOrigin, env.ATUM_DRIVE_OPENCLOUD_ORIGIN);
  assert.equal(driveIngressConfig(env).iosDriveClientId, env.ATUM_DRIVE_IOS_CLIENT_ID);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_IOS_CLIENT_ID: "" }), /missing_/);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_IOS_CLIENT_ID: "not-a-ulid" }), /invalid_drive_client/);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_IOS_CLIENT_ID: env.ATUM_DRIVE_COMPANION_CLIENT_ID }), /invalid_drive_client/);
  for (const key of ["ATUM_DRIVE_INTROSPECTION_CLIENT_ID", "ATUM_MATRIX_NATIVE_CLIENT_ID", "ATUM_MATRIX_OPERATOR_CLIENT_ID",
    "ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", "ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", "ATUM_MATRIX_BROWSER_CLIENT_ID", "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID"]) {
    assert.throws(() => driveIngressConfig({ ...env, [key]: env.ATUM_DRIVE_COMPANION_CLIENT_ID }), /invalid_drive_client/);
    assert.throws(() => driveIngressConfig({ ...env, [key]: env.ATUM_DRIVE_IOS_CLIENT_ID }), /invalid_drive_client/);
    assert.throws(() => driveIngressConfig({ ...env, [key]: "" }), /missing_/);
  }
  // The clients every realm has are required; the browser clients only once a realm has them.
  for (const key of ["ATUM_DRIVE_INTROSPECTION_CLIENT_ID", "ATUM_MATRIX_NATIVE_CLIENT_ID", "ATUM_MATRIX_OPERATOR_CLIENT_ID",
    "ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", "ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID"])
    assert.throws(() => driveIngressConfig({ ...env, [key]: undefined }), /missing_/);
  const { ATUM_MATRIX_BROWSER_CLIENT_ID: _browser, ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: _browserMatrix, ...withoutBrowser } = env;
  assert.equal(driveIngressConfig(withoutBrowser).companionClientId, env.ATUM_DRIVE_COMPANION_CLIENT_ID);
  assert.throws(() => driveIngressConfig({ ...withoutBrowser, ATUM_MATRIX_OPERATOR_CLIENT_ID: env.ATUM_DRIVE_COMPANION_CLIENT_ID }), /invalid_drive_client/);
  const { ATUM_DRIVE_IOS_CLIENT_ID: _iosDrive, ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: _iosMatrix,
    ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: _iosDomain, ...desktopOnly } = withoutBrowser;
  assert.equal(driveIngressConfig(desktopOnly).iosDriveClientId, undefined, "unset is the phone-only kill switch");
});

test("the Mac app's account client is an explicit, optional Drive audience; the unset line is its kill switch", () => {
  const app = "01J00000000000000000000003";
  assert.equal(driveIngressConfig(env).appClientId, undefined, "unset: only the engine's and the phone's audiences");
  const withApp = { ...env, ATUM_DRIVE_APP_CLIENT_ID: app };
  assert.equal(driveIngressConfig(withApp).appClientId, app);
  assert.equal(driveIngressConfig(withApp).companionClientId, env.ATUM_DRIVE_COMPANION_CLIENT_ID, "the engine's audience stays");
  assert.equal(driveIngressConfig(withApp).iosDriveClientId, env.ATUM_DRIVE_IOS_CLIENT_ID, "the phone's audience stays");
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_APP_CLIENT_ID: "" }), /missing_/);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_APP_CLIENT_ID: " 01J00000000000000000000003" }), /missing_/);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_APP_CLIENT_ID: "not-a-ulid" }), /invalid_drive_client/);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_APP_CLIENT_ID: env.ATUM_DRIVE_COMPANION_CLIENT_ID }), /invalid_drive_client/);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_APP_CLIENT_ID: env.ATUM_DRIVE_IOS_CLIENT_ID }), /invalid_drive_client/);
  // Set equal to any other client of the same MAS (the Mac's chat client above all), it stops the ingress.
  for (const key of ["ATUM_DRIVE_INTROSPECTION_CLIENT_ID", "ATUM_MATRIX_NATIVE_CLIENT_ID", "ATUM_MATRIX_OPERATOR_CLIENT_ID",
    "ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", "ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", "ATUM_MATRIX_BROWSER_CLIENT_ID", "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID"])
    assert.throws(() => driveIngressConfig({ ...withApp, [key]: app }), /invalid_drive_client/, key);
  // Without the phone's audience the Mac app's still stands on its own.
  const { ATUM_DRIVE_IOS_CLIENT_ID: _ios, ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: _iosMatrix, ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: _iosDomain, ...noPhone } = withApp;
  assert.equal(driveIngressConfig(noPhone).appClientId, app);
  assert.equal(driveIngressConfig(noPhone).iosDriveClientId, undefined);
});

test("the ingress refuses a broad service-role token or an expired SQL credential at startup", () => {
  for (const claims of [{role:"service_role",exp:Date.now()/1000+300},{role:"atum_drive_ingress",exp:1}]) {
    const token = `header.${Buffer.from(JSON.stringify(claims)).toString("base64url")}.fixture-signature`;
    assert.throws(() => driveIngressConfig({...env,ATUM_DRIVE_AUTHORITY_TOKEN:token}), /invalid_ingress_authority_token/);
  }
});

test("service credentials require HTTPS outside the private OpenCloud network", () => {
  assert.equal(driveProvisionConfig(env).graphOrigin, env.ATUM_DRIVE_GRAPH_ORIGIN);
  const insecure = { ...env, ATUM_DRIVE_SUPABASE_URL: "http://platform.test/" };
  assert.throws(() => driveIngressConfig(insecure), /invalid_supabase_url/);
  assert.throws(() => driveProvisionConfig(insecure), /invalid_supabase_url/);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_PUBLIC_ORIGIN: "http://drive.test/" }), /invalid_public_origin/);
  assert.throws(() => driveIngressConfig({ ...env, ATUM_DRIVE_OPENCLOUD_TRANSFER_ORIGIN: "http://127.0.0.1:9140/data" }), /invalid_drive_origin/);
});

test("the company-file broker takes the ingress-role credential only as a pair, and only with company files on", () => {
  const files = { ...env, ATUM_DRIVE_COMPANY_SPACE_QUOTA_BYTES: "1073741824", ATUM_DRIVE_COMPANY_FILES_PORT: "21891",
    ATUM_DRIVE_COMPANY_CUSTODIAN_USERNAME: "ATUMDRIVECUSTODIAN", ATUM_DRIVE_GRAPH_APPLICATION_ID: "71000000-0000-4000-8000-00000000a001" };
  assert.equal(driveProvisionConfig(files).companyFilesIngress, undefined, "legacy hosts keep working until re-rendered");
  const pair = { ATUM_DRIVE_COMPANY_FILES_API_KEY: "public-api-key", ATUM_DRIVE_COMPANY_FILES_AUTHORITY_TOKEN: env.ATUM_DRIVE_AUTHORITY_TOKEN };
  assert.deepEqual(driveProvisionConfig({ ...files, ...pair }).companyFilesIngress,
    { apiKey: "public-api-key", authorityToken: env.ATUM_DRIVE_AUTHORITY_TOKEN });
  assert.throws(() => driveProvisionConfig({ ...files, ATUM_DRIVE_COMPANY_FILES_API_KEY: "public-api-key" }), /invalid_ATUM_DRIVE_COMPANY_FILES_INGRESS/);
  assert.throws(() => driveProvisionConfig({ ...files, ...pair, ATUM_DRIVE_COMPANY_FILES_API_KEY: "" }), /invalid_ATUM_DRIVE_COMPANY_FILES_INGRESS/);
  assert.throws(() => driveProvisionConfig({ ...env, ...pair }), /invalid_ATUM_DRIVE_COMPANY_FILES_INGRESS/);
});

test("iPhone account audience is explicit, optional and distinct from every other client", () => {
  const phone = "01M4AFFPZJKYKMRFVGWZ1GP3FJ";
  const configured = { ...env, ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: phone,
    ATUM_DRIVE_APP_CLIENT_ID: "01J00000000000000000000003", ATUM_DRIVE_PHONE_ACCOUNT_CLIENT_ID: phone };
  assert.equal(driveIngressConfig(env).phoneAccountClientId, undefined);
  assert.equal(driveIngressConfig(configured).phoneAccountClientId, phone);
  for (const value of ["", " " + phone, "not-a-ulid", env.ATUM_DRIVE_COMPANION_CLIENT_ID, env.ATUM_DRIVE_IOS_CLIENT_ID])
    assert.throws(() => driveIngressConfig({ ...configured, ATUM_DRIVE_PHONE_ACCOUNT_CLIENT_ID: value }));
  for (const key of ["ATUM_DRIVE_COMPANION_CLIENT_ID", "ATUM_DRIVE_IOS_CLIENT_ID", "ATUM_DRIVE_APP_CLIENT_ID",
    "ATUM_DRIVE_INTROSPECTION_CLIENT_ID", "ATUM_MATRIX_NATIVE_CLIENT_ID", "ATUM_MATRIX_OPERATOR_CLIENT_ID",
    "ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", "ATUM_MATRIX_BROWSER_CLIENT_ID", "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID"])
    assert.throws(() => driveIngressConfig({ ...configured, [key]: phone }), /invalid_drive_client/, key);
  assert.throws(() => driveIngressConfig({ ...configured, ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: undefined }), /missing_/);
  assert.throws(() => driveIngressConfig({ ...configured, ATUM_DRIVE_PHONE_ACCOUNT_CLIENT_ID: "not-a-ulid",
    ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: "not-a-ulid" }), /invalid_drive_client/);
  assert.equal(driveIngressConfig({ ...configured, ATUM_DRIVE_IOS_CLIENT_ID: undefined }).phoneAccountClientId, phone);
});

test("the combined iPhone, Mac, and Web clients are separate opt-in audiences", () => {
  const iosCombined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  const macCombined = "01M9ASSG4DC6M2K0MTMGDT8JPC";
  const browserCombined = "01M9ASSG4EGJ1WAB2RJX6KEJS1";
  assert.equal(driveIngressConfig(env).iosCombinedClientId, undefined);
  assert.equal(driveIngressConfig(env).macCombinedClientId, undefined);
  assert.equal(driveIngressConfig(env).browserCombinedClientId, undefined);
  for (const key of ["ATUM_MATRIX_IOS_COMBINED_CLIENT_ID", "ATUM_MATRIX_MAC_COMBINED_CLIENT_ID", "ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID"]) {
    assert.deepEqual(driveIngressConfig({ ...env, [key]: "" }), driveIngressConfig(env), key);
    assert.throws(() => driveIngressConfig({ ...env, [key]: " " }), /missing_/, key);
    assert.throws(() => driveIngressConfig({ ...env, [key]: "not-a-ulid" }), /invalid_drive_client/, key);
  }
  const enabled = {
    ...env,
    ATUM_MATRIX_IOS_COMBINED_CLIENT_ID: iosCombined,
    ATUM_MATRIX_MAC_COMBINED_CLIENT_ID: macCombined,
    ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID: browserCombined,
  };
  assert.equal(driveIngressConfig(enabled).iosCombinedClientId, iosCombined);
  assert.equal(driveIngressConfig(enabled).macCombinedClientId, macCombined);
  assert.equal(driveIngressConfig(enabled).browserCombinedClientId, browserCombined);
  assert.throws(() => driveIngressConfig({ ...enabled, ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: iosCombined }), /invalid_drive_client/);
  assert.throws(() => driveIngressConfig({ ...enabled, ATUM_DRIVE_APP_CLIENT_ID: macCombined }), /invalid_drive_client/);
  assert.throws(() => driveIngressConfig({ ...enabled, ATUM_MATRIX_BROWSER_CLIENT_ID: browserCombined }), /invalid_drive_client/);
  assert.throws(() => driveIngressConfig({ ...enabled, ATUM_MATRIX_MAC_COMBINED_CLIENT_ID: iosCombined }), /invalid_drive_client/);
});

test("Drive ingress first-party registry matches deploy/chat/first-party-clients.json and rejects cross-role partial-rollout assignments", () => {
  const registry = JSON.parse(readFileSync(new URL("../../../deploy/chat/first-party-clients.json", import.meta.url), "utf8")) as {
    clients: Array<{ client_id: string; kind: string }>;
  };
  const canonical = Object.fromEntries(registry.clients.map((entry) => [entry.kind, entry.client_id]));
  assert.deepEqual(FIRST_PARTY_CLIENT_IDS, canonical);

  // Strip optional peers so each role is tested in partial-rollout isolation.
  const {
    ATUM_DRIVE_IOS_CLIENT_ID: _iosDrive,
    ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: _iosMatrix,
    ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: _iosDomain,
    ATUM_MATRIX_BROWSER_CLIENT_ID: _browserDomain,
    ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: _browserMatrix,
    ...minimal
  } = env;
  const syntheticCompanion = "01J0000000000000000000C0MP";
  const baseMinimal = { ...minimal, ATUM_DRIVE_COMPANION_CLIENT_ID: syntheticCompanion };

  const roleCases: Array<{
    envKey: string;
    expectedKind: string | null;
    extra?: Record<string, string>;
  }> = [
    { envKey: "ATUM_DRIVE_COMPANION_CLIENT_ID", expectedKind: "drive_engine" },
    { envKey: "ATUM_DRIVE_IOS_CLIENT_ID", expectedKind: "ios_drive", extra: { ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: "ios-matrix-client", ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: "ios-domain-client" } },
    { envKey: "ATUM_DRIVE_APP_CLIENT_ID", expectedKind: "mac_domain" },
    { envKey: "ATUM_MATRIX_IOS_COMBINED_CLIENT_ID", expectedKind: "ios_combined" },
    { envKey: "ATUM_MATRIX_MAC_COMBINED_CLIENT_ID", expectedKind: "mac_combined" },
    { envKey: "ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID", expectedKind: "browser_combined" },
    { envKey: "ATUM_DRIVE_INTROSPECTION_CLIENT_ID", expectedKind: null },
    { envKey: "ATUM_MATRIX_OPERATOR_CLIENT_ID", expectedKind: null },
  ];

  for (const { envKey, expectedKind, extra } of roleCases) {
    for (const { kind, client_id } of registry.clients) {
      const candidate = { ...baseMinimal, ...extra, [envKey]: client_id };
      if (kind === expectedKind) {
        assert.ok(driveIngressConfig(candidate), `${envKey} should accept own registered ${kind}`);
      } else {
        assert.throws(
          () => driveIngressConfig(candidate),
          /invalid_drive_client/,
          `${envKey} must reject ${kind} (${client_id}) even when sibling env vars are unset`,
        );
      }
    }
  }

  // Phone account client must match ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID and cannot be a wrong registered first-party ID.
  for (const { kind, client_id } of registry.clients) {
    const candidate = {
      ...baseMinimal,
      ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: "ios-matrix-client",
      ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: client_id,
      ATUM_DRIVE_PHONE_ACCOUNT_CLIENT_ID: client_id,
    };
    if (kind === "ios_domain") {
      assert.equal(driveIngressConfig(candidate).phoneAccountClientId, client_id);
    } else {
      assert.throws(() => driveIngressConfig(candidate), /invalid_drive_client/, `ATUM_DRIVE_PHONE_ACCOUNT_CLIENT_ID must reject ${kind}`);
    }
  }

  // Synthetic ULIDs still work in partial rollout.
  const syntheticCombined = "01J00000000000000000000MAC";
  assert.equal(driveIngressConfig({ ...baseMinimal, ATUM_MATRIX_MAC_COMBINED_CLIENT_ID: syntheticCombined }).macCombinedClientId, syntheticCombined);
});

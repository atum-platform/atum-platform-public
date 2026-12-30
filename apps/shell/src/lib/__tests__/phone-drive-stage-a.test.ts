// @vitest-environment node
import { readFileSync } from "node:fs";
import { expect, it } from "vitest";
import { introspectedIdentity, MatrixAuthorityError } from "../matrix-authority";
import { matrixCloudDomain } from "../matrix-cloud-domain";
import { IOS_OAUTH_CALLBACK_PATH, appleAppSiteAssociation, iosOAuthCallbackPage } from "../mobile-sign-in";

const nativeFixtures = new URL("../../../../../spec/mobile-native-api/v1/fixtures/", import.meta.url);
const driveFixtures = new URL("../../../../../spec/mobile-drive/v1/fixtures/", import.meta.url);
const registration = (root: URL, file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8")) as {
  client_id: string;
  redirect_uris: string[];
};
const iosMatrixClient = registration(nativeFixtures, "ios-matrix-client.registration.json");
const iosDomainClient = registration(nativeFixtures, "ios-domain-client.registration.json");
const iosDriveClient = registration(driveFixtures, "client-registration.json");
const driveAccount = JSON.parse(readFileSync(new URL("account-active.response.json", driveFixtures), "utf8")) as {
  state: "active";
  serverUrl: string;
};
const issuer = "https://mas.atum.test/";
const owner = { issuer, subject: "ACCOUNT-SUBJECT", principal: "18400000-0000-4000-8000-0000000000a1" };

function token(clientId: string) {
  return { active: true, client_id: clientId, token_type: "access_token", sub: owner.subject, scope: "openid",
    nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 };
}

it("serves the frozen account-scoped Drive bootstrap without identity or company bytes", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = matrixCloudDomain(async (name, args) => {
    calls.push({ name, args });
    return { state: "active" };
  }, { enabled: () => false, driveEnabled: () => true, driveServerUrl: `${driveAccount.serverUrl}/` });

  const response = await handle(owner, new Request("https://api.atum.test/api/matrix/v1/drive/account", {
    method: "POST", headers: { "content-type": "application/json" }, body: "{}",
  }), "drive-account");

  expect(response.status).toBe(200);
  expect(await response.json()).toEqual(driveAccount);
  expect(calls).toEqual([{ name: "drive_mapping_provision_begin", args: {
    p_issuer: owner.issuer, p_subject: owner.subject,
  } }]);
});

it("admits the account grant at Shell and keeps the independent Drive bearer at the Drive origin", () => {
  const admission = { issuer, clientIds: new Set(["MAC-DOMAIN", iosDomainClient.client_id]) };
  expect(introspectedIdentity(token(iosDomainClient.client_id), admission)).toEqual({
    issuer, subject: owner.subject, clientId: iosDomainClient.client_id,
  });
  for (const client of [iosDriveClient.client_id, iosMatrixClient.client_id]) {
    let refusal: unknown;
    try { introspectedIdentity(token(client), admission); }
    catch (error) { refusal = error; }
    expect(refusal).toBeInstanceOf(MatrixAuthorityError);
    expect((refusal as MatrixAuthorityError).status).toBe(401);
  }
});

it("serves one credential-safe callback for the Matrix, account and Drive grants", async () => {
  for (const client of [iosMatrixClient, iosDomainClient, iosDriveClient]) {
    expect(client.redirect_uris).toHaveLength(1);
    expect(new URL(client.redirect_uris[0]!).pathname).toBe(IOS_OAUTH_CALLBACK_PATH);
  }
  const association = JSON.parse(await appleAppSiteAssociation().text()) as {
    applinks: { details: Array<{ components: Array<{ "/": string }> }> };
  };
  expect(association.applinks.details[0]!.components).toContainEqual({ "/": IOS_OAUTH_CALLBACK_PATH });
  const callback = iosOAuthCallbackPage();
  expect(callback.headers.get("cache-control")).toBe("no-store");
  expect(callback.headers.get("referrer-policy")).toBe("no-referrer");
  expect(callback.headers.get("set-cookie")).toBeNull();
});

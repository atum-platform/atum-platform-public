import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  GOOGLE_ACCESS_SCOPES,
  GOOGLE_CONNECTION_CUSTODY_PROFILE,
  GOOGLE_CONNECTION_PROFILE,
  GOOGLE_MANAGED_PLACEHOLDER,
  GOOGLE_TURN_CLIENT_FILE,
  GOOGLE_TURN_CREDENTIAL_MAX_BYTES,
  GOOGLE_TURN_CREDENTIAL_MODE,
  GOOGLE_TURN_TOKEN_FILE,
  GoogleCallbackResultSchema,
  GoogleConnectRequestSchema,
  GoogleConnectResponseSchema,
  GoogleControllerTokenRequestSchema,
  GoogleCustodyVectorsSchema,
  GoogleDisconnectRequestSchema,
  GoogleDisconnectResponseSchema,
  GoogleErrorSchema,
  GoogleHydrateCredentialsSchema,
  GoogleLatchRequestSchema,
  GoogleLatchResponseSchema,
  GoogleOwnerTokenRequestSchema,
  GoogleReadyScopesSchema,
  GoogleStatusResponseSchema,
  GoogleTokenFileSchema,
  GoogleTokenResponseSchema,
  GoogleTurnCredentialVectorsSchema,
  GoogleWireNegativeVectorsSchema,
} from "../src/google-connection.js";

type Parser = { safeParse(value: unknown): { success: boolean } };
interface Fixture { file: string; message?: string; expect: "accept" | "reject" }

const root = new URL("../../../spec/google-connection/v2/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8")) as unknown;
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  contract_id: string;
  version: number;
  parameters: { wire_profile: string; turn_credential_names: number; turn_credential_max_bytes: number };
  types: { google_scope: { enum: string[] }; hydrate_credentials: { required: Record<string, unknown> } };
  fixtures: Fixture[];
};

const schemas: Record<string, Parser> = {
  "google.connect.request": GoogleConnectRequestSchema,
  "google.connect.response": GoogleConnectResponseSchema,
  "google.callback.result": GoogleCallbackResultSchema,
  "google.status.response": GoogleStatusResponseSchema,
  "google.disconnect.request": GoogleDisconnectRequestSchema,
  "google.disconnect.response": GoogleDisconnectResponseSchema,
  "google.owner-token.request": GoogleOwnerTokenRequestSchema,
  "google.controller-token.request": GoogleControllerTokenRequestSchema,
  "google.token.response": GoogleTokenResponseSchema,
  "google.latch.request": GoogleLatchRequestSchema,
  "google.latch.response": GoogleLatchResponseSchema,
  "google.error": GoogleErrorSchema,
  "google.custody.vectors": GoogleCustodyVectorsSchema,
  "google.hydrate.credentials": GoogleHydrateCredentialsSchema,
  "google.turn-credential.vectors": GoogleTurnCredentialVectorsSchema,
  "google.wire-negative.vectors": GoogleWireNegativeVectorsSchema,
  "google.ready-scopes.vectors": GoogleReadyScopesSchema,
};

describe("google-connection/2 protocol mirror", () => {
  it("is the custody document on top of the unchanged /1 wire", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(GOOGLE_CONNECTION_CUSTODY_PROFILE);
    expect(GOOGLE_CONNECTION_PROFILE).toBe(contract.parameters.wire_profile);
  });

  it("mirrors the 13-scope grant and the two turn credential names", () => {
    expect([...GOOGLE_ACCESS_SCOPES]).toEqual(contract.types.google_scope.enum);
    expect(Object.keys(contract.types.hydrate_credentials.required).sort())
      .toEqual([GOOGLE_TURN_CLIENT_FILE, GOOGLE_TURN_TOKEN_FILE].sort());
    expect(contract.parameters.turn_credential_names).toBe(2);
    expect(contract.parameters.turn_credential_max_bytes).toBe(GOOGLE_TURN_CREDENTIAL_MAX_BYTES);
    expect(GOOGLE_TURN_CREDENTIAL_MODE).toBe(0o600);
  });

  it("keeps the placeholder, never a refresh token, in the token file", () => {
    const file = load("fixtures/hydrate-credentials.response.json") as {
      "google_token.json": Record<string, unknown>;
    };
    expect(file["google_token.json"].refresh_token).toBe(GOOGLE_MANAGED_PLACEHOLDER);
    expect(GoogleTokenFileSchema.safeParse(file["google_token.json"]).success).toBe(true);
    expect(GoogleTokenFileSchema.safeParse({ ...file["google_token.json"], refresh_token: "1//real-looking" }).success).toBe(false);
  });

  for (const fixture of contract.fixtures.filter(item => item.message)) {
    it(`${fixture.expect}: ${fixture.file}`, () => {
      const schema = schemas[fixture.message!];
      if (!schema) throw new Error(`no mirror for ${fixture.message}`);
      expect(schema.safeParse(load(fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }
});

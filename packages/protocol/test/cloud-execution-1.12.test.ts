import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

type Fixture = { file: string; message?: string; expect: "accept" | "reject" };

const root = new URL("../../../spec/cloud-execution/v1.12/", import.meta.url);
const baseRoot = new URL("../../../spec/cloud-execution/v1.11/", import.meta.url);
const googleRoot = new URL("../../../spec/google-connection/v2/", import.meta.url);
const load = (file: string, at = root) => JSON.parse(readFileSync(new URL(file, at), "utf8")) as unknown;
const raw = (file: string, at = root) => readFileSync(new URL(file, at));
const contract = load("contract.json") as {
  contract_id: string;
  version: string;
  base: { contract: string; sha256: string };
  dependencies: { contract: string; sha256: string }[];
  amendments: { id: string; change: string }[];
  fixtures: Fixture[];
};
const base = load("contract.json", baseRoot) as { fixtures: Fixture[] };
const google = load("contract.json", googleRoot) as {
  types: { hydrate_credentials: { required: Record<string, unknown> } };
  parameters: { turn_credential_max_bytes: number };
};

describe("cloud-execution/1.12 protocol mirror", () => {
  it("is additive over the frozen 1.11 daily-cap pack", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe("atum.cloud-execution/1.12");
    expect(contract.base.contract).toBe("atum.cloud-execution/1.11");
    expect(contract.base.sha256).toBe(raw("PINNED-SHA256", baseRoot).toString("utf8").trim());
    for (const fixture of base.fixtures) {
      expect(contract.fixtures.some(entry => entry.file === fixture.file), fixture.file).toBe(true);
      expect(raw(fixture.file).equals(raw(fixture.file, baseRoot)), fixture.file).toBe(true);
    }
  });

  it("names the turn credential file and the closed environment without adding a name", () => {
    const text = contract.amendments.filter(item => item.id === "A15" || item.id === "A16")
      .map(item => item.change).join("\n");
    expect(text).toContain("google_token.json");
    expect(text).toContain("google_client_secret.json");
    expect(text).toContain("0600");
    expect(text).toContain("16384");
    expect(text).toContain("at-most-one-hour");
    expect(text).toContain("13 scopes");
    expect(text).toMatch(/gains no Google or credential name/u);
    expect(text).toContain("superseded");
    expect(google.parameters.turn_credential_max_bytes).toBe(16_384);
  });

  it("allows exactly the model grant and the Google file as turn capabilities", () => {
    const vectors = (load("fixtures/sandbox-capability.vectors.json") as {
      vectors: { capability: string; channel: string; durable: string; boundToTurn: boolean; inModelContext: boolean }[];
    }).vectors;
    expect(vectors.map(vector => `${vector.capability}:${vector.channel}`).sort())
      .toEqual(["google_access_token_file:hydrate_credentials_header", "model_grant:closed_environment"]);
    for (const vector of vectors) {
      expect(vector.durable).toBe("none");
      expect(vector.boundToTurn).toBe(true);
      expect(vector.inModelContext).toBe(false);
    }
  });

  it("matches atum.google-connection/2 on the credential names", () => {
    const files = (load("fixtures/google-turn-file.vectors.json") as { credentials: { name: string; durable: string }[] }).credentials;
    expect(files.map(file => file.name).sort())
      .toEqual(Object.keys(google.types.hydrate_credentials.required).sort());
    for (const file of files) expect(file.durable).toBe("none");
  });

  it("keeps every accepted capability non-durable", () => {
    for (const fixture of contract.fixtures.filter(item => item.expect === "accept")) {
      const value = load(fixture.file) as { vectors?: { durable?: string }[]; credentials?: { durable?: string }[] };
      for (const vector of value.vectors ?? []) if ("durable" in vector) expect(vector.durable).toBe("none");
      for (const credential of value.credentials ?? []) expect(credential.durable).toBe("none");
    }
  });
});

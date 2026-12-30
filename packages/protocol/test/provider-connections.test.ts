import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  PROVIDER_CONNECTIONS_PROFILE,
  ProviderConnectionConnectRequestSchema,
  ProviderConnectionDisconnectRequestSchema,
  ProviderConnectionsStatusSchema,
  SubscriptionChatRequestSchema,
  SubscriptionChatResponseSchema,
} from "../src/provider-connections.js";
import {
  MODEL_CHOICE_DESTINATION_CONTRACT_14,
  ManagedModelGrantSchema,
  ModelDestinationChoiceWriteSchema,
  ModelDestinationSnapshotSchema,
  ModelSubscriptionGrantSchema,
  isSubscriptionDestinationChoice,
} from "../src/model-choice.js";

interface Fixture { file: string; message?: string; machine?: string; expect: "accept" | "reject" }

const providerRoot = new URL("../../../spec/provider-connections/v1/", import.meta.url);
const providerContract = JSON.parse(readFileSync(new URL("contract.json", providerRoot), "utf8")) as {
  contract_id: string; version: string; fixtures: Fixture[];
};
const choiceRoot = new URL("../../../spec/model-choice/v1.4/", import.meta.url);
const choiceContract = JSON.parse(readFileSync(new URL("contract.json", choiceRoot), "utf8")) as {
  contract_id: string; version: string; fixtures: Fixture[];
};
const load = (root: URL, file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8"));

const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "connection.connect.request": ProviderConnectionConnectRequestSchema,
  "connection.disconnect.request": ProviderConnectionDisconnectRequestSchema,
  "connection.status.response": ProviderConnectionsStatusSchema,
  "subscription.chat.request": SubscriptionChatRequestSchema,
  "subscription.chat.response": SubscriptionChatResponseSchema,
};

describe("atum.provider-connections/1", () => {
  it("is the profile the pack names", () => {
    expect(`${providerContract.contract_id}/${providerContract.version}`).toBe(PROVIDER_CONNECTIONS_PROFILE);
  });

  for (const fixture of providerContract.fixtures.filter(item => item.message && schemas[item.message])) {
    it(fixture.file, () => {
      expect(schemas[fixture.message!]!.safeParse(load(providerRoot, fixture.file)).success)
        .toBe(fixture.expect === "accept");
    });
  }

  it("refuses a credential-shaped field in the status", () => {
    const ready = load(providerRoot, "fixtures/status-connected.response.json") as Record<string, unknown>;
    for (const key of ["secretCiphertext", "apiKey", "accessToken", "authorization"]) {
      expect(ProviderConnectionsStatusSchema.safeParse({ ...ready, [key]: "synthetic" }).success).toBe(false);
    }
  });
});

describe("atum.model-choice/1.4", () => {
  it("is the additive version the pack names", () => {
    expect(`${choiceContract.contract_id}/${choiceContract.version}`).toBe("atum.model-choice/1.4");
    expect(MODEL_CHOICE_DESTINATION_CONTRACT_14).toBe("atum.model-choice/1.4");
  });

  for (const fixture of choiceContract.fixtures) {
    if (fixture.message === "destination.choice.write") {
      it(fixture.file, () => {
        expect(ModelDestinationChoiceWriteSchema.safeParse(load(choiceRoot, fixture.file)).success)
          .toBe(fixture.expect === "accept");
      });
    }
    if (fixture.message === "destination.snapshot") {
      it(fixture.file, () => {
        expect(ModelDestinationSnapshotSchema.safeParse(load(choiceRoot, fixture.file)).success)
          .toBe(fixture.expect === "accept");
      });
    }
    if (fixture.message === "managed.grant") {
      it(fixture.file, () => {
        const value = load(choiceRoot, fixture.file);
        const accepted = ManagedModelGrantSchema.safeParse(value).success
          || ModelSubscriptionGrantSchema.safeParse(value).success;
        expect(accepted).toBe(fixture.expect === "accept");
      });
    }
  }

  it("recognizes the subscription source and keeps the managed grant closed", () => {
    const snapshot = load(choiceRoot, "fixtures/destination-subscription.snapshot.json");
    expect(isSubscriptionDestinationChoice(snapshot.choices[0])).toBe(true);
    const grant = load(choiceRoot, "fixtures/grant-subscription.response.json");
    expect(ModelSubscriptionGrantSchema.safeParse({ ...grant, maxTurnMicroProtons: 1 }).success).toBe(false);
  });
});

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import * as publicApi from "@atum-platform/app-protocol";
import { expect, it } from "vitest";

import * as catalog from "../src/app-catalog.js";
import * as launch from "../src/app-launch.js";
import * as botApi from "../src/bot-api-index.js";
import * as hostFs from "../src/host-fs.js";
import * as root from "../src/index.js";
import * as lookPack from "../src/look-pack.js";

// Wire slices 1 and 2 moved these definitions to the public package. The private
// entry points must hand out the very same objects, so no consumer sees a second copy.
const moved = Object.keys(publicApi).filter((name) => !/Rejection|REJECTION/u.test(name));

it("re-exports every moved definition from the private root and bot-api entries", () => {
  for (const name of moved) {
    expect(name in root || name in botApi, name).toBe(true);
    if (name in root) expect((root as Record<string, unknown>)[name], name).toBe((publicApi as Record<string, unknown>)[name]);
    if (name in botApi) expect((botApi as Record<string, unknown>)[name], name).toBe((publicApi as Record<string, unknown>)[name]);
  }
});

it("keeps exact object identity across moved private module entry points", () => {
  const checks: Array<[string, Record<string, unknown>, string[]]> = [
    ["host-fs", hostFs, ["JsonFrameScanner", "parsePreservedJsonFrame"]],
    ["app-launch", launch, [
      "APP_LAUNCH_PROFILE", "APP_LAUNCH_SIGNING_DOMAIN", "AppRouteIdSchema",
      "AppLaunchEnvelopeWireSchema", "AppLaunchEnvelopePayloadSchema", "AppLaunchRedeemRequestSchema",
      "isCanonicalAppLaunchOrigin", "decodeAppLaunchPayloadBytes", "appLaunchSigningInput", "parseAppLaunchEnvelope",
    ]],
    ["app-catalog", catalog, [
      "APP_PUBLIC_URL_PATTERN_SOURCE", "APP_PUBLIC_URL_PATTERN", "isAppPublicUrl",
      "AppPublicUrlSchema", "AppAboutSchema",
    ]],
    ["look-pack", lookPack, [
      "LOOK_PACK_PROFILE", "LOOK_PACK_LIMITS", "LookPackSubmissionSchema", "LookPackPublishedSchema",
      "validateLookPackSubmission", "sanitizeLookPackSvg", "lookPackDigest", "decodeLookPack", "resolveLookPanelAppearance",
    ]],
  ];
  for (const [label, mod, names] of checks) {
    for (const name of names) {
      expect(mod[name], `${label}.${name}`).toBe((publicApi as Record<string, unknown>)[name]);
    }
  }
});

it("adds the rejection table only to the public package", () => {
  expect("classifyBotApiRejection" in root || "classifyBotApiRejection" in botApi).toBe(false);
});

it("ships verbatim frozen spec bytes matching PINNED-SHA256 in packages/app-protocol/vectors", () => {
  const sha = (buf: Uint8Array) => createHash("sha256").update(buf).digest("hex");
  const pairs: Array<[string, string, string | null]> = [
    ["../../app-protocol/vectors/app-launch-v1.json", "../../../spec/app-launch/v1/app-launch-contract.json", "../../../spec/app-launch/v1/PINNED-SHA256"],
    ["../../app-protocol/vectors/app-launch-v2.json", "../../../spec/app-launch/v2/fixtures.json", null],
    ["../../app-protocol/vectors/lifecycle-v2.json", "../../../spec/lifecycle/v2/lifecycle-contract.json", "../../../spec/lifecycle/v2/PINNED-SHA256"],
    ["../../app-protocol/vectors/public-urls.json", "../../../spec/app-catalog/v1.2/fixtures/public-urls.json", null],
  ];
  for (const [pubPath, specPath, pinPath] of pairs) {
    const pubBytes = readFileSync(new URL(pubPath, import.meta.url));
    const specBytes = readFileSync(new URL(specPath, import.meta.url));
    expect(pubBytes.equals(specBytes), pubPath).toBe(true);
    if (pinPath) {
      const pin = readFileSync(new URL(pinPath, import.meta.url), "utf8").trim();
      expect(sha(pubBytes), pubPath).toBe(pin);
    }
  }
});

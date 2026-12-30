import { readFileSync } from "node:fs";
import { createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { it, expect } from "vitest";
import { AppLaunchEnvelopePayloadSchema, BotApiLinkCompletionSchema, BotApiLinkReceiptSchema,
 parseAppLaunchV2Envelope, appLaunchV2SigningInput } from "../src/index.js";
const f = JSON.parse(readFileSync(new URL("../../../spec/app-launch/v2/fixtures.json", import.meta.url), "utf8"));
const key = createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.alloc(32, 7)]), format: "der", type: "pkcs8" });
const bytes = Buffer.from(JSON.stringify(f.payload));
const wire = { profile: "atum.app-launch/2", launch_id: f.payload.launch.launch_id, key_id: f.payload.key_id,
 payload_base64url: bytes.toString("base64url"), signature: sign(null, appLaunchV2SigningInput(bytes), key).toString("base64url") };
const expected = { issuer: f.payload.issuer, audience: f.payload.audience, appId: f.payload.app_id, appVersionId: f.payload.app_version_id,
 botId: f.payload.subject.bot_id, routeId: "library", now: new Date("2026-11-04T00:00:30.000Z"),
 verify: (input: Uint8Array, signature: string) => verify(null, input, createPublicKey(key), Buffer.from(signature, "base64url")) };
it("verifies real signed bytes with the same numeric subject; v1 refuses v2", () => {
 expect(parseAppLaunchV2Envelope(wire, expected).payload.subject).toEqual(f.payload.subject);
 expect(AppLaunchEnvelopePayloadSchema.safeParse(f.payload).success).toBe(false);
});
it.each(["audience", "appId", "appVersionId", "routeId", "botId"])("rejects wrong %s", field => {
 expect(() => parseAppLaunchV2Envelope(wire, { ...expected, [field]: "wrong" })).toThrow();
});
it("rejects tamper and expiry", () => {
 expect(() => parseAppLaunchV2Envelope({ ...wire, signature: "A".repeat(86) }, expected)).toThrow();
 expect(() => parseAppLaunchV2Envelope(wire, { ...expected, now: new Date("2026-11-04T00:01:00.000Z") })).toThrow();
});
it("freezes completion and receipt shapes", () => {
 expect(BotApiLinkCompletionSchema.parse(f.completion)).toEqual(f.completion);
 expect(BotApiLinkReceiptSchema.parse(f.receipt)).toEqual(f.receipt);
 expect(BotApiLinkCompletionSchema.safeParse(f.receipt).success).toBe(false);
});

it("binds cosmetic embed messages to a nonce and excludes authentication data", async () => {
 const { AppPanelMessageSchema, BotApiLaunchRedeemSchema } = await import("../src/index.js");
 for (const message of f.embed_messages) expect(AppPanelMessageSchema.parse(message)).toEqual(message);
 expect(AppPanelMessageSchema.safeParse({ ...f.embed_messages[0], access_token: "forbidden" }).success).toBe(false);
 expect(BotApiLaunchRedeemSchema.safeParse({ profile: "atum.app-launch-redeem/2", code: "A".repeat(43),
   idempotency_key: f.payload.launch.launch_id, app_version_id: f.payload.app_version_id, audience: f.payload.audience,
   route_id: "library", user_id: 123 }).success).toBe(false);
});

it("accepts redemption without a route and validates an optional supplied route", async () => {
 const { BotApiLaunchRedeemSchema } = await import("../src/index.js");
 expect(BotApiLaunchRedeemSchema.parse(f.redeem)).toEqual(f.redeem);
 expect(BotApiLaunchRedeemSchema.parse(f.redeem_with_route)).toEqual(f.redeem_with_route);
 for (const route_id of [null, "", "/library"]) {
   expect(BotApiLaunchRedeemSchema.safeParse({ ...f.redeem, route_id }).success).toBe(false);
 }
});

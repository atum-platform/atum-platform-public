import { readFileSync } from "node:fs";
import { randomBytes, createPublicKey, verify } from "node:crypto";
import { it, expect, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { createLaunchSigningAuthority } from "../../../../execution-request-authority/src/authority";
import { parseAppLaunchV2Envelope } from "@atum/protocol";
const f = JSON.parse(readFileSync("../../spec/app-launch/v2/fixtures.json", "utf8"));
it("the existing signing worker signs v2 exact bytes and selects the v2 domain", async () => {
  let stored: string | undefined;
  const payload = process.env.BOT_PANEL_SQL_PAYLOAD_FILE
    ? readFileSync(process.env.BOT_PANEL_SQL_PAYLOAD_FILE, "utf8").trim() : JSON.stringify(f.payload);
  const parsed = JSON.parse(payload);
  const authority = createLaunchSigningAuthority({
    assertKey: async () => {}, prepareNextEnvelope: async () => ({ launch_id: parsed.launch.launch_id, key_id: parsed.key_id, payload_utf8: payload }),
    storeSignature: async (_launch, _key, bytes, signature) => { expect(bytes).toBe(payload); stored = signature; },
    quarantineEnvelope: async () => { throw new Error("unexpected quarantine"); },
  }, parsed.key_id, randomBytes(32).toString("base64url"));
  await authority.signNextEnvelope();
  const publicKey = createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(authority.publicKey, "base64url")]), format: "der", type: "spki" });
  const wire = { profile: parsed.profile, launch_id: parsed.launch.launch_id, key_id: parsed.key_id, payload_base64url: Buffer.from(payload).toString("base64url"), signature: stored };
  expect(parseAppLaunchV2Envelope(wire, { issuer: parsed.issuer, audience: parsed.audience, appId: parsed.app_id,
    appVersionId: parsed.app_version_id, botId: parsed.subject.bot_id, routeId: parsed.launch.route_id, now: new Date(parsed.issued_at),
    verify: (bytes, signature) => verify(null, bytes, publicKey, Buffer.from(signature, "base64url")),
  }).payload_utf8).toBe(payload);
});

const rpc = vi.hoisted(() => vi.fn());
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({ schema: () => ({ rpc }) }) }));
import { botPanelMethod } from "./panel";
import { parseBotToken } from "./security";
const token = parseBotToken(`atum_ABCDEFGHIJKL_${"x".repeat(43)}`);
it("keeps raw credentials out of SQL parameters and reauthenticates at the mutation boundary", async () => {
 rpc.mockResolvedValueOnce({ data: null, error: null });
 await expect(botPanelMethod("getLinkAttempt", token, { user_id: 123 })).resolves.toBe(null);
 expect(rpc).toHaveBeenLastCalledWith("bot_panel_link_attempt", { p_key: token.keyId, p_digest: token.digest, p_user: 123 });
 expect(JSON.stringify(rpc.mock.calls)).not.toContain(token.token);
});
it.each([["bot_api_unauthorized",401],["bot_api_invalid",400],["connection lost",503],["app_launch_signature_pending",503]])("maps %s without disclosing internal errors", async (message, status) => {
 rpc.mockResolvedValueOnce({ data: null, error: { message } });
 await expect(botPanelMethod("authorizeLaunch", token, { launch_id: f.payload.launch.launch_id })).rejects.toMatchObject({ status });
});

it.each([undefined, "library"])("passes optional redeem route %s explicitly to SQL", async route_id => {
 const body = { ...f.redeem, ...(route_id === undefined ? {} : { route_id }) };
 rpc.mockResolvedValueOnce({ data: { outcome: "invalid" }, error: null });
 await botPanelMethod("redeemLaunch", token, body);
 expect(rpc).toHaveBeenLastCalledWith("bot_panel_redeem", expect.objectContaining({
   p_version: body.app_version_id, p_audience: body.audience, p_route: route_id ?? null,
 }));
});

it("passes only app assertions to reportBinding and preserves the sequence conflict", async () => {
  const body = { user_id: 123, state: "linked", report_id: "synthetic-report", report_seq: 12 };
  rpc.mockResolvedValueOnce({ data: null, error: { message: "bot_api_report_seq_conflict" } });
  await expect(botPanelMethod("reportBinding", token, body)).rejects.toMatchObject({
    status: 409, description: "Conflict: report_seq_conflict",
  });
  expect(rpc).toHaveBeenLastCalledWith("bot_panel_report_binding", {
    p_key: token.keyId, p_digest: token.digest, p_user: 123, p_state: "linked", p_report_id: body.report_id, p_report_seq: 12,
  });
});

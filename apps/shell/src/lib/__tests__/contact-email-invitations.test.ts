// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const rpc = vi.hoisted(() => vi.fn());
vi.mock("server-only", () => ({}));
vi.mock("../supabase/service.ts", () => ({ createServiceRoleClient: () => ({ schema: () => ({ rpc }) }) }));

import { buildInviteMail } from "../company-email-invitation-mail.ts";
import { companyEmailInvitationSender } from "../company-email-invitation-sender.ts";
import { runContactEmailInvitationSender } from "../company-email-invitation-sender-runtime.ts";
import { contactEmailInvitations } from "../contact-email-invitations.ts";
import { inviteLinkTokenDigest } from "../invite-link-digest.ts";
import { matrixAliasDirectory } from "../matrix-alias-directory.ts";
import { MatrixAuthorityError, type DomainIdentity } from "../matrix-authority.ts";
import { openEnvelope } from "../matrix-company-email-invitations.ts";

const key = Buffer.alloc(32, 7).toString("base64url");
const pepper = "p".repeat(40);
const owner = { issuer: "https://auth.test/", subject: "inviter", principal: "a5500000-0000-4000-8000-000000000001" } as DomainIdentity;
const requestId = "b5500000-0000-4000-8000-000000000001";
const config = { enabled: () => true, inviteLinkPepper: () => pepper, encryptionKey: () => key };

function status(error: unknown) { return error instanceof MatrixAuthorityError ? error.status : undefined; }

describe("contact invitations (0558)", () => {
  beforeEach(() => {
    process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY = Buffer.alloc(32, 9).toString("base64url");
  });

  it("invites an address: the database sees only a fingerprint, a digest and sealed values the sender can open", async () => {
    const calls: Record<string, unknown>[] = [];
    const service = contactEmailInvitations({ config, rpc: async (name, args) => {
      expect(name).toBe("contact_invitation_create");
      calls.push(args);
      return { schemaVersion: 1, state: "queued", invitationId: requestId, expiresAt: 1_800_000_000, replayed: false };
    } });
    await expect(service.invite(owner, { email: " Lan@Example.com ", locale: "vi", requestId }))
      .resolves.toEqual({ state: "invited", expiresAt: 1_800_000_000 });
    const args = calls[0]!;
    expect(JSON.stringify(args)).not.toContain("lan@example.com");
    expect(args.p_actor).toBe(owner.principal);
    expect(openEnvelope("recipient", String(args.p_recipient_ciphertext), key)).toBe("lan@example.com");
    const token = openEnvelope("token", String(args.p_token_ciphertext), key);
    expect(args.p_token_digest).toBe(inviteLinkTokenDigest(token, pepper));
  });

  it("passes a budget refusal through and refuses malformed input before any database call", async () => {
    const service = contactEmailInvitations({ config, rpc: async () => ({ schemaVersion: 1, state: "limited", retryAfterSeconds: 1200 }) });
    await expect(service.invite(owner, { email: "a@b.co", locale: "en", requestId }))
      .resolves.toEqual({ state: "limited", retryAfterSeconds: 1200 });
    const never = contactEmailInvitations({ config, rpc: async () => { throw new Error("called"); } });
    for (const input of [{ email: "nope", locale: "en", requestId }, { email: "a@b.co", locale: "fr", requestId },
      { email: "a@b.co", locale: "en", requestId: "x" }, { email: "a@b.co", locale: "en", requestId, extra: 1 }]) {
      expect(status(await never.invite(owner, input).catch(error => error))).toBe(400);
    }
  });

  it("is unavailable while the switch is off or the key is malformed", async () => {
    for (const bad of [{ ...config, enabled: () => false }, { ...config, encryptionKey: () => "short" },
      { ...config, inviteLinkPepper: () => "short" }]) {
      const service = contactEmailInvitations({ config: bad, rpc: async () => { throw new Error("called"); } });
      expect(status(await service.invite(owner, { email: "a@b.co", locale: "en", requestId }).catch(error => error))).toBe(503);
    }
  });

  it("accepts a link and returns the inviter to message; anything else is a closed state", async () => {
    const token = "t".repeat(43);
    const accepted = contactEmailInvitations({ config, rpc: async (name, args) => {
      expect(name).toBe("contact_invitation_accept");
      expect(args.p_token_digest).toBe(inviteLinkTokenDigest(token, pepper));
      return { schemaVersion: 1, state: "accepted", inviterMatrixUser: "@user-inviter:atum.test", replayed: false };
    } });
    await expect(accepted.accept(owner, { token })).resolves.toEqual({ state: "accepted", inviterMatrixUser: "@user-inviter:atum.test" });
    const gone = contactEmailInvitations({ config, rpc: async () => ({ schemaVersion: 1, state: "unavailable" }) });
    await expect(gone.accept(owner, { token })).resolves.toEqual({ state: "unavailable" });
    const odd = contactEmailInvitations({ config, rpc: async () => ({ schemaVersion: 1, state: "accepted", inviterMatrixUser: "bad" }) });
    expect(status(await odd.accept(owner, { token }).catch(error => error))).toBe(503);
    expect(status(await gone.accept(owner, { token: "short" }).catch(error => error))).toBe(400);
  });

  it("is reached through the alias directory's invite and accept actions", async () => {
    const invite = vi.fn(async () => ({ state: "invited", expiresAt: 1 }));
    const accept = vi.fn(async () => ({ state: "unavailable" }));
    const accepted = vi.fn();
    const directory = matrixAliasDirectory(async () => null, { contactInvitations: { invite, accept } });
    await directory(owner, { kind: "alias", action: "invite" }, { email: "a@b.co" }, accepted);
    await directory(owner, { kind: "alias", action: "accept" }, { token: "x" });
    expect(invite).toHaveBeenCalledWith(owner, { email: "a@b.co" });
    expect(accept).toHaveBeenCalledWith(owner, { token: "x" });
    expect(accepted).toHaveBeenCalledTimes(1);
    const missing = matrixAliasDirectory(async () => null);
    expect(status(await missing(owner, { kind: "alias", action: "invite" }, {}).catch(error => error))).toBe(503);
  });
});

describe("contact invitation auto-connect accept seam (0640 / Track 1A)", () => {
  const token = "u".repeat(43);
  const expectedDigest = inviteLinkTokenDigest(token, pepper)!;
  const inviterMxid = "@user-inviter:atum.test";
  const actorMxid = "@user-invitee:atum.test";
  const autoOn = { ...config, autoConnectEnabled: () => true };
  const autoOff = { ...config, autoConnectEnabled: () => false };

  it("SH-1: flag off calls legacy contact_invitation_accept directly with zero peek or account-data reads", async () => {
    const rpcCalls: { name: string; args: Record<string, unknown> }[] = [];
    const accountData = vi.fn(async () => ({}));
    const service = contactEmailInvitations({
      config: autoOff,
      accountData,
      rpc: async (name, args) => {
        rpcCalls.push({ name, args });
        return { schemaVersion: 1, state: "accepted", inviterMatrixUser: inviterMxid, replayed: false };
      },
    });
    const res = await service.accept(owner, { token });
    expect(res).toEqual({ state: "accepted", inviterMatrixUser: inviterMxid });
    expect(Object.keys(res).sort()).toEqual(["inviterMatrixUser", "state"]);
    expect(rpcCalls).toEqual([
      { name: "contact_invitation_accept", args: { p_actor: owner.principal, p_token_digest: expectedDigest } },
    ]);
    expect(accountData).not.toHaveBeenCalled();
  });

  it("SH-1: flag on with peek=none (replay, self, unavailable, non-human) falls back to legacy accept without reading account data", async () => {
    for (const [label, legacyAnswer, expectedResult] of [
      ["replay", { schemaVersion: 1, state: "accepted", inviterMatrixUser: inviterMxid, replayed: true }, { state: "accepted", inviterMatrixUser: inviterMxid }],
      ["self", { schemaVersion: 1, state: "self" }, { state: "self" }],
      ["unavailable_or_non_human", { schemaVersion: 1, state: "unavailable" }, { state: "unavailable" }],
    ] as const) {
      const rpcCalls: string[] = [];
      const accountData = vi.fn(async () => ({}));
      const service = contactEmailInvitations({
        config: autoOn,
        accountData,
        rpc: async (name) => {
          rpcCalls.push(name);
          if (name === "contact_invitation_peek") return { schemaVersion: 1, state: "none" };
          return legacyAnswer;
        },
      });
      await expect(service.accept(owner, { token }), label).resolves.toEqual(expectedResult);
      expect(rpcCalls, label).toEqual(["contact_invitation_peek", "contact_invitation_accept"]);
      expect(accountData, label).not.toHaveBeenCalled();
    }
  });

  it("SH-1: rejects client-supplied connect or expectedInviter parameters before any RPC", async () => {
    const rpcMock = vi.fn();
    const service = contactEmailInvitations({ config: autoOn, rpc: rpcMock, accountData: async () => ({}) });
    for (const bad of [
      { token, connect: true },
      { token, expectedInviter: inviterMxid },
      { token, p_connect: true },
    ]) {
      expect(status(await service.accept(owner, bad).catch(error => error))).toBe(400);
    }
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("C-1: flag on with claimable peek and clean account data calls accept_connect(true, peekedInviter) and returns exact v1 bytes", async () => {
    const rpcCalls: { name: string; args: Record<string, unknown> }[] = [];
    const readUsers: string[] = [];
    const service = contactEmailInvitations({
      config: autoOn,
      accountData: async (mxid) => {
        readUsers.push(mxid);
        return mxid === inviterMxid
          ? { "m.ignored_user_list": { ignored_users: { "@someone-else:atum.test": {} } } }
          : {};
      },
      rpc: async (name, args) => {
        rpcCalls.push({ name, args });
        if (name === "contact_invitation_peek") {
          return { schemaVersion: 1, state: "claimable", inviterMatrixUser: inviterMxid, actorMatrixUser: actorMxid };
        }
        return { schemaVersion: 1, state: "accepted", inviterMatrixUser: inviterMxid, replayed: false };
      },
    });
    const res = await service.accept(owner, { token });
    expect(res).toEqual({ state: "accepted", inviterMatrixUser: inviterMxid });
    expect(Object.keys(res).sort()).toEqual(["inviterMatrixUser", "state"]);
    expect(readUsers.sort()).toEqual([actorMxid, inviterMxid].sort());
    expect(rpcCalls).toEqual([
      { name: "contact_invitation_peek", args: { p_actor: owner.principal, p_token_digest: expectedDigest } },
      {
        name: "contact_invitation_accept_connect",
        args: {
          p_actor: owner.principal,
          p_token_digest: expectedDigest,
          p_connect: true,
          p_expected_inviter: inviterMxid,
        },
      },
    ]);
  });

  it("C-3: ignore in either direction suppresses auto-connect (p_connect=false) while acceptance still succeeds", async () => {
    for (const [label, inviterData, actorData] of [
      ["inviter ignores actor", { "m.ignored_user_list": { ignored_users: { [actorMxid]: {} } } }, {}],
      ["actor ignores inviter", {}, { "m.ignored_user_list": { ignored_users: { [inviterMxid]: {} } } }],
      ["both ignore each other",
        { "m.ignored_user_list": { ignored_users: { [actorMxid]: {} } } },
        { "m.ignored_user_list": { ignored_users: { [inviterMxid]: {} } } }],
    ] as const) {
      let acceptArgs: Record<string, unknown> | undefined;
      const service = contactEmailInvitations({
        config: autoOn,
        accountData: async (mxid) => (mxid === inviterMxid ? inviterData : actorData),
        rpc: async (name, args) => {
          if (name === "contact_invitation_peek") {
            return { schemaVersion: 1, state: "claimable", inviterMatrixUser: inviterMxid, actorMatrixUser: actorMxid };
          }
          acceptArgs = args;
          return { schemaVersion: 1, state: "accepted", inviterMatrixUser: inviterMxid, replayed: false };
        },
      });
      await expect(service.accept(owner, { token }), label)
        .resolves.toEqual({ state: "accepted", inviterMatrixUser: inviterMxid });
      expect(acceptArgs, label).toEqual({
        p_actor: owner.principal,
        p_token_digest: expectedDigest,
        p_connect: false,
        p_expected_inviter: inviterMxid,
      });
    }
  });

  it("C-3: malformed m.ignored_user_list on either side fails closed (p_connect=false) while acceptance still succeeds", async () => {
    const malformedPayloads: unknown[] = [
      null,
      [],
      "not-an-object",
      { "m.ignored_user_list": null },
      { "m.ignored_user_list": [] },
      { "m.ignored_user_list": {} },
      { "m.ignored_user_list": { ignored_users: null } },
      { "m.ignored_user_list": { ignored_users: [] } },
      { "m.ignored_user_list": { ignored_users: "bad" } },
      { "m.ignored_user_list": { ignored_users: { "@other:atum.test": "not-object" } } },
      { "m.ignored_user_list": { ignored_users: { "not-a-matrix-id": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@UpperCase:atum.test": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@missing-server": {} } } },
      { "m.ignored_user_list": { ignored_users: { "@other:atum.test": { reason: "spam" } } } },
    ];
    for (const bad of malformedPayloads) {
      for (const badSide of ["inviter", "actor"] as const) {
        let connectArg: unknown;
        const service = contactEmailInvitations({
          config: autoOn,
          accountData: async (mxid) => (
            (badSide === "inviter" ? mxid === inviterMxid : mxid === actorMxid)
              ? (bad as Record<string, unknown>)
              : {}
          ),
          rpc: async (name, args) => {
            if (name === "contact_invitation_peek") {
              return { schemaVersion: 1, state: "claimable", inviterMatrixUser: inviterMxid, actorMatrixUser: actorMxid };
            }
            connectArg = args.p_connect;
            return { schemaVersion: 1, state: "accepted", inviterMatrixUser: inviterMxid, replayed: false };
          },
        });
        await expect(service.accept(owner, { token })).resolves.toEqual({ state: "accepted", inviterMatrixUser: inviterMxid });
        expect(connectArg).toBe(false);
      }
    }
  });

  it("C-2: unreadable account data (throw or omitted reader) fails closed with p_connect=false and replay with healthy reads never reconnects", async () => {
    for (const reader of [
      undefined,
      async () => { throw new MatrixAuthorityError(503); },
      async (mxid: string) => { if (mxid === actorMxid) throw new Error("synapse timeout"); return {}; },
    ]) {
      let claimed = false;
      const calls: { name: string; args: Record<string, unknown> }[] = [];
      let activeReader = reader;
      const service = contactEmailInvitations({
        config: autoOn,
        accountData: activeReader ? (mxid) => activeReader!(mxid) : undefined,
        rpc: async (name, args) => {
          calls.push({ name, args });
          if (name === "contact_invitation_peek") {
            return claimed
              ? { schemaVersion: 1, state: "none" }
              : { schemaVersion: 1, state: "claimable", inviterMatrixUser: inviterMxid, actorMatrixUser: actorMxid };
          }
          if (name === "contact_invitation_accept_connect") {
            claimed = true;
            return { schemaVersion: 1, state: "accepted", inviterMatrixUser: inviterMxid, replayed: false };
          }
          return { schemaVersion: 1, state: "accepted", inviterMatrixUser: inviterMxid, replayed: true };
        },
      });
      await expect(service.accept(owner, { token })).resolves.toEqual({ state: "accepted", inviterMatrixUser: inviterMxid });
      expect(calls[1]).toEqual({
        name: "contact_invitation_accept_connect",
        args: { p_actor: owner.principal, p_token_digest: expectedDigest, p_connect: false, p_expected_inviter: inviterMxid },
      });

      // Replay with healthy account-data reader: peek now returns none -> legacy accept, never reconnects.
      activeReader = async () => ({});
      await expect(service.accept(owner, { token })).resolves.toEqual({ state: "accepted", inviterMatrixUser: inviterMxid });
      expect(calls.map(c => c.name)).toEqual([
        "contact_invitation_peek",
        "contact_invitation_accept_connect",
        "contact_invitation_peek",
        "contact_invitation_accept",
      ]);
    }
  });

  it("fails closed with 503 when peek returns a malformed response", async () => {
    for (const badPeek of [
      null,
      { schemaVersion: 2, state: "none" },
      { schemaVersion: 1, state: "unexpected" },
      { schemaVersion: 1, state: "claimable", inviterMatrixUser: "bad", actorMatrixUser: actorMxid },
      { schemaVersion: 1, state: "claimable", inviterMatrixUser: inviterMxid, actorMatrixUser: "bad" },
    ]) {
      const service = contactEmailInvitations({
        config: autoOn,
        accountData: async () => ({}),
        rpc: async () => badPeek,
      });
      expect(status(await service.accept(owner, { token }).catch(error => error))).toBe(503);
    }
  });
});

describe("contact invitation mail", () => {
  it("names the inviter and carries the join link and validity", () => {
    const mail = buildInviteMail({ kind: "contact", locale: "en", companyName: "@minh", joinUrl: "https://atum.test/j#tok",
      downloadUrl: "https://atum.test/download", validDays: 14 });
    expect(mail.subject).toBe("@minh invited you to Atum");
    expect(mail.text).toContain("https://atum.test/j#tok");
    expect(mail.text).toContain("14 days");
    expect(mail.html).toContain('<a href="https://atum.test/j#tok">');
  });

  it("falls back to a neutral name when the inviter has no @name", () => {
    const mail = buildInviteMail({ kind: "contact", locale: "vi", companyName: "", joinUrl: "https://atum.test/j#tok",
      downloadUrl: "https://atum.test/download", validDays: 1 });
    expect(mail.subject).toBe("Một người bạn mời bạn dùng Atum");
  });

  it("is sent by the same at-most-once sender with the token in the fragment", async () => {
    const sent: { to: string; text: string }[] = [];
    const result = await companyEmailInvitationSender({
      authority: {
        claim: async () => [{ outboxId: "o1", kind: "contact", locale: "en", companyName: "@minh",
          expiresAt: Math.floor(Date.now() / 1000) + 86_400 * 14, recipientCiphertext: "r", tokenCiphertext: "t" }],
        begin: async () => true,
        finish: async () => {},
      },
      open: (label) => (label === "recipient" ? "lan@example.com" : "tok"),
      send: async message => { sent.push(message); return { result: "sent", messageId: "m1" }; },
      origin: "https://atum.test",
    });
    expect(result.sent).toBe(1);
    expect(sent[0]!.to).toBe("lan@example.com");
    expect(sent[0]!.text).toContain("https://atum.test/j#tok");
  });

  it("the cron runtime drains the contact outbox with the contact functions and maps the inviter's name", async () => {
    const names: string[] = [];
    rpc.mockImplementation(async (name: string) => {
      names.push(name);
      return { data: name.endsWith("_claim") ? { schemaVersion: 1, items: [] } : true, error: null };
    });
    const run = runContactEmailInvitationSender({
      ATUM_COMPANY_INVITE_MAIL_FROM: "Atum <invites@atumplatform.com>",
      ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID: "AKIAEXAMPLEEXAMPLE1",
      ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY: "example-secret-access-key-value-0000000000",
      ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: "atum-team-space-invites",
      ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY: key,
    });
    await expect(run).resolves.toMatchObject({ claimed: 0 });
    expect(names).toEqual(["contact_invitation_deliver_claim"]);
  });
});

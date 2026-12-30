import { describe, expect, it, vi } from "vitest";

import { buildInviteMail, inviteMailConfiguration, sendInviteMail } from "../company-email-invitation-mail.ts";

const env = {
  ATUM_COMPANY_INVITE_MAIL_FROM: "Atum <invites@atumplatform.com>",
  ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID: "AKIAEXAMPLEEXAMPLE1",
  ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY: "example-secret-access-key-value-0000000000",
  ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: "atum-team-space-invites",
};
const token = "T".repeat(43);
const joinUrl = `https://account.atumplatform.com/j#${token}`;

describe("invite mail configuration", () => {
  it("is null unless sender, credentials and a well-formed region are present", () => {
    expect(inviteMailConfiguration({})).toBeNull();
    expect(inviteMailConfiguration({ ...env, ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID: "" })).toBeNull();
    expect(inviteMailConfiguration({ ...env, ATUM_COMPANY_INVITE_MAIL_FROM: "not an address" })).toBeNull();
    expect(inviteMailConfiguration({ ...env, ATUM_COMPANY_INVITE_MAIL_FROM: "x@y.co\nBcc: evil@z.co" })).toBeNull();
    expect(inviteMailConfiguration({ ...env, ATUM_COMPANY_INVITE_MAIL_REGION: "evil.example/x" })).toBeNull();
    expect(inviteMailConfiguration({ ...env, ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: "a b" })).toBeNull();
  });
  it("defaults to the production SES region", () => {
    expect(inviteMailConfiguration(env)).toMatchObject({ region: "ap-southeast-1", configurationSet: "atum-team-space-invites",
      from: "Atum <invites@atumplatform.com>" });
  });
  it("fails closed without a configuration set: no feedback destination and no per-set kill switch means no sending", () => {
    const { ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: _set, ...withoutSet } = env;
    expect(inviteMailConfiguration(withoutSet)).toBeNull();
    for (const value of ["", "   ", "a b", "x".repeat(65), "set\nname"]) {
      expect(inviteMailConfiguration({ ...env, ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: value })).toBeNull();
    }
  });
});

describe("invite mail text", () => {
  const base = { companyName: "Acme", joinUrl, downloadUrl: "https://account.atumplatform.com/download", validDays: 7 };
  it("carries exactly one join link in English and Vietnamese", () => {
    for (const locale of ["en", "vi"] as const) {
      const mail = buildInviteMail({ ...base, kind: "invite", locale });
      expect(mail.text.split(joinUrl)).toHaveLength(2);
      expect(mail.html.split(joinUrl).length - 1).toBe(2);
      expect(mail.subject).toContain("Acme");
      expect(mail.text.split("\n\n").length).toBeLessThanOrEqual(4);
    }
    expect(buildInviteMail({ ...base, kind: "invite", locale: "vi" }).subject).toBe("Acme mời bạn tham gia trên Atum");
    expect(buildInviteMail({ ...base, kind: "invite", locale: "vi" }).text).toContain("Lời mời có hiệu lực trong 7 ngày.");
    expect(buildInviteMail({ ...base, kind: "invite", locale: "en", validDays: 1 }).text).toContain("valid for 1 day.");
  });
  it("uses only Atum branding in both locales for invitations and notices", () => {
    for (const locale of ["en", "vi"] as const) {
      for (const kind of ["invite", "notice"] as const) {
        const mail = buildInviteMail({ ...base, kind, locale,
          joinUrl: kind === "invite" ? joinUrl : null });
        for (const field of [mail.subject, mail.text, mail.html]) {
          expect(field).toContain("Atum");
          expect(field.normalize("NFKC")).not.toMatch(/(?:hermes|nous|t3)|t3code|nousresearch/i);
        }
      }
    }
  });
  it("sends a token-free notice that points only at the download page", () => {
    const mail = buildInviteMail({ ...base, kind: "notice", locale: "en", joinUrl: null, validDays: null });
    expect(mail.text).toContain("https://account.atumplatform.com/download");
    expect(mail.text).not.toContain("/j#");
    expect(() => buildInviteMail({ ...base, kind: "invite", locale: "en", joinUrl: null })).toThrow();
  });
  it("neutralizes markup and header injection in the company name", () => {
    const mail = buildInviteMail({ ...base, kind: "invite", locale: "en",
      companyName: 'Acme <script>alert(1)</script>\r\nBcc: evil@example.com' });
    expect(mail.html).not.toContain("<script>");
    expect(mail.subject).not.toMatch(/[\r\n]/u);
  });
});

describe("SES send", () => {
  const configuration = inviteMailConfiguration(env)!;
  const message = { to: "person@example.com", subject: "s", text: `t ${joinUrl}`, html: `<p>${joinUrl}</p>` };
  const respond = (status: number, body: unknown, headers: Record<string, string> = {}) =>
    vi.fn(async () => new Response(JSON.stringify(body), { status, headers }));

  it("signs one SES v2 request and reports the provider message id", async () => {
    const fetchImpl = respond(200, { MessageId: "0000018b-abcd-1234" });
    const outcome = await sendInviteMail(configuration, message, { fetchImpl, now: new Date("2026-11-06T04:00:00Z") });
    expect(outcome).toEqual({ result: "sent", messageId: "0000018b-abcd-1234" });
    const [url, init] = fetchImpl.mock.calls[0] as unknown as [URL, RequestInit];
    expect(String(url)).toBe("https://email.ap-southeast-1.amazonaws.com/v2/email/outbound-emails");
    expect(init.method).toBe("POST");
    expect(init.redirect).toBe("error");
    const headers = init.headers as Headers;
    expect(headers.get("authorization")).toMatch(/^AWS4-HMAC-SHA256 Credential=AKIAEXAMPLEEXAMPLE1\/20261106\/ap-southeast-1\/ses\/aws4_request,/u);
    expect(headers.get("content-type")).toBe("application/json");
    const body = JSON.parse(String(init.body));
    expect(body).toMatchObject({ FromEmailAddress: "Atum <invites@atumplatform.com>",
      Destination: { ToAddresses: ["person@example.com"] } });
    expect(String(init.body)).not.toContain(env.ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY);
  });

  it("classifies definite provider answers", async () => {
    const run = (status: number, body: unknown, headers?: Record<string, string>) =>
      sendInviteMail(configuration, message, { fetchImpl: respond(status, body, headers) });
    await expect(run(400, { __type: "MessageRejected" })).resolves.toEqual({ result: "rejected" });
    await expect(run(400, { __type: "com.amazonaws.sesv2#BadRequestException" })).resolves.toEqual({ result: "rejected" });
    await expect(run(429, { __type: "TooManyRequestsException" })).resolves.toEqual({ result: "retry" });
    await expect(run(400, { __type: "SendingPausedException" })).resolves.toEqual({ result: "retry" });
    await expect(run(403, { __type: "com.amazon#SignatureDoesNotMatch" })).resolves.toEqual({ result: "retry" });
    await expect(run(400, { __type: "AccountSuspendedException" })).resolves.toEqual({ result: "retry" });
  });

  it("never retries an outcome SES does not document as 'not accepted' (a 5xx may follow acceptance)", async () => {
    const run = (status: number, body: unknown, headers?: Record<string, string>) =>
      sendInviteMail(configuration, message, { fetchImpl: respond(status, body, headers) });
    for (const status of [500, 502, 503, 504]) {
      await expect(run(status, {})).resolves.toEqual({ result: "unconfirmed" });
      // even a recognized retryable name does not make a server error safe to resend
      await expect(run(status, { __type: "TooManyRequestsException" })).resolves.toEqual({ result: "unconfirmed" });
    }
    await expect(run(403, { message: "bad signature" })).resolves.toEqual({ result: "unconfirmed" });
    await expect(run(429, {})).resolves.toEqual({ result: "unconfirmed" });
    await expect(run(400, { __type: "SomethingNew" })).resolves.toEqual({ result: "unconfirmed" });
    await expect(run(503, {}, { "x-amzn-errortype": "ServiceUnavailable" })).resolves.toEqual({ result: "unconfirmed" });
  });

  it("treats no answer, or an answer without an id, as unconfirmed so it is never resent", async () => {
    await expect(sendInviteMail(configuration, message, { fetchImpl: vi.fn(async () => { throw new Error("socket hang up"); }) }))
      .resolves.toEqual({ result: "unconfirmed" });
    await expect(sendInviteMail(configuration, message, { fetchImpl: respond(200, {}) })).resolves.toEqual({ result: "unconfirmed" });
    await expect(sendInviteMail(configuration, message,
      { fetchImpl: vi.fn(async () => new Response("<html>", { status: 200 })) })).resolves.toEqual({ result: "unconfirmed" });
  });
});

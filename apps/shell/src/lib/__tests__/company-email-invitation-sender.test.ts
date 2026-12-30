import { describe, expect, it, vi } from "vitest";

import type { InviteMessage } from "../company-email-invitation-mail.ts";

import { companyEmailInvitationSender, type InviteMailAuthority, type InviteMailItem } from "../company-email-invitation-sender.ts";
import type { SendOutcome } from "../company-email-invitation-mail.ts";

const token = "K".repeat(43);
const origin = "https://account.atumplatform.com";
const invite: InviteMailItem = { outboxId: "o-1", kind: "invite", locale: "vi", companyName: "Acme",
  expiresAt: Math.floor(Date.parse("2026-11-13T00:00:00Z") / 1000), recipientCiphertext: "sealed-recipient", tokenCiphertext: "sealed-token" };
const notice: InviteMailItem = { ...invite, outboxId: "o-2", kind: "notice", locale: "en", tokenCiphertext: null };
const now = () => Date.parse("2026-11-06T00:00:00Z");
const open = (label: string, sealed: string) => {
  if (label === "recipient" && sealed === "sealed-recipient") return "person@example.com";
  if (label === "token" && sealed === "sealed-token") return token;
  throw new Error("cannot open");
};

function fixture(items: InviteMailItem[], overrides: Partial<InviteMailAuthority> = {}) {
  const order: string[] = [];
  const finished: Array<{ id: string; outcome: SendOutcome }> = [];
  const authority: InviteMailAuthority = {
    claim: vi.fn(async () => items),
    begin: vi.fn(async (_w, id) => { order.push(`begin:${id}`); return true; }),
    finish: vi.fn(async (_w, id, outcome) => { order.push(`finish:${id}`); finished.push({ id, outcome }); }),
    ...overrides,
  };
  return { authority, order, finished };
}

describe("company email invitation sender", () => {
  it("fences with begin before the provider call and records the outcome after it", async () => {
    const f = fixture([invite]);
    const send = vi.fn(async (_message: InviteMessage) => { f.order.push("send"); return { result: "sent", messageId: "mid-1" } as SendOutcome; });
    const result = await companyEmailInvitationSender({ authority: f.authority, open, send, origin, now });
    expect(f.order).toEqual(["begin:o-1", "send", "finish:o-1"]);
    expect(result).toMatchObject({ claimed: 1, sent: 1, skipped: 0 });
    const message = send.mock.calls[0]![0];
    expect(message.to).toBe("person@example.com");
    expect(message.text).toContain(`${origin}/j#${token}`);
    expect(message.text).toContain("7 ngày");
    // The token is in the fragment only: nothing before the # (what a server or log would see) carries it.
    expect(message.text).not.toContain(`/j/${token}`);
    expect(message.text.split("#")[0]).not.toContain(token);
    // The bearer link goes to the recipient only: never into what is reported back to the database.
    expect(JSON.stringify(f.finished)).not.toContain(token);
    expect(JSON.stringify(f.finished)).not.toContain("person@example.com");
  });

  it("sends the token-free notice with the download link", async () => {
    const f = fixture([notice]);
    const send = vi.fn(async (_message: InviteMessage) => ({ result: "sent", messageId: "mid-2" }) as SendOutcome);
    await companyEmailInvitationSender({ authority: f.authority, open, send, origin, now });
    expect(send.mock.calls[0]![0].text).toContain(`${origin}/download`);
    expect(send.mock.calls[0]![0].text).not.toContain("/j#");
  });

  it("does not send when the fence is refused or cannot be written", async () => {
    for (const begin of [vi.fn(async () => false), vi.fn(async () => { throw new Error("db down"); })]) {
      const f = fixture([invite], { begin });
      const send = vi.fn();
      const result = await companyEmailInvitationSender({ authority: f.authority, open, send, origin, now });
      expect(send).not.toHaveBeenCalled();
      expect(f.finished).toEqual([]);
      expect(result.skipped).toBe(1);
    }
  });

  it("records a throw from the provider call as unconfirmed, never as retryable", async () => {
    const f = fixture([invite]);
    const result = await companyEmailInvitationSender({ authority: f.authority, open, origin, now,
      send: vi.fn(async () => { throw new Error("boom"); }) });
    expect(f.finished).toEqual([{ id: "o-1", outcome: { result: "unconfirmed" } }]);
    expect(result.unconfirmed).toBe(1);
  });

  it("defers an unreadable or incomplete row without fencing, sending or destroying it", async () => {
    const f = fixture([{ ...invite, recipientCiphertext: "tampered" }, { ...invite, outboxId: "o-3", tokenCiphertext: null }]);
    const send = vi.fn();
    const result = await companyEmailInvitationSender({ authority: f.authority, open, send, origin, now });
    expect(send).not.toHaveBeenCalled();
    expect(f.authority.begin).not.toHaveBeenCalled();
    expect(f.finished.map(entry => entry.outcome.result)).toEqual(["defer", "defer"]);
    expect(result).toMatchObject({ deferred: 2, rejected: 0, sent: 0 });
  });

  it("leaves a row unrecorded when finish fails so the database never resends that attempt", async () => {
    const f = fixture([invite], { finish: vi.fn(async () => { throw new Error("db down"); }) });
    const send = vi.fn(async () => ({ result: "sent", messageId: "mid-3" }) as SendOutcome);
    const result = await companyEmailInvitationSender({ authority: f.authority, open, send, origin, now });
    expect(send).toHaveBeenCalledTimes(1);
    expect(result).toMatchObject({ sent: 0, skipped: 1 });
  });

  it("counts transient provider answers as retries", async () => {
    const f = fixture([invite]);
    const result = await companyEmailInvitationSender({ authority: f.authority, open, origin, now,
      send: vi.fn(async () => ({ result: "retry" }) as SendOutcome) });
    expect(result.retried).toBe(1);
    expect(f.finished[0]!.outcome).toEqual({ result: "retry" });
  });
});

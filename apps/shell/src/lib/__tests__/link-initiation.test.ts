// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import {
  issueLinkInitiation,
  linkInitiationStartUrl,
  linkInitiationTicketHash,
  linkInitiationTokenHash,
  mintLinkInitiationTicket,
  openLinkInitiationBinding,
  sealLinkInitiationBinding,
} from "../link-initiation";

const USER_ID = "60000000-0000-4000-8000-000000000001";
const APP_ID = "00000000-0000-4000-8000-000000000002";
const INITIATION_ID = "60000000-0000-4000-8000-000000000020";

describe("app-link initiation helpers", () => {
  it("mints a 256-bit single-use ticket and stores only its SHA-256 digest", () => {
    const minted = mintLinkInitiationTicket();
    expect(minted.ticket).toMatch(/^[A-Za-z0-9_-]{43}$/u);
    expect(minted.ticketHash).toMatch(/^[0-9a-f]{64}$/u);
    expect(minted.ticketHash).toBe(linkInitiationTicketHash(minted.ticket));
    expect(minted.ticketHash).not.toContain(minted.ticket);
    expect(minted.providerAttempt).toMatch(/^[A-Za-z0-9_-]{43}$/u);
    expect(minted.providerAttemptHash).toBe(linkInitiationTokenHash(minted.providerAttempt));
    expect(minted.providerAttempt).not.toBe(minted.ticket);
  });

  it("builds the Atum-origin bounce from the clean registered claim origin", () => {
    const ticket = "T".repeat(43);
    const attempt = "A".repeat(43);
    expect(linkInitiationStartUrl(ticket, attempt, {
      ATUM_CLAIM_REDEMPTION_URL: "https://atum.example/link/claim",
    })).toBe(`https://atum.example/link/start?t=${ticket}&a=${attempt}`);
    expect(linkInitiationStartUrl(ticket, attempt, {
      ATUM_CLAIM_REDEMPTION_URL: "http://atum.example/link/claim",
    })).toBeNull();
  });

  it("seals exact user and app identity under a distinct authenticated-encryption purpose", () => {
    const key = Buffer.alloc(32, 7);
    const binding = { initiation_id: INITIATION_ID, user_id: USER_ID, app_id: APP_ID, issued_at: Date.now() };
    const sealed = sealLinkInitiationBinding(binding, key);
    expect(openLinkInitiationBinding(sealed, key)).toEqual(binding);
    // Tamper in the decoded bytes. Rewriting the last base64url character
    // can leave the decoded bytes identical, so the string form is not
    // reliably a modification at all: this assertion passed without ever
    // corrupting the ciphertext.
    const tampered = Buffer.from(sealed, "base64url");
    const last = tampered.length - 1;
    tampered.writeUInt8(tampered.readUInt8(last) ^ 0x01, last);
    expect(openLinkInitiationBinding(tampered.toString("base64url"), key)).toBeNull();
    expect(openLinkInitiationBinding(sealed, Buffer.alloc(32, 8))).toBeNull();
  });

  it("returns the Atum bounce only after the service RPC durably issues the row", async () => {
    process.env.ATUM_CLAIM_REDEMPTION_URL = "https://atum.example/link/claim";
    const rpc = vi.fn(async () => ({ data: { initiation_id: INITIATION_ID }, error: null }));
    const service = { schema: () => ({ rpc }) };
    const issued = await issueLinkInitiation(service as never, USER_ID, APP_ID, "desktop");
    expect(issued?.authorizeUrl).toMatch(/^https:\/\/atum\.example\/link\/start\?t=/u);
    expect(issued?.authorizeUrl).not.toContain("moon");
    expect(rpc).toHaveBeenCalledWith("issue_app_link_initiation_v2", expect.objectContaining({
      target_user_id: USER_ID,
      target_app_id: APP_ID,
      candidate_origin: "desktop",
      candidate_ticket_hash: expect.stringMatching(/^[0-9a-f]{64}$/u),
      candidate_provider_attempt_hash: expect.stringMatching(/^[0-9a-f]{64}$/u),
      ticket_ttl_seconds: 120,
      binding_ttl_seconds: 1800,
    }));
    delete process.env.ATUM_CLAIM_REDEMPTION_URL;
  });
});

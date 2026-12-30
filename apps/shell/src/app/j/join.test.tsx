// @vitest-environment node
import { renderToStaticMarkup } from "react-dom/server";
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ acceptLanguage: null as string | null }));
vi.mock("server-only", () => ({}));
vi.mock("next/headers", () => ({ headers: async () => new Headers(state.acceptLanguage ? { "accept-language": state.acceptLanguage } : {}) }));

import LegacyTeamInvitePage from "./[token]/page";
import { JoinView } from "./join-view";
import TeamInvitePage, { metadata } from "./page";

const token = "A".repeat(43);
const view = (landing: Parameters<typeof JoinView>[0]["landing"], language: "vi" | "en" = "vi", withToken: string | null = token) =>
  renderToStaticMarkup(<JoinView language={language} landing={landing} token={withToken} origin="https://atumplatform.com" />);

describe("team invite handoff view", () => {
  it("keeps the invite and recovery views Atum-branded in both languages", () => {
    for (const locale of ["en", "vi"] as const) {
      for (const landing of ["share", "email", "unavailable", "unknown", "reading"] as const) {
        const html = view(landing, locale);
        expect(html).toContain("Atum");
        expect(html.normalize("NFKC")).not.toMatch(/(?:hermes|nous|t3)|t3code|nousresearch/i);
      }
    }
  });

  it("defaults to Vietnamese and offers the deep link first with a first-party download fallback", () => {
    const html = view("share");
    expect(html).toContain("Bạn được mời vào một nhóm trên Atum");
    expect(html).toContain("Mở trong Atum");
    expect(html).toContain(`href="atum://join/${token}"`);
    expect(html).toContain('rel="noreferrer"');
    expect(html).toContain('href="https://atumplatform.com/download"');
    expect(html).toContain('lang="vi"');
    expect(html.match(new RegExp(token, "gu"))).toHaveLength(1);
    expect(html).not.toMatch(/(?:src|href)="https:\/\/(?!atumplatform\.com)/u);
  });

  it("renders English, and the language switch is a button that cannot drop the fragment", () => {
    const html = view("share", "en");
    expect(html).toContain("You&#x27;re invited to a team on Atum");
    expect(html).toContain("Open in Atum");
    expect(html).toContain("<button");
    expect(html).not.toContain("?lang=");
  });

  it("tells an email invitee to use the invited address and never promises instant access", () => {
    const html = view("email", "en");
    expect(html).toContain("sent to your email address");
    expect(html).toContain("once it confirms the address is verified");
    expect(html).toContain(`href="atum://join/${token}"`);
  });

  it("gives the finite post-install recovery step on both usable variants", () => {
    for (const landing of ["share", "email"] as const) {
      expect(view(landing, "en")).toContain("Come back to this same link");
      expect(view(landing, "vi")).toContain("quay lại đúng liên kết này");
    }
  });

  it("shows a dead end for an unavailable invite without the deep link, the token or a reason", () => {
    const html = view("unavailable", "en");
    expect(html).toContain("This invite is no longer available");
    expect(html).not.toContain("atum://");
    expect(html).not.toContain(token);
    expect(html).toContain("Download Atum");
  });

  it("treats a failed lookup as the neutral page, not as expiry", () => {
    const html = view("unknown", "en");
    expect(html).toContain(`href="atum://join/${token}"`);
    expect(html).not.toContain("no longer available");
  });

  it("shows no deep link while still reading, or when there is no token", () => {
    expect(view("reading")).not.toContain("atum://");
    expect(view("share", "vi", null)).not.toContain("atum://");
  });
});

describe("join pages never see or render the token", () => {
  beforeEach(() => { state.acceptLanguage = null; });

  it("renders the fragment page without any token, in the Accept-Language or ?lang language", async () => {
    state.acceptLanguage = "en-GB,en;q=0.9";
    const html = renderToStaticMarkup(await TeamInvitePage({}));
    expect(html).toContain("lang=\"en\"");
    expect(html).not.toContain("atum://");
    const vi = renderToStaticMarkup(await TeamInvitePage({ searchParams: Promise.resolve({ lang: "vi" }) }));
    expect(vi).toContain("lang=\"vi\"");
  });

  it("serves the legacy path for a well-formed token without ever putting the token in the HTML", async () => {
    const html = renderToStaticMarkup(await LegacyTeamInvitePage({ params: Promise.resolve({ token }) }));
    expect(html).not.toContain(token);
    expect(html).not.toContain("atum://");
  });

  it("rejects malformed, short, and oversized legacy tokens before rendering", async () => {
    for (const bad of ["not base64url!".padEnd(43, "A"), "A".repeat(42), "A".repeat(129)]) {
      await expect(LegacyTeamInvitePage({ params: Promise.resolve({ token: bad }) }))
        .rejects.toMatchObject({ digest: expect.stringContaining("404") });
    }
  });

  it("declares noindex metadata", () => {
    expect(metadata.robots).toMatchObject({ index: false, follow: false, noarchive: true });
  });
});

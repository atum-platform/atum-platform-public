import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const auth = vi.hoisted(() => ({ user: null as { id: string } | null, calls: 0 }));
const navigation = vi.hoisted(() => ({ login: vi.fn(), returning: vi.fn() }));

vi.mock("@/lib/supabase/client", () => ({
  createClient: () => { auth.calls++; return { auth: { getUser: async () => ({ data: { user: auth.user } }) } }; },
}));

vi.mock("@/lib/claims/browser", async (importOriginal) => ({
  ...await importOriginal<typeof import("@/lib/claims/browser")>(),
  navigateToClaimLogin: navigation.login,
  navigateToClaimReturn: navigation.returning,
}));

import { CLAIM_RESUME_STORAGE_KEY } from "@/lib/claims/browser";
import ClaimRedemptionPage from "./page";

const TOKEN = "t".repeat(43);
const CLAIM_ID = "50000000-0000-4000-8000-000000000021";
const CSRF = "c".repeat(43);

function resume(overrides: Record<string, unknown> = {}) {
  return JSON.stringify({
    claim_id: CLAIM_ID,
    app_display_name: "Moon",
    expires_at: new Date(Date.now() + 10 * 60_000).toISOString(),
    csrf: CSRF,
    saved_at_ms: Date.now(),
    redeemed_at_ms: null,
    ...overrides,
  });
}

describe("claim redemption login continuation", () => {
  beforeEach(() => {
    auth.user = null;
    auth.calls = 0;
    window.localStorage.clear();
    window.sessionStorage.clear();
    window.localStorage.setItem("atum.locale", "en");
    window.history.replaceState(null, "", "/link/claim");
    document.cookie = "atum_link_initiation_present=; path=/link/claim; max-age=0";
    document.cookie = "atum_matrix_link_hint=; path=/link/claim; max-age=0";
    navigation.login.mockReset();
    navigation.returning.mockReset();
  });

  afterEach(() => {
    cleanup();
    vi.unstubAllGlobals();
  });

  it.each([
    `http://127.0.0.1:54321/atum/app-link/${"P".repeat(43)}?code=${"C".repeat(43)}&initiation_id=${CLAIM_ID}`,
    `https://api.atumplatform.com/atum/app-link/${"P".repeat(43)}?code=${"C".repeat(43)}&initiation_id=${CLAIM_ID}`,
  ])("Matrix browser return hands off possession to the exact native callback without GoTrue: %s", async (redirect) => {
    document.cookie = "atum_matrix_link_hint=1; path=/link/claim";
    window.history.replaceState(null, "", `/link/claim#${TOKEN}`);
    const handoff=vi.fn().mockResolvedValue(new Response(JSON.stringify({redirect}), {status:200}));
    vi.stubGlobal("fetch",handoff);
    render(<ClaimRedemptionPage />);
    expect(await screen.findByText(/Return to Atum to review/)).toBeTruthy();
    expect(window.location.hash).toBe(""); expect(auth.calls).toBe(0);
    expect(handoff).toHaveBeenCalledExactlyOnceWith("/api/identity/claims/matrix-handoff",expect.objectContaining({body:JSON.stringify({claim_token:TOKEN})}));
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toBeNull();
    expect(screen.queryByRole("button",{name:"Connect"})).toBeNull();
    expect(navigation.returning).toHaveBeenCalledExactlyOnceWith(window.location,redirect);
  });

  it("never navigates a Matrix handoff to a foreign destination", async () => {
    document.cookie = "atum_matrix_link_hint=1; path=/link/claim";
    window.history.replaceState(null, "", `/link/claim#${TOKEN}`);
    vi.stubGlobal("fetch",vi.fn().mockResolvedValue(new Response(JSON.stringify({redirect:"https://foreign.example/steal"}),{status:200})));
    render(<ClaimRedemptionPage />);
    await screen.findByText("Connecting is unavailable right now. Please try again later.");
    expect(auth.calls).toBe(0);
    expect(navigation.returning).not.toHaveBeenCalled();
  });

  it("removes the raw token, stores only bounded resume state, and resumes after sign-in", async () => {
    window.history.replaceState(null, "", `/link/claim#${TOKEN}`);
    const inspect = vi.fn().mockResolvedValue(new Response(JSON.stringify({
      claim_id: CLAIM_ID,
      expires_at: new Date(Date.now() + 10 * 60_000).toISOString(),
      app: { display_name: "Moon" },
    }), { status: 200, headers: { "x-atum-claim-csrf": CSRF } }));
    vi.stubGlobal("fetch", inspect);

    const first = render(<ClaimRedemptionPage />);
    expect((await screen.findByRole("link", { name: "Sign in to continue" })).getAttribute("href"))
      .toBe("/login?next=%2Flink%2Fclaim");
    expect(window.location.hash).toBe("");
    const stored = window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY);
    expect(stored).toContain(CLAIM_ID);
    expect(stored).not.toContain(TOKEN);
    first.unmount();

    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    inspect.mockClear();
    inspect.mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByRole("button", { name: "Connect" })).toBeTruthy();
    expect(inspect).toHaveBeenCalledWith("/api/identity/claims/complete", expect.objectContaining({ method: "POST" }));
  });

  it("redeems explicitly, returns once, and retains bounded manual-continuation state", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    const returnUri = "https://moon.example.test/atum/linked";
    const redeem = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ status: "redeemed" }), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({
        claim_id: CLAIM_ID,
        status: "redeemed",
        return_uri: returnUri,
        auto: true,
      }), { status: 200 }));
    vi.stubGlobal("fetch", redeem);

    render(<ClaimRedemptionPage />);
    fireEvent.click(await screen.findByRole("button", { name: "Connect" }));
    expect(await screen.findByText("Your Moon account is connected.")).toBeTruthy();
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain(CLAIM_ID);
    expect(await screen.findByRole("link", { name: "Return to Moon" })).toHaveProperty("href", returnUri);
    expect(navigation.returning).toHaveBeenCalledWith(window.location, returnUri);
    expect(redeem).toHaveBeenCalledWith("/api/identity/claims/redeem", expect.objectContaining({
      method: "POST",
      headers: expect.objectContaining({ "x-atum-claim-csrf": CSRF }),
    }));
  });

  it.each([0, 503])("keeps consent available without claiming redemption when the cosmetic probe fails with %i", async (status) => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn().mockImplementation(() => status === 0
      ? Promise.reject(new Error("offline"))
      : Promise.resolve(new Response(JSON.stringify({ error: "return_unavailable" }), { status }))));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByRole("button", { name: "Connect" })).toBeTruthy();
    expect(screen.queryByText(/account is connected/u)).toBeNull();
  });

  it.each([
    ["transient network", () => Promise.reject(new Error("offline"))],
    ["stale initiation", () => Promise.resolve(new Response(
      JSON.stringify({ status: "not_eligible" }),
      { status: 409, headers: { "content-type": "application/json" } },
    ))],
    ["service outage", () => Promise.resolve(new Response(
      JSON.stringify({ error: "temporarily_unavailable" }),
      { status: 503, headers: { "content-type": "application/json" } },
    ))],
  ])("falls back to explicit consent when automatic completion hits %s", async (_label, probe) => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    document.cookie = "atum_link_initiation_present=1; path=/link/claim";
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockImplementationOnce(probe));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByRole("button", { name: "Connect" })).toBeTruthy();
    expect(screen.queryByText("Connecting is unavailable right now. Please try again later.")).toBeNull();
  });

  it("does not mark the claim redeemed when auto-connect follows a non-JSON success response", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    document.cookie = "atum_link_initiation_present=1; path=/link/claim";
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response("<!doctype html><title>Sign in</title>", {
        status: 200,
        headers: { "content-type": "text/html" },
      })));

    render(<ClaimRedemptionPage />);

    expect(await screen.findByRole("button", { name: "Connect" })).toBeTruthy();
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain('"redeemed_at_ms":null');
    expect(screen.queryByText(
      "Your account is connected, but Atum could not return to the app. You can close this tab.",
    )).toBeNull();
  });

  it("finishes an eligible desktop-origin link without rendering a second consent control", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    document.cookie = "atum_link_initiation_present=1; path=/link/claim";
    const returnUri = "https://moon.example.test/atum/linked";
    const requests = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ status: "redeemed" }), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({
        claim_id: CLAIM_ID,
        status: "redeemed",
        return_uri: returnUri,
        auto: true,
      }), { status: 200 }));
    vi.stubGlobal("fetch", requests);

    render(<ClaimRedemptionPage />);

    expect(await screen.findByText("Your Moon account is connected.")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Connect" })).toBeNull();
    expect(requests).toHaveBeenNthCalledWith(2,
      "/api/identity/claims/auto-connect",
      expect.objectContaining({
        method: "POST",
        headers: { "x-atum-claim-csrf": CSRF },
      }),
    );
    expect(navigation.returning).toHaveBeenCalledWith(window.location, returnUri);
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain('"redeemed_at_ms":');
  });

  it("keeps membership recovery instead of showing a misleading Connect fallback", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    document.cookie = "atum_link_initiation_present=1; path=/link/claim";
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(
        JSON.stringify({ error: "membership_inactive" }),
        { status: 403, headers: { "content-type": "application/json" } },
      )));

    render(<ClaimRedemptionPage />);

    expect(await screen.findByRole("link", { name: "Check Atum account" })).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Connect" })).toBeNull();
  });

  it("clears tab continuation when automatic completion proves the claim is terminal", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    document.cookie = "atum_link_initiation_present=1; path=/link/claim";
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(
        JSON.stringify({ error: "claim_expired" }),
        { status: 410, headers: { "content-type": "application/json" } },
      )));

    render(<ClaimRedemptionPage />);

    expect(await screen.findByText(
      "This connection request is no longer usable. Start again from the app.",
    )).toBeTruthy();
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toBeNull();
  });

  it("renders the wrong-account recovery when the desktop initiation belongs to another Atum user", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000002" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    document.cookie = "atum_link_initiation_present=1; path=/link/claim";
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ status: "wrong_account" }), { status: 409 })));

    render(<ClaimRedemptionPage />);

    expect(await screen.findByText(
      "You are signed in to a different Atum account from the one that started this connection.",
    )).toBeTruthy();
    expect(screen.getByRole("button", { name: "Switch Atum account" })).toBeTruthy();
  });

  it("rebinds the claim server-side before navigating to sign in as the initiating account", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000002" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    document.cookie = "atum_link_initiation_present=1; path=/link/claim";
    const requests = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ status: "wrong_account" }), { status: 409 }))
      .mockResolvedValueOnce(new Response(null, { status: 204 }));
    vi.stubGlobal("fetch", requests);

    render(<ClaimRedemptionPage />);
    fireEvent.click(await screen.findByRole("button", { name: "Switch Atum account" }));

    await waitFor(() => expect(requests).toHaveBeenCalledWith(
      "/api/identity/claims/account-switch",
      expect.objectContaining({
        method: "POST",
        headers: { "x-atum-claim-csrf": CSRF },
      }),
    ));
    expect(navigation.login).toHaveBeenCalledWith(window.location);
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain(CLAIM_ID);
  });

  it("keeps the user on Atum when the server cannot prepare the account switch", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000002" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    document.cookie = "atum_link_initiation_present=1; path=/link/claim";
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ status: "wrong_account" }), { status: 409 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "temporarily_unavailable" }), { status: 503 })));

    render(<ClaimRedemptionPage />);
    fireEvent.click(await screen.findByRole("button", { name: "Switch Atum account" }));

    expect(await screen.findByText("Connecting is unavailable right now. Please try again later.")).toBeTruthy();
    expect(navigation.login).not.toHaveBeenCalled();
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain(CLAIM_ID);
  });

  it.each([400, 405])("keeps an unredeemed claim actionable after completion status %i", async (status) => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response(
      JSON.stringify({ error: "invalid_request" }),
      { status },
    )));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByRole("button", { name: "Connect" })).toBeTruthy();
  });

  it("keeps consent available when a successful cosmetic probe has a malformed body", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response("not-json", { status: 200 })));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByRole("button", { name: "Connect" })).toBeTruthy();
    expect(screen.queryByText(/account is connected/u)).toBeNull();
  });

  it("requires sign-in when the completion endpoint returns its reachable 401", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response(
      JSON.stringify({ error: "unauthorized" }),
      { status: 401 },
    )));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByRole("link", { name: "Sign in to continue" })).toBeTruthy();
  });

  it("shows connected-but-no-return only when the completion handoff proves redemption", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response(
      JSON.stringify({ error: "return_unavailable" }),
      { status: 409 },
    )));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByText(
      "Your account is connected, but Atum could not return to the app. You can close this tab.",
    )).toBeTruthy();
  });

  it("retains honest redeemed state after the ten-minute return cookie expires", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume({
      redeemed_at_ms: Date.now() - 11 * 60_000,
    }));
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response(
      JSON.stringify({ error: "invalid_request" }),
      { status: 400 },
    )));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByText(
      "Your account is connected, but Atum could not return to the app. You can close this tab.",
    )).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Connect" })).toBeNull();
  });

  it("persists redeemed UX state before a post-redeem completion outage", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ status: "redeemed" }), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "return_unavailable" }), { status: 503 })));
    render(<ClaimRedemptionPage />);
    fireEvent.click(await screen.findByRole("button", { name: "Connect" }));
    expect(await screen.findByText(
      "Your account is connected, but Atum could not return to the app. You can close this tab.",
    )).toBeTruthy();
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain('"redeemed_at_ms":');
  });

  it("does not mark explicit redemption complete when redeem returns a non-JSON 2xx", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response("<!doctype html><title>Sign in</title>", { status: 200 })));
    render(<ClaimRedemptionPage />);
    fireEvent.click(await screen.findByRole("button", { name: "Connect" }));
    expect(await screen.findByText("Connecting is unavailable right now. Please try again later.")).toBeTruthy();
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain('"redeemed_at_ms":null');
  });

  it("fails closed and clears a stale or malformed resume record", async () => {
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume({
      saved_at_ms: Date.now() - 16 * 60_000 - 1,
    }));
    vi.stubGlobal("fetch", vi.fn());
    render(<ClaimRedemptionPage />);
    expect(await screen.findByText("This connection request is no longer usable. Start again from the app.")).toBeTruthy();
    await waitFor(() => expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toBeNull());
  });

  it("never falls back to an older claim when a new token cannot be inspected", async () => {
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    window.history.replaceState(null, "", `/link/claim#${TOKEN}`);
    vi.stubGlobal("fetch", vi.fn().mockRejectedValue(new Error("offline")));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByText("Connecting is unavailable right now. Please try again later.")).toBeTruthy();
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toBeNull();
  });

  it("treats an unexpected inspection server failure as retryable unavailability", async () => {
    window.history.replaceState(null, "", `/link/claim#${TOKEN}`);
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response(null, { status: 502 })));
    render(<ClaimRedemptionPage />);
    expect(await screen.findByText("Connecting is unavailable right now. Please try again later.")).toBeTruthy();
  });

  it("retains a still-valid claim and requires re-authentication when the session expires", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "unauthorized" }), { status: 401 })));
    render(<ClaimRedemptionPage />);
    fireEvent.click(await screen.findByRole("button", { name: "Connect" }));
    expect(await screen.findByRole("link", { name: "Sign in to continue" })).toBeTruthy();
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain(CLAIM_ID);
  });

  it("preserves the claim and offers membership setup for an inactive account", async () => {
    auth.user = { id: "50000000-0000-4000-8000-000000000001" };
    window.sessionStorage.setItem(CLAIM_RESUME_STORAGE_KEY, resume());
    vi.stubGlobal("fetch", vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: "invalid_request" }), { status: 400 }))
      .mockResolvedValueOnce(new Response(
        JSON.stringify({ error: "membership_inactive" }),
        { status: 403, headers: { "content-type": "application/json" } },
      )));
    render(<ClaimRedemptionPage />);
    fireEvent.click(await screen.findByRole("button", { name: "Connect" }));
    const setup = await screen.findByRole("link", { name: "Check Atum account" });
    expect(setup.getAttribute("href")).toBe("/?next=%2Flink%2Fclaim");
    expect(window.sessionStorage.getItem(CLAIM_RESUME_STORAGE_KEY)).toContain(CLAIM_ID);
  });
});

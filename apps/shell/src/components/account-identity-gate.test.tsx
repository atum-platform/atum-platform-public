import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import {
  AccountIdentityGate,
  identityMembershipCheckUnavailable,
  identityNextPath,
} from "./account-identity-gate";

const { signOutMock } = vi.hoisted(() => ({ signOutMock: vi.fn(async () => ({ error: null })) }));
vi.mock("@/lib/supabase/client", () => ({
  createClient: () => ({ auth: { signOut: signOutMock } }),
}));

function response(status: number, body: unknown): Response {
  return { ok: status >= 200 && status < 300, status, json: async () => body } as Response;
}

afterEach(() => {
  cleanup();
  window.history.replaceState({}, "", "/");
  window.localStorage.clear();
  signOutMock.mockClear();
  vi.unstubAllGlobals();
});

describe("AccountIdentityGate", () => {
  it("accepts only same-origin membership-resume targets", () => {
    expect(identityNextPath("?next=%2Finvite%2Fopaque-token%3Fsource%3Demail"))
      .toBe("/invite/opaque-token?source=email");
    expect(identityNextPath("?next=https%3A%2F%2Fevil.test")).toBeNull();
    expect(identityNextPath("?next=%2F%2Fevil.test")).toBeNull();
    expect(identityNextPath("?next=%2F%5Cevil.test")).toBeNull();
    expect(identityNextPath("?next=%2F%2F%2Fevil.test")).toBeNull();
    expect(identityNextPath("?next=%2F")).toBeNull();
  });

  it("recognizes only a safe middleware-produced unavailable stop", () => {
    expect(identityMembershipCheckUnavailable(
      "?membership_check=unavailable&next=%2Finvite%2Fopaque-token",
    )).toBe(true);
    expect(identityMembershipCheckUnavailable("?membership_check=unavailable&next=%2F%5Cevil.test"))
      .toBe(false);
    expect(identityMembershipCheckUnavailable("?next=%2Finvite%2Fopaque-token")).toBe(false);
  });

  it("stops an unavailable membership check without automatically following next", async () => {
    window.history.replaceState(
      {},
      "",
      "/?membership_check=unavailable&next=%2Finvite%2Fopaque-token",
    );
    const fetchMock = vi.fn();
    vi.stubGlobal("fetch", fetchMock);

    render(<AccountIdentityGate><div>private shell</div></AccountIdentityGate>);

    expect(await screen.findByRole("button", { name: "Thử lại" })).toBeTruthy();
    expect(fetchMock).not.toHaveBeenCalled();
    expect(screen.queryByText("private shell")).toBeNull();
    expect(window.location.pathname).toBe("/");
  });

  it("keeps the app closed and presents a typed identity failure", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => response(409, { error: "identifier_conflict" })));
    render(<AccountIdentityGate><div>private shell</div></AccountIdentityGate>);

    expect(screen.queryByText("private shell")).toBeNull();
    expect((await screen.findByRole("alert")).textContent).toContain("đã được liên kết");
    expect(screen.queryByText("private shell")).toBeNull();
    expect(screen.queryByRole("button", { name: "Thử lại" })).toBeNull();
    expect(screen.getByRole("button", { name: "Đăng xuất" })).toBeTruthy();
  });

  it("retries a temporary failure and reveals the shell only after identity succeeds", async () => {
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(response(503, { error: "membership_sync_failed" }))
      .mockResolvedValueOnce(response(200, { membership: { membership_status: "active" } }));
    vi.stubGlobal("fetch", fetchMock);
    render(<AccountIdentityGate><div>private shell</div></AccountIdentityGate>);

    fireEvent.click(await screen.findByRole("button", { name: "Thử lại" }));
    await waitFor(() => expect(screen.getByText("private shell")).toBeTruthy());
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it("routes an expired session back to sign in instead of offering a futile retry", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => response(401, { error: "unauthorized" })));
    render(<AccountIdentityGate><div>private shell</div></AccountIdentityGate>);

    const link = await screen.findByRole("link", { name: "Đăng nhập" });
    expect(link.getAttribute("href")).toBe("/login");
    expect(screen.queryByRole("button", { name: "Thử lại" })).toBeNull();
  });

  it.each(["membership_deleted", "membership_suspended"])(
    "offers sign-out instead of futile retry for %s",
    async (error) => {
      vi.stubGlobal("fetch", vi.fn(async () => response(403, { error })));
      render(<AccountIdentityGate><div>private shell</div></AccountIdentityGate>);

      expect(await screen.findByRole("button", { name: "Đăng xuất" })).toBeTruthy();
      expect(screen.queryByRole("button", { name: "Thử lại" })).toBeNull();
      expect(screen.queryByText("private shell")).toBeNull();
    },
  );

  it("keeps an operator-fixable membership configuration failure retryable", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => response(503, { error: "membership_configuration_missing" })));
    render(<AccountIdentityGate><div>private shell</div></AccountIdentityGate>);

    expect(await screen.findByRole("button", { name: "Thử lại" })).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Đăng xuất" })).toBeNull();
    expect(screen.queryByText("private shell")).toBeNull();
  });

  it("uses the persisted English locale on the membership wall", async () => {
    window.localStorage.setItem("atum.locale", "en");
    vi.stubGlobal("fetch", vi.fn(async () => response(403, { error: "membership_suspended" })));
    render(<AccountIdentityGate><div>private shell</div></AccountIdentityGate>);

    expect((await screen.findByRole("alert")).textContent).toContain("suspended");
    expect(screen.getByRole("button", { name: "Sign out" })).toBeTruthy();
  });
});

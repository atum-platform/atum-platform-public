import { renderToString } from "react-dom/server";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const auth = vi.hoisted(() => ({ oauth: vi.fn() }));

vi.mock("@/lib/supabase/client", () => ({
  createClient: () => ({
    auth: {
      signInWithOAuth: auth.oauth,
      signInWithPassword: vi.fn(),
    },
  }),
}));

import LoginPage from "./page";

describe("login claim continuation", () => {
  beforeEach(() => {
    process.env.NEXT_PUBLIC_GOOGLE_AUTH_ENABLED = "true";
    auth.oauth.mockReset();
    auth.oauth.mockResolvedValue({ error: null });
    window.history.replaceState(null, "", "/login");
  });

  afterEach(() => {
    cleanup();
    vi.unstubAllGlobals();
  });

  it("server-renders disabled buttons (fields stay enabled) until hydration can handle clicks", () => {
    const html = document.createElement("div");
    html.innerHTML = renderToString(<LoginPage />);
    const buttons = html.querySelectorAll("button");
    expect(buttons.length).toBeGreaterThan(0);
    for (const button of buttons) expect(button.hasAttribute("disabled")).toBe(true);
    for (const field of html.querySelectorAll("input")) expect(field.hasAttribute("disabled")).toBe(false);

    render(<LoginPage />);
    expect(screen.getByRole("button", { name: "English" }).hasAttribute("disabled")).toBe(false);
    expect(screen.getByRole("textbox", { name: "Email" }).hasAttribute("disabled")).toBe(false);
    expect(screen.getByRole("button", { name: "Đăng nhập với Google" }).hasAttribute("disabled")).toBe(false);
  });

  it("carries the exact claim destination through Google OAuth", async () => {
    window.history.replaceState(null, "", "/login?next=%2Flink%2Fclaim");
    render(<LoginPage />);
    fireEvent.click(screen.getByRole("button", { name: "Đăng nhập với Google" }));
    await waitFor(() => expect(auth.oauth).toHaveBeenCalledWith({
      provider: "google",
      options: { redirectTo: "http://localhost:3000/auth/callback?next=%2Flink%2Fclaim" },
    }));
  });

  it("drops external destinations before starting OAuth", async () => {
    window.history.replaceState(null, "", "/login?next=https%3A%2F%2Fevil.test");
    render(<LoginPage />);
    fireEvent.click(screen.getByRole("button", { name: "Đăng nhập với Google" }));
    await waitFor(() => expect(auth.oauth).toHaveBeenCalledWith({
      provider: "google",
      options: { redirectTo: "http://localhost:3000/auth/callback" },
    }));
  });

  it("shows the age and legal-acceptance line in the active language", () => {
    render(<LoginPage />);
    const expectLegalLinks = (terms: string, privacy: string) => {
      expect(screen.getByRole("link", { name: terms }).getAttribute("href")).toBe("https://www.atumplatform.com/terms");
      expect(screen.getByRole("link", { name: privacy }).getAttribute("href")).toBe("https://www.atumplatform.com/privacy");
    };
    expect(screen.getByText(/từ 18 tuổi trở lên/u)).toBeTruthy();
    expectLegalLinks("Điều khoản sử dụng", "Chính sách quyền riêng tư");

    fireEvent.click(screen.getByRole("button", { name: "English" }));
    expect(screen.getByText(/you're 18 or older/u)).toBeTruthy();
    expectLegalLinks("Terms", "Privacy Policy");
  });

  it("carries no closed-testing notice in either language and keeps sign-in available", () => {
    render(<LoginPage />);
    expect(screen.queryByText(/thử nghiệm kín/u)).toBeNull();
    expect(screen.getByRole("button", { name: "Đăng nhập với Google" })).toBeTruthy();
    expect(screen.getByRole("button", { name: "Đăng nhập" })).toBeTruthy();

    fireEvent.click(screen.getByRole("button", { name: "English" }));
    expect(screen.queryByText(/closed beta/iu)).toBeNull();
    expect(screen.getByRole("button", { name: "Sign in with Google" })).toBeTruthy();
  });
});

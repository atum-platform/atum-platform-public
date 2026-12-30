import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";

import { messages } from "@/i18n/messages";

import { DesktopAuthPanel } from "./page";

const DEEP_LINK = "atum://auth-callback/abcdefghijklmnop?code=abc123";

describe("desktop OAuth completion branding", () => {
  afterEach(cleanup);

  it("keeps the successful handoff inside the Atum product surface", () => {
    const { container } = render(
      <DesktopAuthPanel
        copy={messages.en.desktopAuth}
        handoff={{ ok: true, deepLink: DEEP_LINK, outcome: "success" }}
        opened
      />,
    );

    expect(screen.getByText("Atum", { selector: "span" })).toBeTruthy();
    expect(screen.getByRole("heading", { name: "You're signed in" })).toBeTruthy();
    expect(screen.getByRole("link", { name: "Open Atum again" }).getAttribute("href")).toBe(DEEP_LINK);
    expect(container.innerHTML.normalize("NFKC")).not.toMatch(/(?:hermes|nous|t3)|t3code|nousresearch/i);
  });

  it("uses the same branded shell for an invalid handoff without offering a deep link", () => {
    render(
      <DesktopAuthPanel
        copy={messages.en.desktopAuth}
        handoff={{ ok: false, reason: "missing_result" }}
        opened={false}
      />,
    );

    expect(screen.getByRole("heading", { name: "Invalid link" })).toBeTruthy();
    expect(screen.queryByRole("link")).toBeNull();
  });

  it("uses neutral failure copy while preserving the denied deep-link handoff", () => {
    render(
      <DesktopAuthPanel
        copy={messages.en.desktopAuth}
        handoff={{ ok: true, deepLink: "atum://auth-callback/abcdefghijklmnop?error=server_error", outcome: "error" }}
        opened={false}
      />,
    );

    expect(screen.getByRole("heading", { name: "Sign-in not completed" })).toBeTruthy();
    expect(screen.getByText(/couldn't be completed/i)).toBeTruthy();
    expect(screen.getByRole("link", { name: "Open Atum" })).toBeTruthy();
  });
});

import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { AppLinkManager } from "./app-link-manager";

function app(state: "never_linked" | "linked" | "unlinked") {
  return [{ app_id: "moon", display_name: "Moon", state }];
}

function json(value: unknown, status = 200) {
  return new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } });
}

describe("AppLinkManager", () => {
  afterEach(() => {
    cleanup();
    window.localStorage.clear();
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  it("loads the exact public app state without showing internal identity material", async () => {
    window.localStorage.setItem("atum.locale", "en");
    const fetchMock = vi.fn().mockResolvedValue(json(app("linked")));
    vi.stubGlobal("fetch", fetchMock);

    render(<AppLinkManager navigate={vi.fn()} />);

    expect(await screen.findByRole("heading", { name: "Moon" })).toBeTruthy();
    expect(screen.getByText("Connected")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Disconnect" })).toBeTruthy();
    expect(document.body.textContent).not.toContain("pairwise");
    expect(document.body.textContent).not.toContain("installation");
    expect(fetchMock).toHaveBeenCalledWith("/api/identity/apps", { cache: "no-store" });
  });

  it("requires an explicit confirmation and projects a successful disconnect locally", async () => {
    window.localStorage.setItem("atum.locale", "en");
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(json(app("linked")))
      .mockResolvedValueOnce(json({ state: "unlinked" }));
    vi.stubGlobal("fetch", fetchMock);
    render(<AppLinkManager navigate={vi.fn()} />);

    fireEvent.click(await screen.findByRole("button", { name: "Disconnect" }));
    expect(screen.getByText("Disconnect Moon?")).toBeTruthy();
    const confirmation = screen.getByRole("group", { name: "Disconnect Moon?" });
    expect(document.activeElement).toBe(within(confirmation).getByRole("button", { name: "Disconnect" }));
    expect(fetchMock).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
    expect(screen.queryByText("Disconnect Moon?")).toBeNull();
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole("button", { name: "Disconnect" })));
    expect(fetchMock).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole("button", { name: "Disconnect" }));
    fireEvent.click(within(screen.getByRole("group", { name: "Disconnect Moon?" })).getByRole("button", { name: "Disconnect" }));
    expect(await screen.findByText("Disconnected")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Reconnect" })).toBeTruthy();
    expect(fetchMock).toHaveBeenNthCalledWith(2, "/api/identity/apps/moon/disconnect", {
      method: "POST",
      cache: "no-store",
    });
  });

  it.each([
    ["never_linked", "Connect"],
    ["unlinked", "Reconnect"],
  ] as const)("starts the existing Moon handoff from %s", async (state, label) => {
    window.localStorage.setItem("atum.locale", "en");
    const navigate = vi.fn();
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(json(app(state)))
      .mockResolvedValueOnce(json({ authorize_url: "https://moon.example/atum/connect" }));
    vi.stubGlobal("fetch", fetchMock);
    render(<AppLinkManager navigate={navigate} />);

    fireEvent.click(await screen.findByRole("button", { name: label }));
    await waitFor(() => expect(navigate).toHaveBeenCalledWith("https://moon.example/atum/connect"));
    expect(fetchMock).toHaveBeenNthCalledWith(2, "/api/moon/connect/start", {
      method: "POST",
      cache: "no-store",
    });
  });

  it("keeps the current link when disconnect fails", async () => {
    window.localStorage.setItem("atum.locale", "en");
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(json(app("linked")))
      .mockResolvedValueOnce(json({ error: "temporarily_unavailable" }, 503));
    vi.stubGlobal("fetch", fetchMock);
    render(<AppLinkManager navigate={vi.fn()} />);

    fireEvent.click(await screen.findByRole("button", { name: "Disconnect" }));
    fireEvent.click(within(screen.getByRole("group", { name: "Disconnect Moon?" })).getByRole("button", { name: "Disconnect" }));
    expect((await screen.findByRole("alert")).textContent).toContain("current link is unchanged");
    expect(screen.getByText("Connected")).toBeTruthy();
  });

  it("explains when no matching Moon account is available instead of suggesting a retry", async () => {
    window.localStorage.setItem("atum.locale", "en");
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(json(app("never_linked")))
      .mockResolvedValueOnce(json({ error: "match_not_available" }, 409));
    vi.stubGlobal("fetch", fetchMock);
    render(<AppLinkManager navigate={vi.fn()} />);

    fireEvent.click(await screen.findByRole("button", { name: "Connect" }));
    expect(await screen.findByText(/No matching Moon account was found/)).toBeTruthy();
    expect(screen.queryByText(/Please try again/)).toBeNull();
    expect(screen.getByRole("button", { name: "Connect" })).not.toHaveProperty("disabled", true);
  });

  it("recovers the connect control when navigation does not leave the page", async () => {
    window.localStorage.setItem("atum.locale", "en");
    const navigate = vi.fn();
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(json(app("never_linked")))
      .mockResolvedValueOnce(json({ authorize_url: "https://moon.example/atum/connect" }));
    vi.stubGlobal("fetch", fetchMock);
    render(<AppLinkManager navigate={navigate} />);

    const button = await screen.findByRole("button", { name: "Connect" });
    vi.useFakeTimers();
    fireEvent.click(button);
    await vi.waitFor(() => expect(navigate).toHaveBeenCalledOnce());
    expect(screen.getByRole("button", { name: "Opening…" })).toHaveProperty("disabled", true);
    await act(async () => { await vi.advanceTimersByTimeAsync(10_000); });
    expect(screen.getByRole("button", { name: "Connect" })).not.toHaveProperty("disabled", true);
  });

  it("redirects an unauthenticated visitor back through login with a fixed continuation", async () => {
    const navigate = vi.fn();
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(json({ error: "unauthorized" }, 401)));
    render(<AppLinkManager navigate={navigate} />);

    await waitFor(() => expect(navigate).toHaveBeenCalledWith("/login?next=%2Flink%2Fapps"));
  });

  it("distinguishes rollout concealment from a retryable load failure", async () => {
    window.localStorage.setItem("atum.locale", "en");
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(json({ error: "not_found" }, 404))
      .mockResolvedValueOnce(new Response("bad gateway", { status: 502 }))
      .mockResolvedValueOnce(json(app("never_linked")));
    vi.stubGlobal("fetch", fetchMock);

    const view = render(<AppLinkManager navigate={vi.fn()} />);
    expect(await screen.findByText("App connections are not available for this account yet.")).toBeTruthy();
    view.unmount();

    render(<AppLinkManager navigate={vi.fn()} />);
    fireEvent.click(await screen.findByRole("button", { name: "Try again" }));
    expect(await screen.findByRole("button", { name: "Connect" })).toBeTruthy();
  });

  it("distinguishes membership attention and rejects malformed successful data", async () => {
    window.localStorage.setItem("atum.locale", "en");
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(json({ error: "membership_inactive" }, 403))
      .mockResolvedValueOnce(json([{ app_id: "moon", display_name: "Moon", state: "pending" }]));
    vi.stubGlobal("fetch", fetchMock);

    const view = render(<AppLinkManager navigate={vi.fn()} />);
    expect(await screen.findByText(/account needs attention/)).toBeTruthy();
    view.unmount();
    render(<AppLinkManager navigate={vi.fn()} />);
    expect(await screen.findByText(/No connection was changed/)).toBeTruthy();
    expect(screen.queryByRole("heading", { name: "Moon" })).toBeNull();
  });

  it("uses Vietnamese by default, exposes a language toggle, and renders an empty state", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(json([])));
    render(<AppLinkManager navigate={vi.fn()} />);

    expect(await screen.findByText("Chưa có ứng dụng nào để quản lý.")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "English" }));
    expect(screen.getByText("There are no apps to manage yet.")).toBeTruthy();
    expect(window.localStorage.getItem("atum.locale")).toBe("en");
    expect(document.querySelector("ul")).toBeNull();
  });
});

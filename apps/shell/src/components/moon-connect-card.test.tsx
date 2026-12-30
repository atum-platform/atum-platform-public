import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { MoonConnectCard } from "./moon-connect-card";

describe("MoonConnectCard", () => {
  afterEach(() => {
    cleanup();
    window.localStorage.clear();
    vi.unstubAllGlobals();
  });

  it("does no work while the migration flag is off", () => {
    const fetchMock = vi.fn();
    vi.stubGlobal("fetch", fetchMock);
    render(<MoonConnectCard enabled={false} />);
    expect(fetchMock).not.toHaveBeenCalled();
    expect(screen.queryByRole("heading", { name: "Connect Moon" })).toBeNull();
  });

  it("renders only for an exact matched candidate and persists dismissal", async () => {
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ status: "available" }), { status: 200 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ status: "dismissed" }), { status: 200 }));
    vi.stubGlobal("fetch", fetchMock);
    window.localStorage.setItem("atum.locale", "en");
    render(<MoonConnectCard enabled />);
    expect(await screen.findByRole("heading", { name: "Connect Moon" })).toBeTruthy();
    expect(fetchMock).toHaveBeenNthCalledWith(1, "/api/moon/connect/candidate", {
      method: "POST",
      cache: "no-store",
    });
    fireEvent.click(screen.getByRole("button", { name: "Not now" }));
    await waitFor(() => expect(screen.queryByRole("heading", { name: "Connect Moon" })).toBeNull());
    expect(fetchMock).toHaveBeenLastCalledWith("/api/moon/connect/dismiss", { method: "POST" });
  });

  it("stays invisible for unmatched and provider-failure responses", async () => {
    for (const response of [
      new Response(JSON.stringify({ status: "none" }), { status: 200 }),
      new Response(JSON.stringify({ error: "match_provider_unavailable" }), { status: 503 }),
    ]) {
      vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response));
      const view = render(<MoonConnectCard enabled />);
      await waitFor(() => expect(fetch).toHaveBeenCalledTimes(1));
      expect(screen.queryByRole("heading", { name: "Connect Moon" })).toBeNull();
      view.unmount();
    }
  });
});

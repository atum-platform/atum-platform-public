import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { messages } from "@/i18n/messages";
import { MemoryPane } from "./memory-pane";

const moon = { id: "app-moon", slug: "moon", display_name: "Moon", verification_tier: "verified", status: "active" };
const andy = { id: "app-andy", slug: "andy", display_name: "Andy", verification_tier: "verified", status: "active" };
const entry = {
  id: "10000000-0000-4000-8000-000000000001",
  content: "A retained memory",
  category: "relationship",
  sensitivity: "normal",
  source_app_id: moon.id,
  source_specialist: "moon",
  source_kind: "user_stated",
  source_date: "2026-07-12",
  created_at: "2026-08-10T08:30:00.000Z",
};
const grant = {
  app_id: moon.id,
  category: "relationship",
  sensitivity_ceiling: "normal",
  grant_version: 2,
  granted_at: "2026-08-01T00:00:00.000Z",
  revoked_at: null,
};
const access = {
  entry_id: entry.id,
  target_app_id: moon.id,
  category: "relationship",
  grant_version: 2,
  read_at: "2026-08-09T10:00:00.000Z",
};

function response(status: number, body: unknown) {
  return { ok: status >= 200 && status < 300, status, json: async () => body } as Response;
}

function renderPane(onClose = vi.fn(), onModalChange = vi.fn(), overrides: Partial<Parameters<typeof MemoryPane>[0]> = {}) {
  return render(<MemoryPane copy={messages.en.shell} locale="en" onClose={onClose} onModalChange={onModalChange} {...overrides} />);
}

afterEach(() => {
  cleanup();
  window.localStorage.removeItem("atum.memory.scope");
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe("MemoryPane", () => {
  it("renders skeletons without empty copy while the first load is pending", () => {
    vi.stubGlobal("fetch", vi.fn(() => new Promise(() => undefined)));
    renderPane();
    expect(screen.getByRole("status", { name: "Loading shared memory…" })).toBeTruthy();
    expect(screen.queryByText(/No shared memory yet/)).toBeNull();
    expect(screen.getByRole("tab", { name: "All" }).hasAttribute("disabled")).toBe(true);
  });

  it("renders empty only after success and treats 401 as sign-in, not empty", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, { entries: [], grants: [], apps: [], accesses: [] })));
    const view = renderPane();
    expect(await screen.findByText(/No shared memory yet/)).toBeTruthy();
    expect(screen.getByText("No app can read your memory yet.")).toBeTruthy();
    view.unmount();

    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(401, { error: "unauthorized" })));
    renderPane();
    expect(await screen.findByText("Sign in to see your shared memory.")).toBeTruthy();
    expect(screen.queryByText(/No shared memory yet/)).toBeNull();
  });

  it("offers configured grant categories before an app has written an entry or held a grant", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, { entries: [], grants: [], apps: [moon], accesses: [] })));
    renderPane();

    expect(await screen.findByText("No app can read your memory yet.")).toBeTruthy();
    expect(screen.getByRole("combobox", { name: "Relationships" })).toBeTruthy();
    expect(screen.getByRole("combobox", { name: "Astrology & spiritual" })).toBeTruthy();
  });

  it("restores a persisted live app scope only after the app list loads", async () => {
    window.localStorage.setItem("atum.memory.scope", moon.id);
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, {
      entries: [entry], grants: [grant], apps: [moon], accesses: [],
    })));
    renderPane();

    await waitFor(() => expect(screen.getByRole("tab", { name: "Moon" }).getAttribute("aria-selected")).toBe("true"));
    expect(window.localStorage.getItem("atum.memory.scope")).toBe(moon.id);
    expect(screen.getByText("What does Moon know about you?")).toBeTruthy();
  });

  it("opens pre-scoped to Andy, focuses a grant control, and states the post-grant limit", async () => {
    const onReturnToConversation = vi.fn();
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(response(200, { entries: [], grants: [], apps: [moon, andy], accesses: [] }))
      .mockResolvedValueOnce(response(200, { ok: true }))
      .mockResolvedValueOnce(response(200, {
        entries: [],
        grants: [{ ...grant, app_id: andy.id, category: "life_event" }],
        apps: [moon, andy],
        accesses: [],
      }));
    vi.stubGlobal("fetch", fetchMock);
    renderPane(vi.fn(), vi.fn(), {
      scopeRequest: { appSlug: "andy", appName: "Andy", requestId: 1 },
      onReturnToConversation,
    });

    const control = await screen.findByRole("combobox", { name: "Life events" });
    await waitFor(() => expect(screen.getByRole("tab", { name: "Andy" }).getAttribute("aria-selected")).toBe("true"));
    await waitFor(() => expect(document.activeElement).toBe(control));
    expect(screen.getByRole("group", { name: "Andy" })).toBeTruthy();
    expect(window.localStorage.getItem("atum.memory.scope")).toBeNull();

    fireEvent.change(control, { target: { value: "normal" } });
    expect(await screen.findByText("Access granted. The previous answer does not change — ask again so Andy can use this.")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Back to the conversation" }));
    expect(onReturnToConversation).toHaveBeenCalledOnce();
    fireEvent.click(screen.getByRole("tab", { name: "Moon" }));
    expect(screen.queryByText("Access granted. The previous answer does not change — ask again so Andy can use this.")).toBeNull();
  });

  it("consumes a pre-scope request once and preserves later manual navigation across reload", async () => {
    const payload = { entries: [], grants: [], apps: [moon, andy], accesses: [] };
    const fetchMock = vi.fn().mockResolvedValue(response(200, payload));
    vi.stubGlobal("fetch", fetchMock);
    renderPane(vi.fn(), vi.fn(), { scopeRequest: { appSlug: "andy", appName: "Andy", requestId: 41 } });

    await waitFor(() => expect(screen.getByRole("tab", { name: "Andy" }).getAttribute("aria-selected")).toBe("true"));
    fireEvent.click(screen.getByRole("tab", { name: "Moon" }));
    expect(window.localStorage.getItem("atum.memory.scope")).toBe(moon.id);
    act(() => window.dispatchEvent(new Event("online")));
    await waitFor(() => expect(fetchMock.mock.calls.length).toBeGreaterThan(1));
    expect(screen.getByRole("tab", { name: "Moon" }).getAttribute("aria-selected")).toBe("true");
  });

  it("falls back truthfully when the requested app has no available grant controls", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, { entries: [], grants: [], apps: [moon], accesses: [] })));
    renderPane(vi.fn(), vi.fn(), { scopeRequest: { appSlug: "andy", appName: "Andy", requestId: 42 } });

    expect(await screen.findByText("Andy's access controls could not be opened. You can still review existing access.")).toBeTruthy();
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole("heading", { name: "Shared memory" })));
  });

  it("renders the exact Vietnamese post-grant confirmation", async () => {
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(response(200, { entries: [], grants: [], apps: [andy], accesses: [] }))
      .mockResolvedValueOnce(response(200, { ok: true }))
      .mockResolvedValueOnce(response(200, {
        entries: [], grants: [{ ...grant, app_id: andy.id, category: "life_event" }], apps: [andy], accesses: [],
      }));
    vi.stubGlobal("fetch", fetchMock);
    render(<MemoryPane copy={messages.vi.shell} locale="vi" scopeRequest={{ appSlug: "andy", appName: "Andy", requestId: 43 }} onClose={vi.fn()} onModalChange={vi.fn()} />);

    const control = await screen.findByRole("combobox", { name: "Sự kiện cuộc sống" });
    fireEvent.change(control, { target: { value: "normal" } });
    expect(await screen.findByText("Đã cấp quyền. Câu trả lời vừa rồi không đổi — hãy hỏi lại để Andy dùng thông tin này.")).toBeTruthy();
  });

  it("names the app that actually received a grant", async () => {
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(response(200, { entries: [], grants: [], apps: [moon], accesses: [] }))
      .mockResolvedValueOnce(response(200, { ok: true }))
      .mockResolvedValueOnce(response(200, {
        entries: [], grants: [{ ...grant, app_id: moon.id }], apps: [moon], accesses: [],
      }));
    vi.stubGlobal("fetch", fetchMock);
    renderPane();

    const control = await screen.findByRole("combobox", { name: "Relationships" });
    fireEvent.change(control, { target: { value: "normal" } });
    expect(await screen.findByText("Access granted. The previous answer does not change — ask again so Moon can use this.")).toBeTruthy();
    expect(screen.queryByText(/Andy can use this/)).toBeNull();
  });

  it("does not claim memory is empty when the selected app can read zero existing entries", async () => {
    const career = { ...entry, id: "career-only", content: "Existing but not readable", category: "career" };
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, {
      entries: [career], grants: [grant], apps: [moon], accesses: [],
    })));
    renderPane();
    fireEvent.click(await screen.findByRole("tab", { name: "Moon" }));

    expect(screen.getByText("0 entries · 1 category granted")).toBeTruthy();
    expect(screen.queryByText(/No shared memory yet/)).toBeNull();
    expect(screen.queryByText("Existing but not readable")).toBeNull();
  });

  it("rejects malformed entry dates as a load failure instead of crashing the pane", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, {
      entries: [{ ...entry, created_at: "not-a-date" }], grants: [grant], apps: [moon], accesses: [],
    })));
    renderPane();

    expect(await screen.findByText(/Shared memory could not be loaded/)).toBeTruthy();
    expect(screen.queryByText("A retained memory")).toBeNull();
    expect(screen.queryByText(/No shared memory yet/)).toBeNull();
  });

  it("keeps prior content on reload failure and disables writes while offline", async () => {
    const fetchMock = vi.fn().mockResolvedValue(response(200, { entries: [entry], grants: [grant], apps: [moon], accesses: [] }));
    vi.stubGlobal("fetch", fetchMock);
    vi.spyOn(window.navigator, "onLine", "get").mockReturnValue(false);
    renderPane();
    expect(await screen.findByText("A retained memory")).toBeTruthy();

    act(() => window.dispatchEvent(new Event("offline")));
    expect(await screen.findByText(/You are offline/)).toBeTruthy();
    expect(screen.getByText("A retained memory")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Delete" }).hasAttribute("disabled")).toBe(true);
  });

  it("uses Atum receipt time, labels the app claim, scopes by live grants, and protects sensitive content", async () => {
    const sensitive = { ...entry, id: "10000000-0000-4000-8000-000000000002", content: "Private detail", sensitivity: "sensitive" };
    const ungranted = { ...entry, id: "10000000-0000-4000-8000-000000000003", content: "Not readable by Moon", category: "career" };
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, {
      entries: [entry, sensitive, ungranted], grants: [grant], apps: [moon], accesses: [access],
    })));
    renderPane();

    expect(await screen.findByText("A retained memory")).toBeTruthy();
    expect(screen.getAllByText(/Atum recorded this at/)).toHaveLength(3);
    expect(screen.getAllByText(/Moon says this happened on/)).toHaveLength(3);
    expect(screen.getByText(/Moon read this once on/)).toBeTruthy();
    expect(screen.getByText("Private detail").className).toContain("invisible");
    expect(screen.getByText("Private detail").getAttribute("aria-hidden")).toBe("true");
    fireEvent.click(screen.getByRole("button", { name: "Show content" }));
    expect(screen.getByText("Private detail")).toBeTruthy();

    fireEvent.click(screen.getByRole("tab", { name: "Moon" }));
    expect(screen.getByText("What does Moon know about you?")).toBeTruthy();
    expect(screen.getByText("1 entry · 1 category granted")).toBeTruthy();
    expect(screen.queryByText("Private detail")).toBeNull();
    expect(screen.queryByText("Not readable by Moon")).toBeNull();
    expect(window.localStorage.getItem("atum.memory.scope")).toBe(moon.id);
  });

  it("uses at-least receipts for capped history and fails unknown sensitivity toward privacy", async () => {
    const unknown = { ...entry, content: "Unknown private detail", sensitivity: "future_secret" };
    const accesses = Array.from({ length: 500 }, (_, index) => ({ ...access, read_at: `2026-08-09T10:${String(index % 60).padStart(2, "0")}:00.000Z` }));
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, { entries: [unknown], grants: [grant], apps: [moon], accesses })));
    renderPane();

    expect(await screen.findByText(/This version of Atum does not understand some entries/)).toBeTruthy();
    expect(screen.getByText(/Moon read this at least 500 times/)).toBeTruthy();
    expect(screen.getByText("Unknown private detail").className).toContain("invisible");
    expect(screen.getByText("Unknown private detail").getAttribute("aria-hidden")).toBe("true");
    expect(screen.getByRole("button", { name: "Show content" })).toBeTruthy();
  });

  it("states measured revocation blast radius and preserves the live-grant truth on failure", async () => {
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(response(200, { entries: [entry], grants: [grant], apps: [moon], accesses: [access] }))
      .mockResolvedValueOnce(response(400, { error: "grant_update_failed" }));
    vi.stubGlobal("fetch", fetchMock);
    renderPane();
    const control = await screen.findByRole("combobox", { name: "Relationships" });
    fireEvent.change(control, { target: { value: "" } });

    expect(screen.getByRole("alertdialog")).toBeTruthy();
    expect(screen.getByText(/Moon has read 1 entry in “Relationships”/)).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Revoke access" }));
    expect(await screen.findByText("Access was not revoked. Moon can still read “Relationships”.")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Try revoking again" })).toBeTruthy();
  });

  it("keeps entry truncation separate from exact access-history evidence", async () => {
    const cappedEntries = [entry, ...Array.from({ length: 199 }, (_, index) => ({
      ...entry,
      id: `career-${index}`,
      content: `Career ${index}`,
      category: "career",
    }))];
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, {
      entries: cappedEntries, grants: [grant], apps: [moon], accesses: [access],
    })));
    renderPane();
    fireEvent.click(await screen.findByRole("tab", { name: "Moon" }));

    expect(screen.getByText(/Showing the 200 most recent entries/)).toBeTruthy();
    expect(screen.getByText("1 entry · 1 category granted")).toBeTruthy();
    fireEvent.change(screen.getByRole("combobox", { name: "Relationships" }), { target: { value: "" } });
    expect(screen.getByText(/Moon has read 1 entry in “Relationships”/)).toBeTruthy();
    expect(screen.queryByText(/read history is too long/)).toBeNull();
  });

  it("reports and focuses delete and grant failures at the affected control", async () => {
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(response(200, { entries: [entry], grants: [], apps: [moon], accesses: [] }))
      .mockResolvedValueOnce(response(400, { error: "delete_failed" }))
      .mockResolvedValueOnce(response(400, { error: "grant_failed" }));
    vi.stubGlobal("fetch", fetchMock);
    renderPane();

    fireEvent.click(await screen.findByRole("button", { name: "Delete" }));
    fireEvent.click(screen.getByRole("button", { name: "Delete entry" }));
    const deleteAlert = await screen.findByText(/This entry was not deleted/);
    await waitFor(() => expect(document.activeElement).toBe(deleteAlert.parentElement));

    fireEvent.change(screen.getByRole("combobox", { name: "Relationships" }), { target: { value: "normal" } });
    const grantAlert = await screen.findByText("Access was not granted. Moon's permissions are unchanged.");
    await waitFor(() => expect(document.activeElement).toBe(grantAlert));
  });

  it("requires confirmation before restoring a revoked sensitive grant", async () => {
    const confirm = vi.spyOn(window, "confirm").mockReturnValue(false);
    const fetchMock = vi.fn().mockResolvedValue(response(200, {
      entries: [entry],
      grants: [{ ...grant, sensitivity_ceiling: "sensitive", revoked_at: "2026-08-10T09:00:00.000Z" }],
      apps: [moon],
      accesses: [],
    }));
    vi.stubGlobal("fetch", fetchMock);
    renderPane();

    fireEvent.click(await screen.findByRole("button", { name: "Grant again" }));
    expect(confirm).toHaveBeenCalledOnce();
    expect(fetchMock).toHaveBeenCalledOnce();
  });

  it("uses Escape to cancel the nested alert without closing the Memory pane", async () => {
    const onClose = vi.fn();
    const onModalChange = vi.fn();
    const outerEscape = vi.fn();
    document.addEventListener("keydown", outerEscape);
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue(response(200, {
      entries: [entry], grants: [grant], apps: [moon], accesses: [access],
    })));
    renderPane(onClose, onModalChange);
    fireEvent.change(await screen.findByRole("combobox", { name: "Relationships" }), { target: { value: "" } });

    expect(screen.getByRole("alertdialog")).toBeTruthy();
    expect(screen.getByRole("alertdialog").parentElement?.className).toContain("fixed");
    expect(onModalChange).toHaveBeenLastCalledWith(true);
    const cancel = screen.getByRole("button", { name: "Go back" });
    cancel.focus();
    fireEvent.keyDown(cancel, { key: "Escape" });
    expect(screen.queryByRole("alertdialog")).toBeNull();
    expect(onClose).not.toHaveBeenCalled();
    expect(outerEscape).not.toHaveBeenCalled();
    expect(screen.getByRole("heading", { name: "Shared memory" })).toBeTruthy();
    await waitFor(() => expect(onModalChange).toHaveBeenLastCalledWith(false));
    document.removeEventListener("keydown", outerEscape);
  });
});

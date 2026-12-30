import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { messages } from "@/i18n/messages";
import { GrantDeniedCard } from "./grant-denied-card";

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("GrantDeniedCard", () => {
  it("offers the honest unnamed-category route and dismisses only this turn", async () => {
    const onGrant = vi.fn();
    const view = render(<div id="turn-1" tabIndex={-1}><GrantDeniedCard turnKey="turn-1" messageElementId="turn-1" appName="Andy" copy={messages.en.shell} onGrant={onGrant} /></div>);

    expect(screen.getByText("Andy cannot read one category of your shared memory, so this answer is incomplete.")).toBeTruthy();
    expect(screen.queryByText(/Health/)).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Grant Andy access" }));
    expect(onGrant).toHaveBeenCalledOnce();
    fireEvent.click(screen.getByRole("button", { name: "Not now" }));
    expect(screen.queryByRole("status")).toBeNull();
    await waitFor(() => expect(document.activeElement?.id).toBe("turn-1"));

    view.rerender(<div id="turn-2" tabIndex={-1}><GrantDeniedCard turnKey="turn-2" messageElementId="turn-2" appName="Andy" copy={messages.en.shell} onGrant={onGrant} /></div>);
    expect(screen.getByRole("status")).toBeTruthy();
  });

  it("names the approved app in the refusal and grant action", () => {
    render(<GrantDeniedCard turnKey="turn-moon" messageElementId="turn-moon" appName="Moon" copy={messages.en.shell} onGrant={vi.fn()} />);

    expect(screen.getByText("Moon cannot read one category of your shared memory, so this answer is incomplete.")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Grant Moon access" })).toBeTruthy();
  });

  it("keeps the grant affordance readable but inert and announced while offline", async () => {
    const onGrant = vi.fn();
    vi.spyOn(window.navigator, "onLine", "get").mockReturnValue(false);
    render(<GrantDeniedCard turnKey="turn-1" messageElementId="turn-1" appName="Andy" copy={messages.en.shell} onGrant={onGrant} />);

    const grant = screen.getByRole("button", { name: "Grant Andy access" });
    expect(grant.getAttribute("aria-disabled")).toBe("true");
    expect(screen.getByText("A connection is required to grant access.")).toBeTruthy();
    await waitFor(() => expect(screen.getByRole("status").textContent).toContain("A connection is required to grant access."));
    fireEvent.click(grant);
    expect(onGrant).not.toHaveBeenCalled();
    await waitFor(() => expect(screen.getByRole("status").textContent).toContain("A connection is required to grant access."));

    act(() => window.dispatchEvent(new Event("online")));
    expect(grant.getAttribute("aria-disabled")).toBe("false");
  });

  it("renders the exact Vietnamese unnamed-category refusal without inventing a category", async () => {
    render(<GrantDeniedCard turnKey="turn-vi" messageElementId="turn-vi" appName="Andy" copy={messages.vi.shell} onGrant={vi.fn()} />);

    await waitFor(() => expect(screen.getByRole("status").textContent).toBe("Andy chưa được đọc một nhóm trong trí nhớ chung, nên câu trả lời này chưa đầy đủ."));
    expect(screen.getByRole("button", { name: "Cấp quyền cho Andy" })).toBeTruthy();
    expect(screen.getByRole("button", { name: "Để sau" })).toBeTruthy();
  });
});

import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { AssistantNamingGate, generateAssistantHandle } from "./assistant-naming-gate";

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

function renderGate() {
  const onComplete = vi.fn();
  const fetchMock = vi.fn(async () => ({ ok: true, status: 200, json: async () => ({}) }) as Response);
  vi.stubGlobal("fetch", fetchMock);
  vi.stubGlobal("matchMedia", () => ({ matches: true }) as MediaQueryList);
  render(<AssistantNamingGate defaultAvatar={<span />} locale="vi" onComplete={onComplete} />);

  return { fetchMock, onComplete };
}

function bodyOf(fetchMock: ReturnType<typeof vi.fn>) {
  return JSON.parse((fetchMock.mock.calls.at(-1)?.[1] as RequestInit).body as string);
}

describe("the assistant naming gate", () => {
  it("generates handles only from its own closed word list", () => {
    const shape = /^(an|binh|sang|xanh|vui|am|hien|minh)-(sen|mai|may|song|tre|thong|sao|nang)-[1-9]\d{3}$/u;

    for (let attempt = 0; attempt < 200; attempt += 1) {
      expect(generateAssistantHandle()).toMatch(shape);
    }
  });

  /*
   * #REGRESSION: both exits used to persist the generated display handle as
   * the assistant's NAME, marked done — so an account that declined to name
   * its assistant ended up with one called `hien-sao-6974` in the roster and
   * chat header, recorded as a deliberate choice.
   */
  it("records a deflection when the naming question is skipped", async () => {
    const { fetchMock } = renderGate();

    await waitFor(() => expect(screen.getByRole("dialog")).toBeTruthy());
    const skip = screen.getAllByRole("button").at(-1)!
    fireEvent.click(skip);

    await waitFor(() => expect(fetchMock).toHaveBeenCalled());
    const body = bodyOf(fetchMock);
    expect(body).toEqual({ skipped: true });
    expect(body.assistant_name).toBeUndefined();
  });

  it("records a deflection when the field is submitted empty", async () => {
    const { fetchMock } = renderGate();

    await waitFor(() => expect(screen.getByRole("dialog")).toBeTruthy());
    fireEvent.submit(document.querySelector("#assistant-naming-form")!);

    await waitFor(() => expect(fetchMock).toHaveBeenCalled());
    expect(bodyOf(fetchMock)).toEqual({ skipped: true });
  });

  it("still sends a name the person actually typed", async () => {
    const { fetchMock } = renderGate();

    await waitFor(() => expect(screen.getByRole("dialog")).toBeTruthy());
    fireEvent.change(screen.getByRole("textbox"), { target: { value: "  Bơ  " } });
    fireEvent.submit(document.querySelector("#assistant-naming-form")!);

    await waitFor(() => expect(fetchMock).toHaveBeenCalled());
    expect(bodyOf(fetchMock)).toEqual({ assistant_name: "Bơ" });
  });
});

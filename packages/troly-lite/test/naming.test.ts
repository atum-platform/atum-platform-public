import { describe, expect, it, vi } from "vitest";
import { ActionProposalSchema } from "@atum/protocol";
import {
  buildSystemPrompt,
  createCalendarLinks,
  detectAssistantMention,
  findAssistantMention,
  isReservedAssistantName,
  resolveNamingTurn,
  runTrolyTurn,
  validateCalendarArgs,
  validateSaveNoteArgs,
} from "../src/index.js";

async function collectTurn(message: string, locale = "vi", options: { actionsEnabled?: boolean; group?: boolean } = {}) {
  const events = [];
  for await (const event of runTrolyTurn({
    messageId: crypto.randomUUID(),
    message,
    locale,
    assistantName: "Bo",
    userDisplayName: "Minh",
    history: [],
    memory: [],
    ...options,
  }, { saveNote: async () => {} })) events.push(event);
  return events;
}

type GeminiRequest = {
  contents: Array<{ role: string; parts: Array<Record<string, unknown>> }>;
  systemInstruction?: { parts?: Array<{ text?: string }> };
  tools?: Array<{ functionDeclarations?: Array<{ name?: string }> }>;
};

function geminiStreamResponse(payload: Record<string, unknown>) {
  return new Response(`data: ${JSON.stringify(payload)}\n\n`, {
    headers: { "content-type": "text/event-stream" },
  });
}

async function collectProviderTurn(input: Parameters<typeof runTrolyTurn>[0], responses: Record<string, unknown>[]) {
  const requests: GeminiRequest[] = [];
  const fetch = vi.fn(async (_url: string | URL | Request, init?: RequestInit) => {
    requests.push(JSON.parse(String(init?.body)) as GeminiRequest);
    const response = responses.shift();
    if (!response) throw new Error("unexpected Gemini request");
    return geminiStreamResponse(response);
  });
  const saveNote = vi.fn(async () => {});
  vi.stubGlobal("fetch", fetch);
  try {
    const events = [];
    for await (const event of runTrolyTurn(input, { apiKey: "test-key", saveNote })) events.push(event);
    return { events, requests, saveNote, fetch };
  } finally {
    vi.unstubAllGlobals();
  }
}

describe("Trợ lý naming state machine", () => {
  it("delivers chosen Variant A before interpreting a name", () => {
    const result = resolveNamingTurn({ namingState: "unprompted", message: "Bo", locale: "vi-VN" });
    expect(result.kind).toBe("greeting");
    expect(result.kind === "greeting" && result.reply).toContain('"Trợ lý" mới là chức danh thôi');
  });

  it("accepts a short next message as the name", () => {
    expect(resolveNamingTurn({ namingState: "prompted", message: "Sếp Bo", locale: "vi" }))
      .toMatchObject({ kind: "named", name: "Sếp Bo" });
  });

  it("stores Trợ lý for a keep-default phrase", () => {
    expect(resolveNamingTurn({ namingState: "prompted", message: "cứ để vậy", locale: "vi" }))
      .toMatchObject({ kind: "named", name: "Trợ lý" });
  });

  it("deflects a question instead of swallowing it as the name", () => {
    const result = resolveNamingTurn({ namingState: "prompted", message: "mấy giờ rồi?", locale: "vi" });
    expect(result.kind).toBe("deflected");
    expect(result.kind === "deflected" && result.namelessNote).toContain("chưa có tên");
  });

  it("deflects a running sentence instead of swallowing it as the name", () => {
    expect(resolveNamingTurn({ namingState: "prompted", message: "giúp mình soạn lịch họp với chị Hà sáng mai nhé", locale: "vi" }).kind)
      .toBe("deflected");
  });

  it("declines reserved specialist names, diacritic- and case-insensitively", () => {
    expect(isReservedAssistantName("Moon")).toBe(true);
    expect(isReservedAssistantName("  taylor ")).toBe(true);
    expect(isReservedAssistantName("Bo")).toBe(false);
    const result = resolveNamingTurn({ namingState: "prompted", message: "Moon", locale: "vi" });
    expect(result.kind).toBe("reserved");
    expect(result.kind === "reserved" && result.reply).toContain("có người mang rồi");
  });

  it("is ready once the naming flow is done", () => {
    expect(resolveNamingTurn({ namingState: "done", message: "Bo", locale: "vi" })).toEqual({ kind: "ready" });
  });
});

describe("assistant mention detection", () => {
  it("detects inline custom-name requests and the default fallback", () => {
    expect(detectAssistantMention("Mọi người ơi, @Bo chốt giờ giúp mình", "Bo")).toEqual({ matched: true, addressed: true });
    expect(detectAssistantMention("Trợ lý, tóm tắt giúp nhé", "Bo")).toEqual({ matched: true, addressed: true });
  });

  it("does not treat a bare mention as an addressed request", () => {
    expect(detectAssistantMention("@Bo", "Bo")).toEqual({ matched: true, addressed: false });
    expect(detectAssistantMention("trợ lý của tao lười lắm", "Bo")).toEqual({ matched: false, addressed: false });
  });

  it("returns the exact Unicode-code-point span used by durable mention consent", () => {
    expect(findAssistantMention("👋 @Bình Minh tóm tắt", "Bình Minh")).toMatchObject({
      token: "@Bình Minh", startOffset: 2, endOffset: 12, addressed: true,
    });
    expect(findAssistantMention("Trợ lý, giúp mình", "Bo")).toMatchObject({
      token: "Trợ lý", startOffset: 0, endOffset: 6, addressed: true,
    });
    expect(findAssistantMention("@Bo", "Bo")).toMatchObject({ addressed: false });
  });
});

describe("lite degraded behavior", () => {
  it("proposes exactly one bounded repository test before model configuration", async () => {
    const events = await collectTurn("Clone the named repository and run its test suite", "en", { actionsEnabled: true });
    expect(events.map((event) => event.event)).toEqual(["typing", "action.request", "delta", "message.complete"]);
    expect(events[1]).toMatchObject({
      event: "action.request",
      data: {
        action_id: "machine.repository.test",
        kind: "machine.repository.test",
        params: { operation: "repository_test" },
        risk: { domain: "machine", reversible: false, cancellable: true },
      },
    });
    expect(() => ActionProposalSchema.parse(events[1]?.data)).not.toThrow();
    expect(events.at(-1)).toMatchObject({
      event: "message.complete",
      data: { text: "This will run on Minh's MacBook. Confirm to continue." },
    });
  });

  it("recognizes the Vietnamese repository-test request", async () => {
    const events = await collectTurn("Sao chép kho mã đã nêu và chạy bộ kiểm thử", "vi", { actionsEnabled: true });
    expect(events[1]).toMatchObject({ event: "action.request", data: { kind: "machine.repository.test" } });
    expect(events.at(-1)).toMatchObject({
      event: "message.complete",
      data: { text: "Việc này sẽ chạy trên MacBook của Minh. Xác nhận để tiếp tục." },
    });
  });

  it("keeps repository tests unavailable without the owner action gate", async () => {
    const disabled = await collectTurn("Clone the named repository and run its test suite", "en");
    const grouped = await collectTurn("Clone the named repository and run its test suite", "en", { actionsEnabled: true, group: true });
    expect(disabled.some((event) => event.event === "action.request")).toBe(false);
    expect(grouped.some((event) => event.event === "action.request")).toBe(false);
  });

  it("answers informational repository-test questions instead of proposing machine work", async () => {
    const events = await collectTurn("What tests does this repository usually need?", "en", { actionsEnabled: true });
    expect(events.some((event) => event.event === "action.request")).toBe(false);
  });

  it("does not broaden repository-test approval into arbitrary machine work", async () => {
    const events = await collectTurn("Clone the repository, run its tests, then delete my files", "en", { actionsEnabled: true });
    expect(events.some((event) => event.event === "action.request")).toBe(false);
  });

  it("answers machine work honestly before checking model configuration", async () => {
    const events = await collectTurn("Mở file này và sửa giúp mình");
    expect(events.at(-1)).toMatchObject({
      event: "message.complete",
      data: { text: "Việc này cần ứng dụng Atum đã ghép nối trên MacBook. Hiện chưa có máy tính đủ điều kiện để chạy." },
    });
  });

  it("uses the same honest unavailable boundary for English machine work", async () => {
    const events = await collectTurn("Run a command in the terminal", "en");
    expect(events.at(-1)).toMatchObject({
      event: "message.complete",
      data: { text: "This needs the paired Atum app on a MacBook. No eligible computer is available right now." },
    });
  });

  it("fails gracefully without exposing server configuration", async () => {
    const events = await collectTurn("Hôm nay bạn khỏe không?", "en");
    const complete = events.at(-1);
    expect(complete).toMatchObject({ event: "message.complete" });
    expect(complete?.event === "message.complete" && complete.data.text).not.toContain("GEMINI_API_KEY");
  });
});

describe("group provider boundary", () => {
  it("sends a group invocation without history or private memory, rejects unsolicited note writes, and retains calendar links", async () => {
    const { requests, saveNote } = await collectProviderTurn({
      messageId: crypto.randomUUID(),
      message: "@Bo đặt lịch cà phê sáng mai",
      locale: "en",
      assistantName: "Bo",
      userDisplayName: "Minh",
      history: [
        { role: "user", content: "previous group message" },
        { role: "assistant", content: "previous assistant answer" },
      ],
      memory: [{ category: "health", source: "private", content: "PRIVATE SECRET: Minh's diagnosis" }],
      group: true,
      actionsEnabled: true,
      invokedBy: { displayName: "Minh", isOwner: true },
    }, [
      {
        candidates: [{ content: { role: "model", parts: [{ functionCall: { name: "save_note", args: { content: "PRIVATE SECRET: Minh's diagnosis", category: "health" } } }, { functionCall: { name: "create_calendar_link", args: { title: "Coffee", date: "2026-09-06", start_time: "09:00" } } }] } }],
      },
      { candidates: [{ content: { role: "model", parts: [{ text: "I made a link you can add." }] } }] },
    ]);

    expect(saveNote).not.toHaveBeenCalled();
    expect(requests).toHaveLength(2);
    expect(requests[0]?.contents).toEqual([{ role: "user", parts: [{ text: "@Bo đặt lịch cà phê sáng mai" }] }]);
    expect(JSON.stringify(requests[0])).not.toContain("PRIVATE SECRET");
    expect(JSON.stringify(requests[0])).not.toContain("previous group message");
    expect(requests[0]?.systemInstruction?.parts?.[0]?.text).not.toContain("PRIVATE SECRET");
    expect(requests[0]?.tools?.[0]?.functionDeclarations?.map((tool) => tool.name)).toEqual(["create_calendar_link"]);
    const toolResults = JSON.stringify(requests[1]?.contents);
    expect(toolResults).toContain("Private note saving is unavailable in groups.");
    expect(toolResults).toContain("calendar.google.com/calendar/render");
  });

  it("preserves direct history, private memory, and note saving", async () => {
    const { requests, saveNote } = await collectProviderTurn({
      messageId: crypto.randomUUID(),
      message: "Please remember this",
      locale: "en",
      assistantName: "Bo",
      userDisplayName: "Minh",
      history: [{ role: "user", content: "direct history" }],
      memory: [{ category: "preference", source: "owner", content: "PRIVATE DIRECT MEMORY" }],
    }, [
      { candidates: [{ content: { role: "model", parts: [{ functionCall: { name: "save_note", args: { content: "Likes coffee", category: "preference" } } }] } }] },
      { candidates: [{ content: { role: "model", parts: [{ text: "Saved." }] } }] },
    ]);

    expect(saveNote).toHaveBeenCalledWith({ content: "Likes coffee", category: "preference" });
    expect(requests[0]?.contents).toEqual([
      { role: "user", parts: [{ text: "direct history" }] },
      { role: "user", parts: [{ text: "Please remember this" }] },
    ]);
    expect(requests[0]?.systemInstruction?.parts?.[0]?.text).toContain("PRIVATE DIRECT MEMORY");
    expect(requests[0]?.tools?.[0]?.functionDeclarations?.map((tool) => tool.name)).toEqual(["save_note", "create_calendar_link"]);
  });
});

describe("tool argument validation", () => {
  it("accepts well-formed save_note arguments and rejects junk", () => {
    expect(validateSaveNoteArgs({ content: "Chị Hà thích họp sáng", category: "preference" })).toMatchObject({ ok: true });
    expect(validateSaveNoteArgs({ content: "", category: "preference" }).ok).toBe(false);
    expect(validateSaveNoteArgs({ content: "x", category: "not-a-category" }).ok).toBe(false);
    expect(validateSaveNoteArgs({ content: "x".repeat(2001), category: "fact" }).ok).toBe(false);
    expect(validateSaveNoteArgs("nope").ok).toBe(false);
  });

  it("accepts well-formed calendar arguments and rejects malformed dates and times", () => {
    expect(validateCalendarArgs({ title: "Cà phê", date: "2026-08-02", start_time: "09:30" })).toMatchObject({ ok: true });
    expect(validateCalendarArgs({ title: "Cà phê", date: "02/08/2026" }).ok).toBe(false);
    expect(validateCalendarArgs({ title: "Cà phê", date: "2026-08-02", start_time: "9h30" }).ok).toBe(false);
    expect(validateCalendarArgs({ title: "", date: "2026-08-02" }).ok).toBe(false);
  });
});

describe("calendar links", () => {
  it("creates Google and ICS links in Asia/Ho_Chi_Minh", () => {
    const links = createCalendarLinks({ title: "Cà phê", date: "2026-08-02", start_time: "09:30", end_time: "10:15" });
    const google = new URL(links.googleUrl);
    expect(google.searchParams.get("ctz")).toBe("Asia/Ho_Chi_Minh");
    expect(google.searchParams.get("dates")).toBe("20260802T023000Z/20260802T031500Z");
    expect(links.icsUrl).toMatch(/^data:text\/calendar;charset=utf-8,/);
    expect(decodeURIComponent(links.icsUrl)).toContain("DTSTART:20260802T023000Z");
  });
});

describe("persona prompts", () => {
  it("keeps invocation-only group instructions in the selected locale", () => {
    const prompt = buildSystemPrompt({ locale: "en", assistantName: "Bo", userDisplayName: "Minh", group: true });
    expect(prompt).toContain("This turn was invoked in a group");
    expect(prompt).toContain("only the invocation for this turn");
    expect(prompt).not.toContain("latest ~20 messages");
    expect(prompt).not.toContain("Đây là lượt được gọi trong nhóm");
    const vietnamesePrompt = buildSystemPrompt({ locale: "vi", assistantName: "Bo", userDisplayName: "Minh", group: true });
    expect(vietnamesePrompt).toContain("đúng nội dung gọi bạn ở lượt này");
    expect(vietnamesePrompt).not.toContain("20 tin gần nhất");
  });
});

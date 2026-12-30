import { describe, expect, it, vi } from "vitest";

import { BotApiHttpError, BotApiRpcRefusalError, botApiFailure, mapRpcError } from "./errors";

describe("Bot API failures", () => {
  it("logs only the sanitized class and message for unexpected errors", async () => {
    const log = vi.spyOn(console, "error").mockImplementation(() => undefined);
    const token = `atum_ABCDEFGHIJKL_${"x".repeat(43)}`;
    const response = botApiFailure(new TypeError(
      `Invalid IP address from https://cdn.example/photo.png?signature=private ${token}`,
    ));

    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ ok: false, error_code: 500, description: "Internal Server Error" });
    expect(log).toHaveBeenCalledWith("bot_api_unexpected_error", {
      error_class: "TypeError",
      message: "Invalid IP address from https://cdn.example/photo.png [redacted-bot-token]",
    });
    expect(JSON.stringify(log.mock.calls)).not.toContain("signature=private");
    expect(JSON.stringify(log.mock.calls)).not.toContain(token);
  });

  it("does not log expected HTTP errors", () => {
    const log = vi.spyOn(console, "error").mockImplementation(() => undefined);
    expect(botApiFailure(new BotApiHttpError(400, "Bad Request")).status).toBe(400);
    expect(log).not.toHaveBeenCalled();
  });

  it("maps an undeclared webhook origin to a closed public refusal", () => {
    const refusal = mapRpcError({ code: "22023", message: "bot_api_webhook_url_denied" });
    expect(refusal).toBeInstanceOf(BotApiRpcRefusalError);
    expect(refusal).toMatchObject({ status: 400,
      description: "Bad Request: webhook URL is not an approved app origin" });
  });

  it("maps both 0629 ingress refusals to a definitive 403, matched by name", () => {
    for (const message of ["bot_disabled", "bot_api_sender_not_admitted"]) {
      const refusal = mapRpcError({ code: "42501", message, details: null, hint: null });
      expect(refusal, message).toBeInstanceOf(BotApiRpcRefusalError);
      expect(refusal.status, message).toBe(403);
    }
    // Any other 42501, and a name that merely contains a refusal name, stay ambiguous 503s.
    for (const message of ["permission denied for function bot_api_ingress_admit", "app_bot_disabled", "bot_disabled_later"]) {
      const failure = mapRpcError({ code: "42501", message });
      expect(failure, message).not.toBeInstanceOf(BotApiRpcRefusalError);
      expect(failure.status, message).toBe(503);
    }
  });

  it("never reads a 0629 refusal name out of details, hint or a different SQLSTATE (Sol R1 finding 4)", () => {
    for (const error of [
      // An unrelated 42501 whose hint mentions a refusal name.
      { code: "42501", message: "permission denied for function bot_api_ingress_admit", details: null, hint: "bot_disabled" },
      // A connection failure whose details mention a refusal name.
      { code: "", message: "TypeError: fetch failed", details: "bot_api_sender_not_admitted", hint: null },
      { code: "PGRST000", message: "connection lost", details: "while raising bot_disabled", hint: "bot_api_sender_not_admitted" },
      // The exact name under another SQLSTATE, or with no SQLSTATE at all.
      { code: "P0001", message: "bot_disabled", details: null, hint: null },
      { message: "bot_api_sender_not_admitted" },
      // A message that only contains the name.
      { code: "42501", message: "bot_disabled: paused by operator", details: null, hint: null },
      { code: "42501", message: " bot_api_sender_not_admitted", details: null, hint: null },
    ]) {
      const failure = mapRpcError(error);
      expect(failure, JSON.stringify(error)).not.toBeInstanceOf(BotApiRpcRefusalError);
      expect(failure.status, JSON.stringify(error)).toBe(503);
    }
    // The exact raise still maps to 403 even when PostgREST fills details and hint.
    expect(mapRpcError({ code: "42501", message: "bot_disabled", details: "x", hint: "bot_api_rate_limited" }).status).toBe(403);
  });

  it("leaves the existing mappings' substring behaviour unchanged", () => {
    expect(mapRpcError({ code: "P0001", message: "rejected", hint: "bot_api_rate_limited retry_after 7" }))
      .toMatchObject({ status: 429, retryAfter: 7 });
    expect(mapRpcError({ code: "P0001", message: "x", details: "bot_api_lease_lost" }).status).toBe(409);
  });

  it("does not classify an untyped RPC failure as a transactional refusal", () => {
    expect(mapRpcError({ code: "PGRST000", message: "connection lost" }))
      .not.toBeInstanceOf(BotApiRpcRefusalError);
  });
});

it("redacts arbitrary legacy path markers at the application error logging hop", () => {
  const log = vi.spyOn(console, "error").mockImplementation(() => undefined);
  botApiFailure(new Error("failed /api/bot-api/synthetic-marker/getMe and /api/bot-api-file/synthetic-marker/media/file"));
  expect(JSON.stringify(log.mock.calls)).not.toContain("synthetic-marker");
});

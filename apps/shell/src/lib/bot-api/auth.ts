/** Header presence is authoritative: malformed credentials never fall back to the URL. */
export function botApiToken(request: Request, legacyToken: string): string {
  const authorization = request.headers.get("authorization");
  if (authorization === null) return legacyToken === "_" ? "" : legacyToken;
  return /^Bearer ([^\s,]+)$/iu.exec(authorization)?.[1] ?? "";
}

/** Apply before emitting a URL or error message; includes Telegram-compatible aliases. */
export function redactBotApiPath(value: string): string {
  return value
    .replace(/(\/api\/bot-api(?:-file)?\/)[^/\s?#]+/giu, "$1[redacted-bot-token]")
    .replace(/(\/(?:file\/)?bot)atum_[^/\s?#]+/giu, "$1[redacted-bot-token]");
}

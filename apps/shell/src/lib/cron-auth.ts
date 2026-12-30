import { createHash, timingSafeEqual } from "node:crypto";

function digest(value: string) {
  return createHash("sha256").update(value).digest();
}

export function isAuthorizedCronRequest(request: Request, secret = process.env.CRON_SECRET) {
  if (!secret) return false;
  const authorization = request.headers.get("authorization") ?? "";
  const bearer = authorization.match(/^Bearer\s+(.+)$/i)?.[1]?.trim();
  return Boolean(bearer && timingSafeEqual(digest(bearer), digest(secret)));
}

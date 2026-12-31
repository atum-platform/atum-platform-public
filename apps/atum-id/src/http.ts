import type { IncomingMessage, ServerResponse } from "node:http";
import { check } from "./config.js";

export function parameters(p: URLSearchParams, allowed: string[]) {
  const seen = new Set<string>();
  for (const [k, v] of p) {
    check(allowed.includes(k) && !seen.has(k) && v && !/[\x00-\x1f\x7f]/.test(v));
    seen.add(k);
  }
  return Object.fromEntries(p) as Partial<Record<string, string>>;
}
export async function form(req: IncomingMessage, allowed: string[]) {
  check(
    req.method === "POST" &&
      /^application\/x-www-form-urlencoded(?:;\s*charset=utf-8)?$/i.test(req.headers["content-type"] ?? ""),
  );
  let length = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    length += chunk.length;
    check(length <= 8192);
    chunks.push(chunk);
  }
  return parameters(new URLSearchParams(Buffer.concat(chunks).toString()), allowed);
}
export function redirect(res: ServerResponse, location: string) {
  res.writeHead(303, { location });
  res.end();
}
export function json(res: ServerResponse, data: object, status = 200) {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(data));
}
export function navigation(req: IncomingMessage) {
  const h = req.headers;
  check(
    req.method === "GET" &&
      (!h["sec-fetch-mode"] || h["sec-fetch-mode"] === "navigate") &&
      (!h["sec-fetch-dest"] || h["sec-fetch-dest"] === "document") &&
      !h.purpose &&
      !h["sec-purpose"],
  );
}

export function authorizationError(
  res: ServerResponse,
  issuer: string,
  uri: string,
  error: string,
  state?: string,
) {
  const query = new URLSearchParams({ error, iss: issuer });
  if (state && /^[\w-]{43,128}$/.test(state)) query.set("state", state);
  redirect(res, uri + "?" + query);
}

import type { IncomingMessage, ServerResponse } from "node:http";
import { isIP, isIPv4 } from "node:net";
import { check, type TrustedProxyConfig } from "./config.js";

export function isPureIpLiteral(value: string): boolean {
  return value.length > 0 && !value.includes("%") && isIP(value) !== 0;
}

export function normalizeIp(raw: string | undefined): string {
  if (!raw) return "";
  const trimmed = raw.trim();
  const mapped = /^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/i.exec(trimmed);
  if (mapped && isIPv4(mapped[1]!)) return mapped[1]!;
  return isPureIpLiteral(trimmed) && isIP(trimmed) === 6 ? trimmed.toLowerCase() : trimmed;
}

export function resolveClientIp(req: IncomingMessage, trustedProxy?: TrustedProxyConfig): string {
  const peerIp = normalizeIp(req.socket.remoteAddress);
  if (!trustedProxy?.enabled || trustedProxy.header !== "cf-connecting-ip" || !peerIp) {
    return peerIp;
  }
  const trusted = new Set(trustedProxy.trustedPeerIps.map((ip) => normalizeIp(ip)).filter(Boolean));
  if (!trusted.has(peerIp)) return peerIp;
  const distinct = req.headersDistinct?.["cf-connecting-ip"];
  if (distinct) {
    if (distinct.length !== 1) return peerIp;
    const candidate = distinct[0]!.trim();
    if (!isPureIpLiteral(candidate)) return peerIp;
    return normalizeIp(candidate);
  }
  const header = req.headers["cf-connecting-ip"];
  if (typeof header !== "string") return peerIp;
  const candidate = header.trim();
  if (!isPureIpLiteral(candidate)) return peerIp;
  return normalizeIp(candidate);
}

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

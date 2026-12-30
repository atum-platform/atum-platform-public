import "server-only";

import { lookup } from "node:dns/promises";
import { request as httpRequest, Agent as HttpAgent, type IncomingMessage } from "node:http";
import { request as httpsRequest, Agent as HttpsAgent } from "node:https";
import { isIP } from "node:net";
import { connect as netConnect } from "node:net";
import { Readable } from "node:stream";
import { connect as tlsConnect } from "node:tls";

type Environment = Readonly<Record<string, string | undefined>>;
type LookupResult = { address: string; family?: number };

const endpointDenied = () => new Error("provider_endpoint_denied");
const redirectDenied = () => new Error("provider_redirect_denied");

function hostnameForLookup(hostname: string) {
  return hostname.startsWith("[") && hostname.endsWith("]")
    ? hostname.slice(1, -1)
    : hostname;
}

function isExplicitLoopbackHost(hostname: string) {
  const normalized = hostnameForLookup(hostname).toLowerCase();
  return normalized === "localhost" || normalized === "127.0.0.1" || normalized === "::1";
}

function isLoopbackAddress(address: string) {
  return address === "::1" || address.startsWith("127.");
}

function ipv6Bytes(address: string): Uint8Array | null {
  const normalized = address.toLowerCase();
  const embeddedIpv4 = normalized.lastIndexOf(":") >= 0 && normalized.includes(".")
    ? normalized.slice(normalized.lastIndexOf(":") + 1)
    : null;
  const ipv4 = embeddedIpv4?.split(".").map(Number);
  if (ipv4 && (ipv4.length !== 4 || ipv4.some((part) => !Number.isInteger(part) || part < 0 || part > 255))) return null;
  const source = embeddedIpv4
    ? `${normalized.slice(0, normalized.length - embeddedIpv4.length)}${((ipv4![0]! << 8) | ipv4![1]!).toString(16)}:${((ipv4![2]! << 8) | ipv4![3]!).toString(16)}`
    : normalized;
  const halves = source.split("::");
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(":") : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(":") : [];
  if (left.some((part) => !/^[0-9a-f]{1,4}$/u.test(part)) || right.some((part) => !/^[0-9a-f]{1,4}$/u.test(part))) return null;
  const missing = 8 - left.length - right.length;
  if ((halves.length === 1 && missing !== 0) || missing < 0) return null;
  const groups = [...left, ...Array(missing).fill("0"), ...right];
  const bytes = new Uint8Array(16);
  for (const [index, group] of groups.entries()) {
    const value = Number.parseInt(group!, 16);
    bytes[index * 2] = value >> 8;
    bytes[index * 2 + 1] = value & 0xff;
  }
  return bytes;
}

function privateIpv4(bytes: Uint8Array) {
  const [a, b, c] = bytes;
  return a === 0 || a === 10 || a === 127 || (a === 100 && b! >= 64 && b! <= 127)
    || (a === 169 && b === 254) || (a === 172 && b! >= 16 && b! <= 31)
    || (a === 192 && (b === 0 || b === 168 || b === 2))
    || (a === 198 && (b === 18 || b === 19 || b === 51))
    || (a === 203 && b === 0 && c === 113) || a! >= 224;
}

/** True for every address that is not public unicast (shared with the app-intake guarded fetch). */
export function privateAddress(address: string): boolean {
  if (isIP(address) === 4) return privateIpv4(Uint8Array.from(address.split(".").map(Number)));
  if (isIP(address) !== 6) return true;
  const bytes = ipv6Bytes(address);
  if (!bytes) return true;
  const firstTenZero = bytes.slice(0, 10).every((part) => part === 0);
  const ipv4Mapped = firstTenZero && bytes[10] === 0xff && bytes[11] === 0xff;
  const ipv4Compatible = bytes.slice(0, 12).every((part) => part === 0);
  if (ipv4Mapped || ipv4Compatible) return true;

  // Public IPv6 providers must be global-unicast. The explicit exclusions are
  // globally routed-looking special-use blocks, including tunnels that can
  // otherwise conceal IPv4 destinations from the normal IPv4 classifier.
  const globalUnicast = (bytes[0]! & 0xe0) === 0x20;
  const documentation = bytes[0] === 0x20 && bytes[1] === 0x01 && bytes[2] === 0x0d && bytes[3] === 0xb8;
  const teredo = bytes[0] === 0x20 && bytes[1] === 0x01 && bytes[2] === 0x00 && bytes[3] === 0x00;
  const benchmarking = bytes[0] === 0x20 && bytes[1] === 0x01 && bytes[2] === 0x00 && bytes[3] === 0x02;
  const automaticMulticastTunnel = bytes[0] === 0x20 && bytes[1] === 0x01 && bytes[2] === 0x00 && bytes[3] === 0x03;
  const as112 = bytes[0] === 0x20 && bytes[1] === 0x01 && bytes[2] === 0x00 && bytes[3] === 0x04
    && bytes[4] === 0x01 && bytes[5] === 0x12;
  const orchid = bytes[0] === 0x20 && bytes[1] === 0x01 && bytes[2] === 0x00 && (bytes[3]! & 0xf0) === 0x10;
  const orchidV2 = bytes[0] === 0x20 && bytes[1] === 0x01 && bytes[2] === 0x00 && (bytes[3]! & 0xf0) === 0x20;
  const droneRemoteId = bytes[0] === 0x20 && bytes[1] === 0x01 && bytes[2] === 0x00 && (bytes[3]! & 0xf0) === 0x30;
  const sixToFour = bytes[0] === 0x20 && bytes[1] === 0x02;
  const historicSixBone = bytes[0] === 0x3f && bytes[1] === 0xfe;
  return !globalUnicast || documentation || teredo || benchmarking || automaticMulticastTunnel || as112 || orchid || orchidV2
    || droneRemoteId || sixToFour || historicSixBone;
}

/** Validates provider base URL shape; network destinations are checked by providerFetch. */
export function isAllowedProviderBaseUrl(value: URL, environment: Environment = process.env): boolean {
  if (!value.hostname || value.username || value.password || value.search || value.hash) return false;
  if (value.protocol === "https:") return true;
  return environment.NODE_ENV !== "production" && value.protocol === "http:" && isExplicitLoopbackHost(value.hostname);
}

/** Builds an endpoint below an approved provider base without inheriting credentials, query, or fragments. */
export function providerEndpoint(base: URL | string, path: string): URL {
  const endpoint = new URL(base);
  if (!isAllowedProviderBaseUrl(endpoint) || !path.startsWith("/") || path.startsWith("//")) throw endpointDenied();
  endpoint.pathname = `${endpoint.pathname.replace(/\/+$/u, "")}${path}`;
  endpoint.search = "";
  endpoint.hash = "";
  return endpoint;
}

function responseHeaders(headers: Record<string, string | string[] | undefined>) {
  const result = new Headers();
  for (const [name, value] of Object.entries(headers)) {
    if (Array.isArray(value)) value.forEach((item) => result.append(name, item));
    else if (value !== undefined) result.set(name, value);
  }
  return result;
}

function writeRequestBody(request: ReturnType<typeof httpRequest>, body: RequestInit["body"]) {
  if (body === undefined || body === null) {
    request.end();
  } else if (typeof body === "string" || body instanceof Uint8Array || Buffer.isBuffer(body)) {
    request.end(body);
  } else {
    // Current callers send canonical JSON strings. Do not silently extend this
    // transport into a general fetch implementation without a concrete caller.
    request.destroy(new Error("provider_request_body_unsupported"));
  }
}

function abortError(signal: AbortSignal) {
  return signal.reason instanceof Error ? signal.reason : new Error("provider_request_aborted");
}

async function resolveWithDeadline(hostname: string, signal: AbortSignal): Promise<LookupResult[]> {
  if (signal.aborted) throw abortError(signal);
  return new Promise<LookupResult[]>((resolve, reject) => {
    const abort = () => reject(abortError(signal));
    signal.addEventListener("abort", abort, { once: true });
    lookup(hostname, { all: true, verbatim: true }).then(
      (addresses) => {
        signal.removeEventListener("abort", abort);
        resolve(addresses);
      },
      (error: unknown) => {
        signal.removeEventListener("abort", abort);
        reject(error);
      },
    );
  });
}

/**
 * Makes one direct request to a DNS-pinned provider address. Redirects are
 * rejected, TLS validation remains bound to the original hostname, and the
 * returned Response body remains streamable (including SSE).
 */
export async function providerFetch(raw: URL | string, init: RequestInit = {}): Promise<Response> {
  const endpoint = new URL(raw);
  if (!isAllowedProviderBaseUrl(new URL(endpoint.origin), process.env) || endpoint.username || endpoint.password || endpoint.hash) {
    throw endpointDenied();
  }
  const hostname = hostnameForLookup(endpoint.hostname);
  const suppliedSignal = init.signal;
  const deadline = suppliedSignal ?? AbortSignal.timeout(8_000);
  if (deadline.aborted) throw abortError(deadline);
  const localDevelopment = process.env.NODE_ENV !== "production" && isExplicitLoopbackHost(endpoint.hostname);
  const literalLoopback = hostname === "127.0.0.1" || hostname === "::1";
  const addresses = literalLoopback
    ? [{ address: hostname, family: isIP(hostname) || undefined }]
    : await resolveWithDeadline(hostname, deadline);
  if (deadline.aborted) throw abortError(deadline);
  if (addresses.length === 0 || (localDevelopment
    ? addresses.some(({ address }) => !isLoopbackAddress(address))
    : addresses.some(({ address }) => privateAddress(address)))) throw endpointDenied();
  const address = addresses[0]! as LookupResult;
  const headers = new Headers(init.headers);
  headers.delete("host");
  headers.set("host", endpoint.host);

  return new Promise<Response>((resolve, reject) => {
    const secure = endpoint.protocol === "https:";
    const agent = secure ? new HttpsAgent({ keepAlive: false }) : new HttpAgent({ keepAlive: false });
    agent.createConnection = () => secure
      ? tlsConnect({
          host: address.address,
          port: endpoint.port ? Number(endpoint.port) : 443,
          servername: hostname,
          rejectUnauthorized: true,
        })
      : netConnect({ host: address.address, port: endpoint.port ? Number(endpoint.port) : 80 });
    let settled = false;
    let incomingResponse: IncomingMessage | undefined;
    const finish = () => {
      deadline.removeEventListener("abort", abort);
      agent.destroy();
    };
    const abort = () => {
      const reason = abortError(deadline);
      if (settled) incomingResponse?.destroy(reason);
      else request.destroy(reason);
    };
    const request = (secure ? httpsRequest : httpRequest)({
      protocol: endpoint.protocol,
      hostname,
      port: endpoint.port || undefined,
      path: `${endpoint.pathname}${endpoint.search}`,
      method: init.method ?? "GET",
      headers: Object.fromEntries(headers),
      agent,
    }, (incoming) => {
      try {
        incomingResponse = incoming;
        if (incoming.statusCode && incoming.statusCode >= 300 && incoming.statusCode < 400) {
          incoming.resume();
          finish();
          reject(redirectDenied());
          return;
        }
        settled = true;
        if (!suppliedSignal) deadline.removeEventListener("abort", abort);
        incoming.once("end", finish);
        incoming.once("error", finish);
        incoming.once("close", finish);
        const noBody = incoming.statusCode === 204 || incoming.statusCode === 205 || incoming.statusCode === 304
          || (init.method ?? "GET").toUpperCase() === "HEAD";
        if (noBody) incoming.resume();
        resolve(new Response(noBody ? null : Readable.toWeb(incoming) as ReadableStream<Uint8Array>, {
          status: incoming.statusCode ?? 500,
          headers: responseHeaders(incoming.headers),
        }));
      } catch (error) {
        incoming.destroy(error instanceof Error ? error : new Error("provider_response_invalid"));
        finish();
        reject(error);
      }
    });
    request.once("error", (error) => {
      if (settled) return;
      finish();
      reject(error);
    });
    if (deadline.aborted) return abort();
    deadline.addEventListener("abort", abort, { once: true });
    writeRequestBody(request, init.body);
  });
}

import { createHmac, timingSafeEqual } from "node:crypto";

/** The signed, short-lived Store-mode statement is intentionally independent of an offer. */
export interface GatewayReadiness {
  ready(): Promise<boolean>;
}

export interface GatewayReadinessOptions {
  url?: string;
  key?: string;
  fetch?: typeof globalThis.fetch;
  now?: () => number;
}

const CACHE_MS = 60_000;
const MAX_AGE_SECONDS = 120;
const MAX_FUTURE_SKEW_SECONDS = 5;
const PRODUCTION_READINESS_URL = "https://gateway.atumplatform.com/store/ready";

function validKey(value: unknown): value is string {
  return typeof value === "string" && Buffer.byteLength(value, "utf8") >= 32 &&
    Buffer.byteLength(value, "utf8") <= 256 && value.trim() === value && !/[\r\n\0]/.test(value);
}

function validUrl(value: unknown): value is string {
  if (typeof value !== "string") return false;
  try {
    const url = new URL(value);
    return url.protocol === "https:" && !url.username && !url.password &&
      !url.search && !url.hash && url.pathname === "/store/ready";
  } catch {
    return false;
  }
}

function message(mode: "on" | "off", at: number): string {
  // The property order is the frozen atum.store/1.1 signing format.
  return `atum.store-ready/1\0${JSON.stringify({ mode, at })}`;
}

function equalHex(expected: string, supplied: unknown): boolean {
  if (typeof supplied !== "string" || !/^[a-f0-9]{64}$/.test(supplied)) return false;
  const actual = Buffer.from(supplied, "hex"), wanted = Buffer.from(expected, "hex");
  return actual.length === wanted.length && timingSafeEqual(actual, wanted);
}

type VerifiedReadiness = { ready: boolean; until: number };

/**
 * A Marketplace-local verifier for the Gateway's signed readiness statement.
 * It only ever returns true for a fresh, authenticated `on` response. Failures are
 * deliberately ordinary false values because purchase turns those into a durable
 * offer_unavailable record before the first ledger hold.
 */
export class SignedGatewayReadiness implements GatewayReadiness {
  private cached: VerifiedReadiness | undefined;
  private inFlight: Promise<VerifiedReadiness | undefined> | undefined;
  private readonly url: string | undefined;
  private readonly key: string | undefined;
  private readonly fetcher: typeof globalThis.fetch;
  private readonly clock: () => number;

  constructor(options: GatewayReadinessOptions = {}) {
    // The signed public Gateway endpoint is a stable Store boundary; operators do not
    // need a second runtime secret or mutable URL to enable delivery.
    this.url = options.url ?? process.env.ATUM_STORE_GATEWAY_READY_URL ?? PRODUCTION_READINESS_URL;
    this.key = options.key ?? process.env.ATUM_STORE_SERVICE_KEY;
    this.fetcher = options.fetch ?? globalThis.fetch;
    this.clock = options.now ?? Date.now;
  }

  async ready(): Promise<boolean> {
    const now = this.clock();
    if (this.cached && this.cached.until > now) return this.cached.ready;
    if (!validUrl(this.url) || !validKey(this.key)) return false;
    if (!this.inFlight) {
      const controller = new AbortController();
      let timeout: ReturnType<typeof setTimeout>;
      const deadline = new Promise<undefined>((resolve) => {
        timeout = setTimeout(() => {
          resolve(undefined);
          controller.abort();
        }, 5_000);
      });
      // Only the winner can update the cache, even if a transport ignores abort.
      this.inFlight = Promise.race([this.probe(this.url, this.key, controller.signal), deadline])
        .then((result) => (this.cached = result))
        .finally(() => {
          clearTimeout(timeout);
          this.inFlight = undefined;
        });
    }
    const result = await this.inFlight;
    return !!result?.ready && result.until > this.clock();
  }

  private async probe(url: string, key: string, signal: AbortSignal): Promise<VerifiedReadiness | undefined> {
    try {
      const response = await this.fetcher(url, {
        method: "GET",
        headers: { Accept: "application/json" },
        redirect: "error",
        signal,
      });
      if (!response.ok || !response.headers.get("content-type")?.toLowerCase().startsWith("application/json"))
        return undefined;
      const value: unknown = await response.json();
      const body = (value && typeof value === "object" && !Array.isArray(value)) ? (value as any).body : undefined;
      const signature = (value && typeof value === "object" && !Array.isArray(value)) ? (value as any).signature : undefined;
      if (!body || typeof body !== "object" || Array.isArray(body) ||
          Object.keys(body).length !== 2 || Object.keys(body)[0] !== "mode" || Object.keys(body)[1] !== "at" ||
          (body as any).mode !== "on" && (body as any).mode !== "off" ||
          !Number.isSafeInteger((body as any).at)) return undefined;
      const { mode, at } = body as { mode: "on" | "off"; at: number };
      // Check freshness after the transport completes: it may cross the signed expiry.
      const verifiedAt = this.clock();
      const nowSeconds = Math.floor(verifiedAt / 1_000);
      if (at > nowSeconds + MAX_FUTURE_SKEW_SECONDS || at + MAX_AGE_SECONDS <= nowSeconds) return undefined;
      const expected = createHmac("sha256", key).update(message(mode, at), "utf8").digest("hex");
      if (!equalHex(expected, signature)) return undefined;
      const ready = mode === "on";
      // A verified `on` value is never used after the statement itself expires.
      const expiry = Math.min(verifiedAt + CACHE_MS, (at + MAX_AGE_SECONDS) * 1_000);
      return { ready, until: expiry };
    } catch {
      return undefined;
    }
  }
}

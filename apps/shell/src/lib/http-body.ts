export class HttpBodyTooLargeError extends Error {
  readonly maxBytes: number;
  constructor(maxBytes: number) {
    super(`HTTP body exceeds ${maxBytes} bytes`);
    this.name = "HttpBodyTooLargeError";
    this.maxBytes = maxBytes;
  }
}

export class HttpBodyMissingError extends Error {
  constructor() {
    super("HTTP body is missing");
    this.name = "HttpBodyMissingError";
  }
}

export class HttpBodyInvalidUtf8Error extends Error {
  constructor() {
    super("HTTP body is not valid UTF-8");
    this.name = "HttpBodyInvalidUtf8Error";
  }
}

export class HttpBodyEmptyError extends Error {
  constructor() {
    super("HTTP body is empty");
    this.name = "HttpBodyEmptyError";
  }
}

export class HttpBodyInvalidJsonError extends Error {
  constructor() {
    super("HTTP body is not valid JSON");
    this.name = "HttpBodyInvalidJsonError";
  }
}

export interface ReadBoundedBodyOptions {
  /**
   * Optional early fast-reject based on the `content-length` header.
   * Actual streamed bytes are ALWAYS enforced regardless of what `content-length` claims.
   * - `false` (default): ignore `content-length` header and enforce strictly on stream bytes.
   * - `"numeric"`: reject when `content-length` parses as a finite number `> maxBytes`.
   * - `"decimal"`: apply the early cap only to digit-only declarations, including overflow.
   * - `"strict"`: reject when `content-length` is present and not `/^\d+$/u` or `> maxBytes`.
   * - `"strict16"`: reject when `content-length` is present and not `/^\d{1,16}$/u` (trimmed) or `> maxBytes`.
   */
  checkContentLength?: false | "numeric" | "decimal" | "strict" | "strict16";
  /** Throw `HttpBodyMissingError` when `body` is null/absent. */
  requireBody?: boolean;
  /** Use "stream" to reject malformed bytes immediately, before the next read. */
  fatalUtf8?: boolean | "stream";
}

function exceedsDeclaredLength(
  declared: string | null,
  maxBytes: number,
  mode: NonNullable<ReadBoundedBodyOptions["checkContentLength"]>,
): boolean {
  if (declared === null) return false;
  if (mode === "decimal") return /^\d+$/u.test(declared) && Number(declared) > maxBytes;
  if (mode === "strict") {
    return !/^\d+$/u.test(declared) || Number(declared) > maxBytes;
  }
  if (mode === "strict16") {
    const trimmed = declared.trim();
    return !/^\d{1,16}$/u.test(trimmed) || Number(trimmed) > maxBytes;
  }
  const parsed = Number(declared);
  return Number.isFinite(parsed) && parsed > maxBytes;
}

/**
 * Reads a `ReadableStream<Uint8Array>` up to `maxBytes` without trusting `content-length`.
 * Cancels the reader safely on oversize or stream errors and always releases the lock.
 */
async function consumeBoundedStream(
  body: ReadableStream<Uint8Array> | null,
  maxBytes: number,
  requireBody: boolean | undefined,
  consume: (chunk: Uint8Array) => void,
): Promise<number> {
  if (!body) {
    if (requireBody) throw new HttpBodyMissingError();
    return 0;
  }
  const reader = body.getReader();
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      const byteLength = value?.byteLength ?? 0;
      if (byteLength === 0) continue;
      total += byteLength;
      if (total > maxBytes) throw new HttpBodyTooLargeError(maxBytes);
      consume(value);
    }
    return total;
  } catch (error) {
    // A cloned body may not settle cancellation until the other branch finishes.
    void reader.cancel().catch(() => {});
    throw error;
  } finally {
    reader.releaseLock();
  }
}

export async function readBoundedStream(
  body: ReadableStream<Uint8Array> | null,
  maxBytes: number,
  options: { requireBody?: boolean } = {},
): Promise<Buffer> {
  const chunks: Uint8Array[] = [];
  const total = await consumeBoundedStream(body, maxBytes, options.requireBody, chunk => chunks.push(chunk));
  return Buffer.concat(chunks, total);
}

function checkLength(message: Request | Response, maxBytes: number, mode: ReadBoundedBodyOptions["checkContentLength"]) {
  if (mode && exceedsDeclaredLength(message.headers.get("content-length"), maxBytes, mode)) {
    void message.body?.cancel().catch(() => {});
    throw new HttpBodyTooLargeError(maxBytes);
  }
}

/**
 * Reads the exact bytes of a `Request` or `Response` up to `maxBytes`.
 * Never trusts a small or missing `content-length` header.
 */
export async function readBoundedBytes(
  message: Request | Response,
  maxBytes: number,
  options: Pick<ReadBoundedBodyOptions, "checkContentLength" | "requireBody"> = {},
): Promise<Buffer> {
  checkLength(message, maxBytes, options.checkContentLength);
  return readBoundedStream(message.body, maxBytes, options);
}

/**
 * Reads a UTF-8 text body from a `Request` or `Response` up to `maxBytes` bytes.
 */
export async function readBoundedText(
  message: Request | Response,
  maxBytes: number,
  options: ReadBoundedBodyOptions = {},
): Promise<string> {
  if (!options.fatalUtf8) return (await readBoundedBytes(message, maxBytes, options)).toString("utf8");
  const decoder = new TextDecoder("utf-8", { fatal: true });
  function decode(bytes?: Uint8Array, stream = false) {
    try {
      return decoder.decode(bytes, { stream });
    } catch {
      throw new HttpBodyInvalidUtf8Error();
    }
  }
  if (options.fatalUtf8 !== "stream") return decode(await readBoundedBytes(message, maxBytes, options));
  checkLength(message, maxBytes, options.checkContentLength);
  let text = "";
  await consumeBoundedStream(message.body, maxBytes, options.requireBody, chunk => { text += decode(chunk, true); });
  return text + decode();
}

/**
 * Reads and parses a JSON body from a `Request` or `Response` up to `maxBytes` bytes.
 */
export async function readBoundedJson(
  message: Request | Response,
  maxBytes: number,
  options: ReadBoundedBodyOptions & { requireNonEmpty?: boolean } = {},
): Promise<unknown> {
  const text = await readBoundedText(message, maxBytes, options);
  if (options.requireNonEmpty && text.length === 0) {
    throw new HttpBodyEmptyError();
  }
  try {
    return JSON.parse(text);
  } catch {
    throw new HttpBodyInvalidJsonError();
  }
}

/**
 * Verifies that a `Request` or `Response` body contains zero bytes, cancelling on the first non-empty chunk.
 */
export async function readBoundedEmpty(message: Request | Response): Promise<void> {
  await readBoundedBytes(message, 0);
}

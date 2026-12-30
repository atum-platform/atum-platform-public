import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  HttpBodyEmptyError,
  HttpBodyInvalidJsonError,
  HttpBodyInvalidUtf8Error,
  HttpBodyMissingError,
  HttpBodyTooLargeError,
  readBoundedBytes,
  readBoundedEmpty,
  readBoundedJson,
  readBoundedStream,
  readBoundedText,
} from "./http-body.ts";

function chunkedStream(
  chunks: Uint8Array[],
  onCancel?: () => void,
  throwAtIndex?: number,
): ReadableStream<Uint8Array> {
  let index = 0;
  return new ReadableStream<Uint8Array>({
    pull(controller) {
      if (throwAtIndex !== undefined && index === throwAtIndex) {
        controller.error(new Error("stream_boom"));
        return;
      }
      if (index >= chunks.length) {
        controller.close();
        return;
      }
      controller.enqueue(chunks[index++]!);
    },
    cancel() {
      onCancel?.();
    },
  });
}

function streamRequest(
  stream: ReadableStream<Uint8Array>,
  headers: Record<string, string> = {},
): Request {
  return new Request("https://atum.test/body", {
    method: "POST",
    headers,
    body: stream,
    // @ts-expect-error Node fetch requires duplex for streaming request bodies
    duplex: "half",
  });
}

describe("http-body", () => {
  it("rejects oversized cloned bodies without waiting for the other consumer", { timeout: 2000 }, async () => {
    for (const checkContentLength of [false, "numeric"] as const) {
      const response = new Response("abcd", { headers: { "content-length": "4" } });
      const copy = response.clone();
      await assert.rejects(readBoundedText(response, 3, { checkContentLength }), HttpBodyTooLargeError);
      assert.equal(response.body?.locked, false);
      assert.equal(await copy.text(), "abcd");
    }
  });

  it("preserves digit-only length checks even for values larger than Number.MAX_VALUE", async () => {
    const response = (length: string) => new Response("{}", { headers: { "content-length": length } });
    const options = { checkContentLength: "decimal" } as const;
    await assert.rejects(readBoundedJson(response("9".repeat(400)), 2, options), HttpBodyTooLargeError);
    assert.deepEqual(await readBoundedJson(response("1e4"), 2, options), {});
    await assert.rejects(readBoundedJson(response("1"), 1, options), HttpBodyTooLargeError);
  });

  it("rejects malformed streaming UTF-8 immediately and flushes split sequences at EOF", async () => {
    const options = { fatalUtf8: "stream" } as const;
    let cancelled = false;
    const body = chunkedStream([Uint8Array.of(255), Buffer.from("more")], () => { cancelled = true; });
    await assert.rejects(readBoundedText(new Response(body), 1, options), HttpBodyInvalidUtf8Error);
    assert.equal(cancelled, true);
    assert.equal(body.locked, false);
    const bytes = Buffer.from("🎉");
    const split = chunkedStream([bytes.subarray(0, 1), bytes.subarray(1)]);
    assert.equal(await readBoundedText(new Response(split), 4, options), "🎉");
    await assert.rejects(readBoundedText(new Response(bytes.subarray(0, 3)), 4, options), HttpBodyInvalidUtf8Error);
  });

  it("reads exact UTF-8 byte boundary across multi-byte chunks", async () => {
    const emoji = Buffer.from("🎉", "utf8"); // 4 bytes
    const stream = chunkedStream([emoji.subarray(0, 2), emoji.subarray(2)]);
    const text = await readBoundedText(streamRequest(stream), 4, { fatalUtf8: true });
    assert.equal(text, "🎉");
  });

  it("enforces exact byte cap even when content-length lies and cancels reader", async () => {
    let cancelled = false;
    const stream = chunkedStream(
      [Buffer.from("abcd"), Buffer.from("ef")],
      () => { cancelled = true; },
    );
    const req = streamRequest(stream, { "content-length": "2" });
    await assert.rejects(
      () => readBoundedText(req, 5, { checkContentLength: "numeric" }),
      (err: unknown) => err instanceof HttpBodyTooLargeError && err.maxBytes === 5,
    );
    assert.equal(cancelled, true);
  });

  it("cancels stream and throws HttpBodyTooLargeError on declared oversize when checkContentLength is set", async () => {
    let cancelled = false;
    let pulled = false;
    const stream = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulled = true;
        controller.enqueue(Buffer.from("hi"));
        controller.close();
      },
      cancel() {
        cancelled = true;
      },
    });
    const req = streamRequest(stream, { "content-length": "100" });
    await assert.rejects(
      () => readBoundedBytes(req, 10, { checkContentLength: "numeric" }),
      HttpBodyTooLargeError,
    );
    assert.equal(cancelled, true);
    assert.equal(pulled, false);
  });

  it("ignores content-length header by default (checkContentLength: false)", async () => {
    const req = new Request("https://atum.test/body", {
      method: "POST",
      headers: { "content-length": "999999" },
      body: "ok",
    });
    const text = await readBoundedText(req, 10);
    assert.equal(text, "ok");
  });

  it("supports strict and strict16 content-length modes for malformed headers", async () => {
    const reqBad = new Request("https://atum.test/body", {
      method: "POST",
      headers: { "content-length": "abc" },
      body: "ok",
    });
    await assert.rejects(
      () => readBoundedText(reqBad, 10, { checkContentLength: "strict" }),
      HttpBodyTooLargeError,
    );

    const reqLong = new Response("ok", {
      headers: { "content-length": "12345678901234567" },
    });
    await assert.rejects(
      () => readBoundedText(reqLong, 100, { checkContentLength: "strict16" }),
      HttpBodyTooLargeError,
    );

    const reqPadded = new Response("ok", {
      headers: { "content-length": " 2 " },
    });
    assert.equal(await readBoundedText(reqPadded, 10, { checkContentLength: "strict16" }), "ok");
  });

  it("handles missing body according to requireBody", async () => {
    const req = new Request("https://atum.test/body", { method: "GET" });
    assert.equal(await readBoundedText(req, 16), "");
    await assert.rejects(
      () => readBoundedText(req, 16, { requireBody: true }),
      HttpBodyMissingError,
    );
  });

  it("rejects invalid UTF-8 only when fatalUtf8 is true", async () => {
    const badBytes = new Uint8Array([0xff, 0xfe]);
    const resFatal = new Response(badBytes);
    await assert.rejects(
      () => readBoundedText(resFatal, 16, { fatalUtf8: true }),
      HttpBodyInvalidUtf8Error,
    );

    const resPermissive = new Response(badBytes);
    const decoded = await readBoundedText(resPermissive, 16);
    assert.equal(decoded, "\ufffd\ufffd");
  });

  it("reads bounded JSON and distinguishes empty vs invalid JSON", async () => {
    const okReq = new Request("https://atum.test/body", {
      method: "POST",
      body: JSON.stringify({ hello: "world" }),
    });
    assert.deepEqual(await readBoundedJson(okReq, 64, { requireNonEmpty: true }), { hello: "world" });

    const emptyReq = streamRequest(chunkedStream([new Uint8Array(0)]));
    await assert.rejects(
      () => readBoundedJson(emptyReq, 64, { requireNonEmpty: true }),
      HttpBodyEmptyError,
    );

    const badJsonReq = new Request("https://atum.test/body", {
      method: "POST",
      body: "{not-json",
    });
    await assert.rejects(
      () => readBoundedJson(badJsonReq, 64),
      HttpBodyInvalidJsonError,
    );
  });

  it("verifies empty body and cancels on first non-empty chunk", async () => {
    await readBoundedEmpty(new Request("https://atum.test/body", { method: "GET" }));
    await readBoundedEmpty(streamRequest(chunkedStream([new Uint8Array(0), new Uint8Array(0)])));

    let cancelled = false;
    const nonEmpty = chunkedStream([new Uint8Array(0), Buffer.from("x"), Buffer.from("y")], () => {
      cancelled = true;
    });
    await assert.rejects(() => readBoundedEmpty(streamRequest(nonEmpty)), HttpBodyTooLargeError);
    assert.equal(cancelled, true);
  });

  it("propagates stream errors cleanly and cancels/releases the reader", async () => {
    const failing = chunkedStream([Buffer.from("ok")], undefined, 1);
    await assert.rejects(
      () => readBoundedStream(failing, 64),
      /stream_boom/,
    );
    assert.equal(failing.locked, false);
  });
});

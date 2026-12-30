import assert from "node:assert/strict";
import test from "node:test";
import { QR_VIEWBOX_SIZE, qrPath } from "./qr.ts";

test("builds a deterministic local QR path for an invite URL", () => {
  const url = "https://atum.example/invite/abcdefghijklmnopqrstuvwxyzABCDEFGH1234567890";
  const first = qrPath(url);
  assert.equal(first, qrPath(url));
  assert.equal(QR_VIEWBOX_SIZE, 65);
  assert.match(first, /^M\d+ \d+h1v1h-1z/);
  assert.ok(first.length > 10_000);
});

test("rejects payloads beyond the fixed encoder capacity", () => {
  assert.throws(() => qrPath("x".repeat(272)), /too long/);
});

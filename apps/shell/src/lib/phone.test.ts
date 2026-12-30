import assert from "node:assert/strict";
import test from "node:test";
import {
  formatVietnamesePhone,
  normalizeAuthPhoneIdentifier,
  normalizeExactPhoneQuery,
  normalizeVietnamesePhone,
} from "./phone.ts";

test("normalizes common Vietnamese phone forms to E.164", () => {
  assert.equal(normalizeVietnamesePhone("0912 345 678"), "+84912345678");
  assert.equal(normalizeVietnamesePhone("84 912 345 678"), "+84912345678");
  assert.equal(normalizeVietnamesePhone("912345678"), "+84912345678");
  assert.equal(normalizeVietnamesePhone("123"), null);
});

test("formats Vietnamese input without changing its normalized value", () => {
  assert.equal(formatVietnamesePhone("0912345678"), "0912 345 678");
  assert.equal(normalizeVietnamesePhone(formatVietnamesePhone("+84912345678")), "+84912345678");
});

test("exact search recognizes VN and international E.164 shapes", () => {
  assert.equal(normalizeExactPhoneQuery("(0912) 345-678"), "+84912345678");
  assert.equal(normalizeExactPhoneQuery("+14155552671"), "+14155552671");
  assert.equal(normalizeExactPhoneQuery("an-sen-1234"), null);
});

test("normalizes both GoTrue's digits-only phone and canonical E.164", () => {
  assert.equal(normalizeAuthPhoneIdentifier("15551234567"), "+15551234567");
  assert.equal(normalizeAuthPhoneIdentifier("+15551234567"), "+15551234567");
  assert.equal(normalizeAuthPhoneIdentifier("123"), null);
});

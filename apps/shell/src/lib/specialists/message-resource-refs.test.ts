import assert from "node:assert/strict";
import test from "node:test";

import { parseMessageResourceRefs } from "./message-resource-refs.ts";

const reference = {
  kind: "artifact",
  resource_id: "reading-1",
  type: "reading",
  title: "Natal chart",
  status: "ready",
};

test("parseMessageResourceRefs accepts exact URL-free message metadata", () => {
  assert.deepEqual(parseMessageResourceRefs([reference]), [reference]);
  assert.deepEqual(parseMessageResourceRefs([{
    ...reference,
    presentation: { intent: "open" },
  }]), [{
    ...reference,
    presentation: { intent: "open" },
  }]);
});

test("parseMessageResourceRefs fails closed on URLs, duplicates, and oversized arrays", () => {
  assert.deepEqual(parseMessageResourceRefs([{ ...reference, url: "https://moon.example/s/token" }]), []);
  assert.deepEqual(parseMessageResourceRefs([{ ...reference, presentation: { intent: "replace" } }]), []);
  assert.deepEqual(parseMessageResourceRefs([{ ...reference, presentation: { intent: "open", url: "https://moon.example/s/token" } }]), []);
  assert.deepEqual(parseMessageResourceRefs([reference, reference]), []);
  assert.deepEqual(parseMessageResourceRefs(Array.from({ length: 17 }, (_, index) => ({
    ...reference,
    resource_id: `reading-${index}`,
  }))), []);
});

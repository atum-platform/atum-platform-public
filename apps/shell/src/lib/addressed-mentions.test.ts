import assert from "node:assert/strict";
import test from "node:test";

import {
  ADDRESSED_MENTIONS_CONTRACT,
  mentionsFitContent,
  parseAddressedMentions,
} from "./addressed-mentions.ts";

const assistantId = "11111111-1111-4111-8111-111111111111";

function carrier(targets: unknown[]) {
  return { contract: ADDRESSED_MENTIONS_CONTRACT, targets };
}

test("addressed mentions preserve repeated assistant spans while requiring ordered non-overlap", () => {
  const parsed = parseAddressedMentions(carrier([
    { target: { type: "assistant", id: assistantId }, revision: 2, start_offset: 0, end_offset: 5 },
    { target: { type: "assistant", id: assistantId }, revision: 2, start_offset: 12, end_offset: 17 },
  ]));
  assert.ok(parsed);
  assert.equal(parsed.targets.length, 2);
  assert.equal(mentionsFitContent(parsed, "  @Lan hỏi lại @Lan  "), true);
});

test("addressed mentions reject unversioned, overlapping, and malformed target carriers", () => {
  assert.equal(parseAddressedMentions({ targets: [] }), null);
  assert.equal(parseAddressedMentions(carrier([
    { target: { type: "assistant", id: assistantId }, revision: 1, start_offset: 0, end_offset: 5 },
    { target: { type: "assistant", id: assistantId }, revision: 1, start_offset: 4, end_offset: 8 },
  ])), null);
  assert.equal(parseAddressedMentions(carrier([
    { target: { type: "assistant", id: assistantId, owner_user_id: "forbidden" }, revision: 1, start_offset: 0, end_offset: 5 },
  ])), null);
});

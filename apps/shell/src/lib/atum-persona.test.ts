import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import { ATUM_ASSISTANT_SOUL, atumAssistantSoul } from "./atum-persona.ts";

// sha256 of the desktop's `ATUM_ASSISTANT_SOUL` (atum-app apps/desktop/electron/matrix/atum-soul.ts on branch
// fix/cloud-first-impression, commit 51c50b630d: the persona with no statement of where it runs), extracted with:
//   git -C <atum-app> show <rev>:apps/desktop/electron/matrix/atum-soul.ts   # ATUM_ASSISTANT_SOUL
// A different digest means the platform copy drifted from the desktop's persona; re-extract and update both.
// Also verified against the Atum-branded S3 integration, whose default persona bytes are identical.
const DESKTOP_ATUM_SOUL_SHA256 = "199f9c9d4191130ce9da4003eb5e9f7d153858518308da7130c687f01b4c775f";
const digest = (text: string) => createHash("sha256").update(Buffer.from(text, "utf8")).digest("hex");

test("the default persona is the desktop's canonical Atum bytes, byte for byte", () => {
  assert.equal(digest(ATUM_ASSISTANT_SOUL), DESKTOP_ATUM_SOUL_SHA256);
  assert.doesNotMatch(ATUM_ASSISTANT_SOUL.normalize("NFKC"), /(?:hermes|nous|t3)|t3code|nousresearch/i);
  assert.equal(atumAssistantSoul(), ATUM_ASSISTANT_SOUL);
  assert.equal(atumAssistantSoul("Atum"), ATUM_ASSISTANT_SOUL);
  // The desktop writes `${text}\n` into SOUL.md; the persona itself carries no trailing newline.
  assert.equal(ATUM_ASSISTANT_SOUL.endsWith("\n"), false);
  assert.ok(!ATUM_ASSISTANT_SOUL.includes("\r"));
});

test("a renamed default carries the name it goes by in the same persona", () => {
  const soul = atumAssistantSoul("  Minh  ");
  assert.ok(soul.startsWith("You are Minh, the person’s own assistant in the Atum app. If they give you another name, use it from then on and remember it."));
  const body = (text: string) => text.slice(text.indexOf("\n\n"));
  assert.equal(body(soul), body(ATUM_ASSISTANT_SOUL));
  assert.equal(atumAssistantSoul("   "), ATUM_ASSISTANT_SOUL, "no name is Atum");
});

test("the persona does not say where it runs: the system prompt's place section does", () => {
  // One text seeds a Mac-less cloud account and a Mac; "You run on their Mac" made a cloud assistant
  // promise Mac actions (walkthrough r3, G5) while the prompt's own place section said "in Atum's cloud".
  assert.ok(!/\byou run (on|in)\b/i.test(ATUM_ASSISTANT_SOUL));
  assert.ok(ATUM_ASSISTANT_SOUL.includes("“Where you run” section"));
});

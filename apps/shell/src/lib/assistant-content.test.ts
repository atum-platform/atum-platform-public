import assert from "node:assert/strict";
import test from "node:test";

import {
  hashSkillBundleFiles, MAX_SKILL_BUNDLE_REQUEST_BYTES, SKILL_BUNDLE_BUCKET, validateSkillBundle,
  validMemorySnapshot, type SkillBundle,
} from "./assistant-content.ts";

const unicodeBinaryFiles = [
  { path: "SKILL.md", raw: Buffer.from("# Kỹ năng\n", "utf8") },
  { path: "đường/✨.bin", raw: Buffer.from([0x00, 0xff, 0x80, 0x41]) },
] as const;

/** Shared cross-language fixture: this digest is independently pinned to Hermes' Python contract. */
export const unicodeBinarySkillBundleFixture: SkillBundle = {
  schema_version: 1,
  sha256: "a4192ba444a4c06e561601e439fe12d9650cf91f0b8c20ada63353f76b31f54c",
  files: unicodeBinaryFiles.map(({ path, raw }) => ({ path, content_base64: raw.toString("base64") })),
};

function bundle(files: SkillBundle["files"]): SkillBundle {
  const raw = files.map((file) => ({ path: file.path, raw: Buffer.from(file.content_base64, "base64") }));
  return { schema_version: 1, sha256: hashSkillBundleFiles(raw), files };
}

test("validates the Unicode and binary cross-language skill fixture", () => {
  assert.equal(MAX_SKILL_BUNDLE_REQUEST_BYTES, 3 * 1024 * 1024);
  assert.equal(SKILL_BUNDLE_BUCKET, "assistant-skills");
  assert.equal(hashSkillBundleFiles(unicodeBinaryFiles), unicodeBinarySkillBundleFixture.sha256);
  assert.deepEqual(validateSkillBundle(unicodeBinarySkillBundleFixture), unicodeBinarySkillBundleFixture);
  assert.deepEqual(validateSkillBundle({ ...unicodeBinarySkillBundleFixture, files: [...unicodeBinarySkillBundleFixture.files].reverse() }),
    { ...unicodeBinarySkillBundleFixture, files: [...unicodeBinarySkillBundleFixture.files].reverse() });
});

test("rejects noncanonical base64, hash mismatches, and non-exact schemas", () => {
  assert.equal(validateSkillBundle({ ...unicodeBinarySkillBundleFixture, sha256: "f".repeat(64) }), null);
  for (const content_base64 of ["IyBL4bu5IG7Eg25nCg", "IyBL4bu5IG7Eg25nCg=", "IyBL4bu5IG7Eg25nCg==\n", "AP+AQR=="]) {
    assert.equal(validateSkillBundle({ ...unicodeBinarySkillBundleFixture, files: [
      { path: "SKILL.md", content_base64 }, ...unicodeBinarySkillBundleFixture.files.slice(1),
    ] }), null);
  }
  assert.equal(validateSkillBundle({ ...unicodeBinarySkillBundleFixture, unexpected: true }), null);
  assert.equal(validateSkillBundle({ schema_version: 1, sha256: "a".repeat(64), files: [] }), null);
});

test("rejects unsafe paths, duplicate paths, and secret material", () => {
  for (const path of ["/SKILL.md", "C:escape", "folder/.. /outside", "AUX.txt", "path/trailing.", "bad\ud800", "folder//SKILL.md", "folder/../SKILL.md", "folder\\SKILL.md", "folder/\u0000x", ".git/config", ".ssh/id", ".env", ".env.local", "auth.json", "credentials.json", "cert.PEM", "private.KEY"]) {
    const candidate = bundle([{ path: "SKILL.md", content_base64: "" }, { path, content_base64: "" }]);
    assert.equal(validateSkillBundle(candidate), null, path);
  }
  const duplicate = bundle([{ path: "SKILL.md", content_base64: "" }, { path: "SKILL.md", content_base64: "" }]);
  assert.equal(validateSkillBundle(duplicate), null);
  const missingRoot = bundle([{ path: "readme.md", content_base64: "" }]);
  assert.equal(validateSkillBundle(missingRoot), null);
});

test("enforces skill bundle file, path, and decoded-byte limits", () => {
  const files = [{ path: "SKILL.md", content_base64: "" }, ...Array.from({ length: 512 }, (_, index) => ({ path: `a/${index}`, content_base64: "" }))];
  assert.equal(validateSkillBundle(bundle(files)), null);
  assert.equal(validateSkillBundle(bundle([{ path: "SKILL.md", content_base64: "" }, { path: "a".repeat(301), content_base64: "" }])), null);
  const oversized = Buffer.alloc(2 * 1024 * 1024 + 1).toString("base64");
  assert.equal(validateSkillBundle(bundle([{ path: "SKILL.md", content_base64: oversized }])), null);
});

test("memory snapshots permit runtime scanner content while bounding shape and bytes", () => {
  assert.equal(validMemorySnapshot({ memory: ["remember this"], user: ["Nguyễn"] }), true);
  assert.equal(validMemorySnapshot({ memory: [""], user: [] }), false);
  assert.equal(validMemorySnapshot({ memory: ["has\0nul"], user: [] }), false);
  assert.equal(validMemorySnapshot({ memory: Array.from({ length: 513 }, () => "x"), user: [] }), false);
  assert.equal(validMemorySnapshot({ memory: ["é".repeat(32769)], user: [] }), false);
  assert.equal(validMemorySnapshot({ memory: [], user: [], extra: true }), false);
});


test("memory entries round-trip without duplicate or delimiter-budget ambiguity", () => {
  assert.equal(validMemorySnapshot({ memory: ["same", "same"], user: [] }), false);
  assert.equal(validMemorySnapshot({ memory: [" padded "], user: [] }), false);
  assert.equal(validMemorySnapshot({ memory: ["bad\ud800"], user: [] }), false);
  assert.equal(validMemorySnapshot({ memory: ["x".repeat(65533), "y"], user: [] }), false);
});


test("UTF-8 path boundary matches Hermes", () => {
  const path = "é".repeat(100) + "/" + "é".repeat(49) + "a";
  assert.equal(Buffer.byteLength(path, "utf8"), 300);
  assert.ok(validateSkillBundle(bundle([{ path: "SKILL.md", content_base64: "" }, { path, content_base64: "" }])));
  assert.equal(validateSkillBundle(bundle([{ path: "SKILL.md", content_base64: "" }, { path: path + "a", content_base64: "" }])), null);
});

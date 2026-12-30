import { createHash } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { expect, it } from "vitest";

it("exports the exact pinned v1.6 fixture set, including all negative vectors", () => {
  const pack = new URL("../../../spec/bot-api/v1.6/", import.meta.url);
  const copies = new URL("../../app-protocol/test/fixtures/bot-api-v1.6/", import.meta.url);
  const files: string[] = JSON.parse(readFileSync(new URL("contract.json", pack), "utf8")).pack_files;
  const names = files.filter(file => file.startsWith("fixtures/")).map(file => file.slice("fixtures/".length));
  expect(readdirSync(new URL("fixtures/", pack)).sort()).toEqual(names);
  expect(readdirSync(copies).sort()).toEqual(names);
  // contract_pack's length-prefixed SHA-256 covers the entire sorted pack.
  const hash = createHash("sha256");
  for (const file of files) {
    const bytes = readFileSync(new URL(file, pack));
    if (file.startsWith("fixtures/")) expect(readFileSync(new URL(file.slice(9), copies))).toEqual(bytes);
    const pathSize = Buffer.alloc(4), byteSize = Buffer.alloc(8);
    pathSize.writeUInt32BE(Buffer.byteLength(file));
    byteSize.writeBigUInt64BE(BigInt(bytes.length));
    hash.update(pathSize).update(file).update(byteSize).update(bytes);
  }
  expect(hash.digest("hex")).toBe(readFileSync(new URL("PINNED-SHA256", pack), "utf8").trim());
});

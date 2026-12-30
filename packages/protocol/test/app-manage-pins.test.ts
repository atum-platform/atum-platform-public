import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { expect, it } from "vitest";

function packDigest(root: URL, files: readonly string[]): string {
  const digest = createHash("sha256");
  for (const relative of files) {
    const encoded = Buffer.from(relative, "utf8");
    const body = readFileSync(new URL(relative, root));
    const nameLen = Buffer.alloc(4);
    nameLen.writeUInt32BE(encoded.length, 0);
    const bodyLen = Buffer.alloc(8);
    bodyLen.writeBigUInt64BE(BigInt(body.length), 0);
    digest.update(nameLen);
    digest.update(encoded);
    digest.update(bodyLen);
    digest.update(body);
  }
  return digest.digest("hex");
}

for (const pack of ["app-catalog/v1.2", "app-manage/v1"]) {
  it(`pins every file in spec/${pack} with contract_pack PINNED-SHA256`, () => {
    const root = new URL(`../../../spec/${pack}/`, import.meta.url);
    const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { pack_files: string[] };
    const pin = readFileSync(new URL("PINNED-SHA256", root), "utf8").trim();
    expect(pin).toMatch(/^[0-9a-f]{64}$/u);
    expect(packDigest(root, contract.pack_files)).toBe(pin);
  });
}

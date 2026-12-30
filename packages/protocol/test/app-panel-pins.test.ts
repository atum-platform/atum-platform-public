import { createHash } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";

for (const pack of ["app-panel/v1", "look-pack/v1.2"]) {
  it(`pins every file in ${pack} with the look-pack v1.1 checksum convention`, () => {
    const root = new URL(`../../../spec/${pack}/`, import.meta.url);
    const pins = readFileSync(new URL("PINNED-SHA256", root), "utf8").trim().split("\n");
    const files = pins.map(line => {
      const match = /^([0-9a-f]{64})  (.+)$/u.exec(line);
      expect(match).not.toBeNull();
      const digest = match![1]!;
      const file = match![2]!;
      expect(createHash("sha256").update(readFileSync(new URL(file, root))).digest("hex"), file).toBe(digest);
      return file;
    });
    const actualFiles = readdirSync(root, { recursive: true, withFileTypes: true })
      .filter(entry => entry.isFile() && entry.name !== "PINNED-SHA256")
      .map(entry => relative(fileURLToPath(root), join(entry.parentPath, entry.name)).replaceAll("\\", "/"));
    expect(files.sort()).toEqual(actualFiles.sort());
  });
}

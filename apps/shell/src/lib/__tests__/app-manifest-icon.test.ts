// @vitest-environment node
import { createHash } from "node:crypto";
import { mkdtempSync, mkdirSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-registration", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-registration")>("@/lib/app-registration"),
  resolveAppRegistration: async (slug: string) => (await import("@/lib/__tests__/registration-fixture")).registrationFixture(slug),
}));
vi.mock("@/lib/app-link-state", () => ({ readAppLinkState: async () => ({ state: "linked" }) }));

import { resetAppManifestIconCache, resolveAppManifest } from "@/lib/app-manifest";
import { configuredAppRegistration } from "@/lib/app-registration";

const iconPath = configuredAppRegistration("moon", {})!.specialist.avatarSrc!;
const iconName = basename(iconPath);

const moonAppId = "00000000-0000-4000-8000-000000000002";
const moonVersionId = "66666666-6666-4666-8666-666666666666";

const service = {
  schema: () => ({
    rpc: async () => ({ data: null, error: null }),
    from: () => ({
      select: () => ({
        eq: () => ({
          maybeSingle: async () => ({ data: { id: moonAppId, status: "active", active_version_id: moonVersionId }, error: null }),
        }),
      }),
    }),
  }),
} as never;

function publicDirectoryWith(bytes: Buffer | null) {
  const directory = mkdtempSync(join(tmpdir(), "atum-manifest-icon-"));
  if (bytes) {
    mkdirSync(join(directory, "specialists"), { recursive: true });
    writeFileSync(join(directory, "specialists", iconName), bytes);
  }
  return directory;
}

async function iconFrom(publicDirectory: string) {
  const resolution = await resolveAppManifest({
    app: "moon",
    userId: "44444444-4444-4444-8444-444444444444",
    service,
    environment: {} as NodeJS.ProcessEnv,
    publicOrigin: "https://atum.test",
    publicDirectory,
  });
  if (resolution.status !== "ready") throw new Error(`unexpected ${resolution.status}`);
  return resolution.manifest.app.icon;
}

beforeEach(() => resetAppManifestIconCache());

describe("app manifest icon digest", () => {
  it("digests the exact bytes under the given public directory", async () => {
    const bytes = Buffer.from("moon-avatar-bytes-a");
    const icon = await iconFrom(publicDirectoryWith(bytes));
    expect(icon).toEqual({
      url: new URL(iconPath, "https://atum.test").href,
      sha256: createHash("sha256").update(bytes).digest("hex"),
    });
  });

  it("keys the cache by resolved path, so two directories never share a digest", async () => {
    const first = await iconFrom(publicDirectoryWith(Buffer.from("bytes-a")));
    const second = await iconFrom(publicDirectoryWith(Buffer.from("bytes-b")));
    expect(first?.sha256).not.toBe(second?.sha256);
  });

  it("returns null for a missing asset and does not poison a later directory that has it", async () => {
    expect(await iconFrom(publicDirectoryWith(null))).toBeNull();
    expect(await iconFrom(publicDirectoryWith(Buffer.from("present")))).not.toBeNull();
  });

  it("refuses a file symlink that escapes the public directory", async () => {
    const outside = mkdtempSync(join(tmpdir(), "atum-manifest-outside-"));
    writeFileSync(join(outside, "secret.png"), "outside-bytes");
    const directory = publicDirectoryWith(null);
    mkdirSync(join(directory, "specialists"), { recursive: true });
    symlinkSync(join(outside, "secret.png"), join(directory, "specialists", iconName));
    expect(await iconFrom(directory)).toBeNull();
  });

  it("refuses a directory symlink that escapes the public directory", async () => {
    const outside = mkdtempSync(join(tmpdir(), "atum-manifest-outside-"));
    writeFileSync(join(outside, iconName), "outside-bytes");
    const directory = publicDirectoryWith(null);
    symlinkSync(outside, join(directory, "specialists"));
    expect(await iconFrom(directory)).toBeNull();
  });

  it("re-digests an asset replaced at the same path", async () => {
    const directory = publicDirectoryWith(Buffer.from("first"));
    const first = await iconFrom(directory);
    const file = join(directory, "specialists", iconName);
    writeFileSync(file, "second-and-longer");
    utimesSync(file, new Date(Date.now() + 5_000), new Date(Date.now() + 5_000));
    const second = await iconFrom(directory);
    expect(second?.sha256).toBe(createHash("sha256").update("second-and-longer").digest("hex"));
    expect(second?.sha256).not.toBe(first?.sha256);
  });
});

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  AppConformanceReportSchema,
  AppSubmissionSchema,
  appSubmissionDigest,
  sanitizeLookPackSvg,
  validateLookPackSubmission,
} from "../src/index.js";

const fixtureDir = new URL("../../../scripts/fixtures/app-submission/starter/", import.meta.url);
const readFixtureBytes = (name: string) => readFileSync(new URL(name, fixtureDir));
const sha256 = (buf: Uint8Array) => createHash("sha256").update(buf).digest("hex");

function verifyBundleIntegrity(
  submissionRaw: Uint8Array,
  groundSvgRaw: Uint8Array,
  reportRaw: unknown,
  reviewedOrigin: string,
) {
  const submission = AppSubmissionSchema.parse(JSON.parse(Buffer.from(submissionRaw).toString("utf8")));
  if (submission.declared_origin !== reviewedOrigin) {
    throw new Error(`declared_origin mismatch: ${submission.declared_origin} !== ${reviewedOrigin}`);
  }
  const report = AppConformanceReportSchema.parse(reportRaw);
  const actualDigest = appSubmissionDigest(submission);
  if (report.submission_digest !== actualDigest) {
    throw new Error("submission_digest mismatch");
  }
  const actualFiles: Record<string, Uint8Array> = {
    "submission.json": submissionRaw,
    "ground.svg": groundSvgRaw,
  };
  for (const entry of report.files) {
    const content = actualFiles[entry.path];
    if (!content) throw new Error(`missing bundle file ${entry.path}`);
    if (sha256(content) !== entry.sha256 || content.byteLength !== entry.bytes) {
      throw new Error(`file hash mismatch for ${entry.path}`);
    }
  }
  if (submission.look) {
    for (const asset of submission.look.assets) {
      const content = actualFiles[asset.file];
      if (!content || sha256(content) !== asset.sha256 || content.byteLength !== asset.bytes) {
        throw new Error(`look asset hash mismatch for ${asset.file}`);
      }
    }
  }
  return { submission, report, digest: actualDigest };
}

describe("scripts/fixtures/app-submission/starter fixture", () => {
  it("validates cleanly, pins stable digest, and passes SVG/Look/vector integrity checks", () => {
    const submissionBytes = readFixtureBytes("submission.json");
    const groundSvgBytes = readFixtureBytes("ground.svg");
    const report = JSON.parse(readFixtureBytes("conformance-report.json").toString("utf8"));

    const verified = verifyBundleIntegrity(
      submissionBytes,
      groundSvgBytes,
      report,
      "https://starter.atum-app.example",
    );
    expect(verified.digest).toBe("b82c3d5a50b30ae31473edc5ccb7a15ae753f78db27fea6ec7fd707b3c9200c7");

    // SVG sanitizer must be idempotent on the starter asset.
    const sanitized = sanitizeLookPackSvg(groundSvgBytes);
    expect(sanitized.success).toBe(true);
    if (sanitized.success) {
      expect(Buffer.from(sanitized.bytes).equals(groundSvgBytes)).toBe(true);
    }

    const lookResult = validateLookPackSubmission(verified.submission.look!.submission, {
      assets: { "ground.svg": { bytes: groundSvgBytes } },
      groundWorst: { light: "#E3ECE9", dark: "#172421" },
    });
    expect(lookResult.success).toBe(true);

    // Report vector hashes match packages/app-protocol/vectors/manifest.json.
    const manifest = JSON.parse(
      readFileSync(new URL("../../app-protocol/vectors/manifest.json", import.meta.url), "utf8"),
    ) as { files: Record<string, { sha256: string; bytes: number }> };
    for (const entry of verified.report.vectors) {
      const name = entry.path.replace(/^vectors\//u, "");
      expect(manifest.files[name], entry.path).toEqual({ sha256: entry.sha256, bytes: entry.bytes });
    }
  });

  it("refuses edited file hash mismatch, operator-only keys, web_origin, and declared_origin mismatch", () => {
    const submissionBytes = readFixtureBytes("submission.json");
    const groundSvgBytes = readFixtureBytes("ground.svg");
    const report = JSON.parse(readFixtureBytes("conformance-report.json").toString("utf8"));

    // 1. Edited asset file fails hash check
    const editedSvg = Buffer.concat([groundSvgBytes, Buffer.from(" ")]);
    expect(() => verifyBundleIntegrity(submissionBytes, editedSvg, report, "https://starter.atum-app.example"))
      .toThrow(/hash mismatch/u);

    // 2. Edited submission file fails hash/digest check
    const editedSubmission = Buffer.from(submissionBytes.toString("utf8").replace("Starter Studio", "Edited Studio"));
    expect(() => verifyBundleIntegrity(editedSubmission, groundSvgBytes, report, "https://starter.atum-app.example"))
      .toThrow(/mismatch/u);

    // 3. Operator-only key rejected by AppSubmissionSchema
    const parsed = JSON.parse(submissionBytes.toString("utf8")) as Record<string, unknown>;
    expect(AppSubmissionSchema.safeParse({ ...parsed, appId: "00000000-0000-4000-8000-000000000099" }).success).toBe(false);
    expect(AppSubmissionSchema.safeParse({ ...parsed, eligibility: true }).success).toBe(false);

    // 4. web_origin rejected at top level and on surface
    expect(AppSubmissionSchema.safeParse({ ...parsed, web_origin: "https://starter.atum-app.example" }).success).toBe(false);
    const withSurfaceOrigin = structuredClone(parsed) as { surface: Record<string, unknown> };
    withSurfaceOrigin.surface.web_origin = "https://starter.atum-app.example";
    expect(AppSubmissionSchema.safeParse(withSurfaceOrigin).success).toBe(false);

    // 5. Compare-only declared_origin mismatch refused
    expect(() => verifyBundleIntegrity(submissionBytes, groundSvgBytes, report, "https://different.atum-app.example"))
      .toThrow(/declared_origin mismatch/u);
  });
});

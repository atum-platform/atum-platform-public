// @vitest-environment node
/**
 * The CI contract that keeps a registration edit from taking an app offline.
 *
 * The Shell serves an app only while sha256(canonical registration entry)
 * equals the active approved version's manifest_digest. Changing any byte of an
 * entry in app-registrations.json therefore needs a promoted successor version,
 * and the promotion must be recorded in app-registration-approvals.json in the
 * same change. The first block compares the two real files; the second proves the
 * comparison on synthetic data. Neither holds a digest literal.
 */
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import approvals from "../app-registration-approvals.json" with { type: "json" };
import activeBundle from "../app-registrations.json" with { type: "json" };
import stagedBundle from "../app-registrations.staged.json" with { type: "json" };
import baseline1347Fixture from "./fixtures/app-registrations-baseline-1347ffaca.json" with { type: "json" };
import { checkBundledRegistrations, type BundledRegistrationFingerprint } from "../app-registration-approvals";
import {
  AppRegistrationSchema,
  appRegistrationDigest,
  configuredAppRegistration,
  validateCompleteBundledRegistrations,
} from "../app-registration";

type Entry = NonNullable<ReturnType<typeof configuredAppRegistration>>;
const repository = fileURLToPath(new URL("../../../../../", import.meta.url));

describe("bundled registrations are promoted before they are bundled", () => {
  it("every bundled active and staged registration passes the complete shared validator (approvals, G2/G3/G4/G8/G9, and glyphs)", () => {
    // Runs the exact same complete active+staged validator used by scripts/app-registration.mjs --check
    // and scripts/app-promote.mjs deployed-Shell staged proof. Valid non-empty staged bundles pass cleanly.
    const result = validateCompleteBundledRegistrations({
      rawActive: activeBundle,
      rawStaged: stagedBundle,
      approvals,
    });
    expect(result.activeIssues).toEqual([]);
    expect(result.stagedIssues).toEqual([]);
    expect(result.approvalProblems.map(problem => problem.message)).toEqual([]);
    expect(result.glyphIssues).toEqual([]);
    expect(result.ok).toBe(true);
  });
  it("every recorded promotion points at a committed record", () => {
    for (const app of approvals.apps) {
      for (const version of app.versions) {
        expect(existsSync(`${repository}${version.record}`), `${app.slug} ${version.appVersionId}: ${version.record}`).toBe(true);
      }
    }
  });
  it("preserves exact pre-refactor digests across all six immutable baseline fixtures (including ben and taylor)", () => {
    // Immutable baseline oracle captured at 1347ffaca via `scripts/app-registration.mjs --check`
    // before the Slice P4 public surface extraction into @atum-platform/app-protocol.
    // Anchored on immutable baseline fixtures so future legitimate promotions of production
    // app-registrations.json do not break CI while digest invariance remains permanently proven.
    const expectedDigests: Record<string, string> = {
      troly: "3282892d8d2316f9eff75c2a7f1aea99ca1fd7a0a86353b2ecd9f43f7b610641",
      moon: "777e6b97fb2578b6bb1cdbc80c7874820cc08ab3d7d067c59821046034e3ae56",
      andy: "c3a29a413b874c0dfd50debac7c8d999d615bdb4aa5e215ed9b8d7c37fae5670",
      skinexa: "8e9cf2655bd21486b2040e161f584d3ed325271be2b4c99211e8baf7f457136f",
      ben: "8548ca57f48106c3cb56895ae480a3baa87ed7992c3d1a6486fc2901e51c36a5",
      taylor: "80991ec659f7c810ca7c465a7314c61491371f118ef8365e03ed602ff120225e",
    };
    const actual = Object.fromEntries(
      baseline1347Fixture.map(raw => {
        const entry = AppRegistrationSchema.parse(raw);
        return [entry.specialist.id, appRegistrationDigest(entry)];
      }),
    );
    expect(actual).toEqual(expectedDigests);
  });
});

describe("the contract itself", () => {
  const APP_ID = "55555555-5555-4555-8555-555555555555";
  const registration = (): Entry => {
    const entry = structuredClone(configuredAppRegistration("moon", {})!);
    entry.appId = APP_ID;
    entry.specialist.id = "river";
    return entry;
  };
  const fingerprint = (entry: Entry): BundledRegistrationFingerprint => ({ slug: entry.specialist.id, appId: entry.appId, digest: appRegistrationDigest(entry) });
  const version = (entry: Entry, state: "active" | "staged" | "superseded", id: string, recordPath?: string) => {
    const { digest } = fingerprint(entry);
    const defaultRecord = state === "staged"
      ? "docs/operations/promotions/river-staged.plan.json"
      : "docs/session-logs/2026-10-17-app-registration-approvals.md";
    return { appVersionId: id, digest, label: `river+registration.${digest.slice(0, 12)}`, state, record: recordPath ?? defaultRecord };
  };
  const record = (...versions: ReturnType<typeof version>[]) => ({ slug: "river", appId: APP_ID, versions });
  const file = (...apps: unknown[]) => ({ profile: "atum.app-registration-approvals/1", apps });
  const V1 = "11111111-1111-4111-8111-111111111111";
  const V2 = "22222222-2222-4222-8222-222222222222";

  it("passes while the bundled registration is the active approved version", () => {
    const entry = registration();
    expect(checkBundledRegistrations([fingerprint(entry)], file(record(version(entry, "active", V1))))).toEqual([]);
  });
  it("fails when an entry changes without a matching approved version, and names the app and the recipe", () => {
    const entry = registration();
    const approved = file(record(version(entry, "active", V1)));
    entry.specialist.name = "Edited without a promotion";
    const [problem, ...rest] = checkBundledRegistrations([fingerprint(entry)], approved);
    expect(rest).toEqual([]);
    expect(problem).toMatchObject({ slug: "river", code: "fingerprint_not_approved" });
    expect(problem!.message).toMatch(/river: the bundled registration hashes to [0-9a-f]{12} but the active approved version/u);
    expect(problem!.message).toContain("docs/operations/app-registration.md");
  });
  it.each([
    ["the name", (entry: Entry) => { entry.specialist.name = "Another name"; }],
    ["the roster order", (entry: Entry) => { entry.specialist.rosterOrder += 1; }],
    ["the avatar path", (entry: Entry) => { entry.specialist.avatarSrc = "/specialists/another-avatar.png"; }],
    ["the presentation", (entry: Entry) => { entry.presentation = { ...entry.presentation, roster_default: !entry.presentation?.roster_default }; }],
    ["the surface origin", (entry: Entry) => { entry.surface = { web_origin: "https://elsewhere.example", panel_menu: [], composer_actions: [] }; }],
    ["the connection URL", (entry: Entry) => { entry.connection = { authorizeUrl: "https://elsewhere.example/connect" }; }],
  ] as const)("a change to %s moves the fingerprint and is caught", (_name, mutate) => {
    const entry = registration();
    const approved = file(record(version(entry, "active", V1)));
    mutate(entry);
    expect(checkBundledRegistrations([fingerprint(entry)], approved).map(problem => problem.code)).toEqual(["fingerprint_not_approved"]);
  });
  it("passes once the successor is recorded as active and its predecessor as superseded", () => {
    const before = registration();
    const after = registration();
    after.specialist.name = "Edited and promoted";
    expect(checkBundledRegistrations([fingerprint(after)], file(record(version(before, "superseded", V1), version(after, "active", V2))))).toEqual([]);
  });
  it("points a rollback at the superseded version it matches", () => {
    const old = registration();
    const current = registration();
    current.specialist.name = "Newer";
    const problems = checkBundledRegistrations([fingerprint(old)], file(record(version(old, "superseded", V1), version(current, "active", V2))));
    expect(problems.map(problem => problem.code)).toEqual(["fingerprint_not_approved"]);
    expect(problems[0]!.message).toContain(V1);
  });
  it("requires a decision for every bundled app, and allows one that was never promoted", () => {
    const entry = registration();
    expect(checkBundledRegistrations([fingerprint(entry)], file()).map(problem => problem.code)).toEqual(["no_approval_entry"]);
    expect(checkBundledRegistrations([fingerprint(entry)], file(record()))).toEqual([]);
  });
  it("refuses a record for a different app id, or without exactly one active version", () => {
    const entry = registration();
    expect(checkBundledRegistrations([{ ...fingerprint(entry), appId: "66666666-6666-4666-8666-666666666666" }], file(record(version(entry, "active", V1)))).map(problem => problem.code))
      .toEqual(["app_id_mismatch"]);
    expect(checkBundledRegistrations([fingerprint(entry)], file(record(version(entry, "superseded", V1)))).map(problem => problem.code)).toEqual(["no_active_version"]);
    expect(checkBundledRegistrations([fingerprint(entry)], file(record(version(entry, "active", V1), version(entry, "active", V2)))).map(problem => problem.code))
      .toEqual(["multiple_active_versions"]);
  });
  it("refuses a malformed record, a duplicate app, a duplicate version and a label copied from another promotion", () => {
    const entry = registration();
    const active = version(entry, "active", V1);
    expect(checkBundledRegistrations([fingerprint(entry)], { profile: "other", apps: [] }).map(problem => problem.code)).toEqual(["invalid_record"]);
    expect(checkBundledRegistrations([fingerprint(entry)], file(record(active), record(active))).map(problem => problem.code)).toContain("invalid_record");
    expect(checkBundledRegistrations([fingerprint(entry)], file(record(active, { ...active, state: "superseded" }))).map(problem => problem.code)).toContain("invalid_record");
    expect(checkBundledRegistrations([fingerprint(entry)], file(record({ ...active, label: "river-without-the-digest" }))).map(problem => problem.code)).toContain("invalid_record");
  });

  describe("P3 staged successor symmetric approval contract (Guardrails G3 & G4)", () => {
    const V3 = "33333333-3333-4333-8333-333333333333";
    const stagedCandidate = (): Entry => {
      const next = registration();
      delete next.agentSources;
      next.surface!.panel_menu.push({
        id: "staged-page",
        label_vi: "Trang thử nghiệm",
        label_en: "Staged page",
        icon: "sparkle",
        path: "/staged-page",
      });
      return next;
    };

    it("passes when active and staged entries each match their distinct active and staged approval records", () => {
      const activeEntry = registration();
      const stagedEntry = stagedCandidate();
      const approved = file(record(version(activeEntry, "active", V1), version(stagedEntry, "staged", V2)));
      expect(checkBundledRegistrations([fingerprint(activeEntry)], approved, [fingerprint(stagedEntry)])).toEqual([]);
      const complete = validateCompleteBundledRegistrations({
        rawActive: [activeEntry],
        rawStaged: [stagedEntry],
        approvals: approved,
      });
      expect(complete.ok).toBe(true);
      expect(complete.glyphIssues).toEqual([]);
    });

    it("refuses a staged registration with an unapproved or App-Review-excluded glyph even when approvals match (P1-2)", () => {
      const activeEntry = registration();
      const badGlyphStaged = stagedCandidate();
      badGlyphStaged.surface!.panel_menu.push({
        id: "bad-glyph-route",
        label_vi: "Lỗi biểu tượng",
        label_en: "Bad glyph",
        icon: "not-a-glyph",
        path: "/bad-glyph",
      });
      const excludedGlyphStaged = stagedCandidate();
      excludedGlyphStaged.surface!.panel_menu.push({
        id: "gift-route",
        label_vi: "Quà tặng",
        label_en: "Gift",
        icon: "gift",
        path: "/gift",
      });
      for (const bad of [badGlyphStaged, excludedGlyphStaged]) {
        const approved = file(record(version(activeEntry, "active", V1), version(bad, "staged", V2)));
        const complete = validateCompleteBundledRegistrations({
          rawActive: [activeEntry],
          rawStaged: [bad],
          approvals: approved,
        });
        expect(complete.ok).toBe(false);
        expect(complete.approvalProblems).toEqual([]);
        expect(complete.glyphIssues.length).toBeGreaterThan(0);
        expect(complete.glyphIssues[0]).toContain("[staged]");
      }
    });

    it("refuses cross-app appVersionId reuse and identical outgoing/staged record paths (P2 G3)", () => {
      const river = registration();
      const stagedRiver = stagedCandidate();
      // Same record path on active and staged -> refused
      const sameRecordApprovals = file(record(
        version(river, "active", V1, "docs/operations/shared.sql"),
        version(stagedRiver, "staged", V2, "docs/operations/shared.sql"),
      ));
      const sameRecordProblems = checkBundledRegistrations([fingerprint(river)], sameRecordApprovals, [fingerprint(stagedRiver)]);
      expect(sameRecordProblems.map(p => p.code)).toContain("invalid_record");
      expect(sameRecordProblems.some(p => p.message.includes("reuses active record path"))).toBe(true);

      // Cross-app appVersionId reuse -> refused
      const creek = registration();
      creek.appId = "77777777-7777-4777-8777-777777777777";
      creek.specialist.id = "creek";
      const creekApprovals = file(
        record(version(river, "active", V1)),
        { slug: "creek", appId: creek.appId, versions: [version(creek, "active", V1)] },
      );
      const crossAppProblems = checkBundledRegistrations([fingerprint(river), fingerprint(creek)], creekApprovals);
      expect(crossAppProblems.map(p => p.code)).toContain("invalid_record");
      expect(crossAppProblems.some(p => p.message.includes("reuses version"))).toBe(true);
    });

    it("refuses a bundled staged entry with no staged approval record (G4)", () => {
      const activeEntry = registration();
      const stagedEntry = stagedCandidate();
      const approved = file(record(version(activeEntry, "active", V1)));
      expect(checkBundledRegistrations([fingerprint(activeEntry)], approved, [fingerprint(stagedEntry)]).map(p => p.code))
        .toEqual(["staged_approval_missing"]);
    });

    it("refuses an orphaned staged approval record with no bundled staged entry (G4)", () => {
      const activeEntry = registration();
      const stagedEntry = stagedCandidate();
      const approved = file(record(version(activeEntry, "active", V1), version(stagedEntry, "staged", V2)));
      expect(checkBundledRegistrations([fingerprint(activeEntry)], approved, []).map(p => p.code))
        .toEqual(["staged_entry_missing"]);
    });

    it("refuses a staged digest mismatch, duplicate staged entries, multiple staged records, or staged === active (G3 & G4)", () => {
      const activeEntry = registration();
      const stagedEntry = stagedCandidate();
      const otherStaged = stagedCandidate();
      otherStaged.presentation = { affiliation: "partner" };

      // Staged digest differs from staged approval digest
      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(activeEntry, "active", V1), version(otherStaged, "staged", V2))),
          [fingerprint(stagedEntry)],
        ).map(p => p.code),
      ).toEqual(["staged_fingerprint_not_approved"]);

      // Staged digest equals active digest
      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(activeEntry, "active", V1), version(activeEntry, "staged", V2))),
          [fingerprint(activeEntry)],
        ).map(p => p.code),
      ).toContain("staged_digest_matches_active");

      // Duplicate staged entry in bundled staged list
      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(activeEntry, "active", V1), version(stagedEntry, "staged", V2))),
          [fingerprint(stagedEntry), fingerprint(stagedEntry)],
        ).map(p => p.code),
      ).toEqual(["duplicate_staged_entry"]);

      // Multiple staged versions in approvals
      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(activeEntry, "active", V1), version(stagedEntry, "staged", V2), version(otherStaged, "staged", V3))),
          [fingerprint(stagedEntry)],
        ).map(p => p.code),
      ).toEqual(["multiple_staged_versions"]);

      // Same appVersionId reused across active and staged
      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(activeEntry, "active", V1), version(stagedEntry, "staged", V1))),
          [fingerprint(stagedEntry)],
        ).map(p => p.code),
      ).toContain("invalid_record");

      // Staged label missing digest12
      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(activeEntry, "active", V1), { ...version(stagedEntry, "staged", V2), label: "river+missing-digest" })),
          [fingerprint(stagedEntry)],
        ).map(p => p.code),
      ).toContain("invalid_record");

      // Staged without active version
      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(stagedEntry, "staged", V2))),
          [fingerprint(stagedEntry)],
        ).map(p => p.code),
      ).toContain("staged_without_active_version");

      // Staged unknown app or mismatched appId (G2)
      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(activeEntry, "active", V1))),
          [{ ...fingerprint(stagedEntry), slug: "ghost" }],
        ).map(p => p.code),
      ).toEqual(["staged_unknown_app"]);

      expect(
        checkBundledRegistrations(
          [fingerprint(activeEntry)],
          file(record(version(activeEntry, "active", V1))),
          [{ ...fingerprint(stagedEntry), appId: "66666666-6666-4666-8666-666666666666" }],
        ).map(p => p.code),
      ).toEqual(["staged_app_id_mismatch"]);
    });
  });
});

/**
 * Asset bytes are not part of a fingerprint; the declared path is. A PNG swapped
 * in place under public/specialists needs no promotion, but pointing
 * `specialist.avatarSrc` at another file does. The platform bot's portrait
 * (atum_private.app_bots.avatar_path and avatar_sha256) is database state outside
 * the registration, so changing it never moves a fingerprint.
 */
describe("what an avatar change does to a fingerprint", () => {
  const entry = () => structuredClone(configuredAppRegistration("moon", {})!);
  it("moves with the declared path and with nothing else about the asset", () => {
    expect(appRegistrationDigest(entry())).toBe(appRegistrationDigest(entry()));
    const repathed = entry();
    repathed.specialist.avatarSrc = `${repathed.specialist.avatarSrc}?v=2`;
    expect(appRegistrationDigest(repathed)).not.toBe(appRegistrationDigest(entry()));
  });
  it("cannot carry a bot portrait hash: the registration schema is strict and has no such field", () => {
    expect(() => appRegistrationDigest({ ...entry(), avatar_sha256: "a".repeat(64) } as never)).toThrow();
  });
});

describe("promotion recipe and panel verification runbook", () => {
  it("documents all six version-scoped declarations, v1/v2 launch registrars, and the panel check SQL", () => {
    const doc = readFileSync(`${repository}docs/operations/app-registration.md`, "utf8");
    const start = doc.indexOf("## Changing a registration (promotion recipe)");
    expect(start).toBeGreaterThan(-1);
    const nextHeading = doc.indexOf("\n## ", start + 1);
    const recipe = nextHeading === -1 ? doc.slice(start) : doc.slice(start, nextHeading);

    expect(recipe).toContain("all six");
    expect(recipe).not.toContain("all five");
    expect(recipe).toContain("atum.register_app_panel");
    expect(recipe).toContain("atum.app_panels");
    expect(recipe).toContain("first_activated_at");
    expect(recipe).toContain("atum.register_bot_panel_launch");
    expect(recipe).toContain("atum.app-launch/2");
    expect(recipe).toContain("atum.register_app_launch_endpoint");
    expect(recipe).toContain("atum.app-launch/1");
    expect(recipe).toContain("atum.register_app_version_network_origin");
    expect(recipe).toMatch(/claim return uris/i);
    expect(recipe).toContain("atum.app_claim_return_uris");
    expect(recipe).toMatch(/lifecycle endpoint/i);
    expect(recipe).toContain("atum.app_lifecycle_endpoints");
    expect(recipe).toMatch(/action capabilities/i);
    expect(recipe).toContain("atum.app_version_action_capabilities");
    expect(recipe).toContain("docs/operations/check-active-app-panels.sql");
    // P1 #1: compare against recorded approvals before prescribing a successor promotion.
    expect(recipe).toContain("app-registration-approvals.json");
    expect(recipe).toContain("rolled_back_to_panelless_version");
    expect(recipe).toContain("staged_only");
    // P1 #2: both copied and edited panels must be validated against emitted routes.
    expect(recipe).toMatch(/both\s+copied and edited/i);
    expect(recipe).toContain("appPanelSchemaForRoutes");
    expect(recipe).toContain("ios_non_commerce_route_ids");
    expect(recipe).toContain("atum_private.app_bots.open_route");
    expect(recipe).toMatch(/row presence only/i);
    // P1 #3: preserve outgoing launch endpoint enabled state instead of blindly enabling.
    expect(recipe).toMatch(/preserve the outgoing version's `enabled` state/i);
    expect(recipe).toMatch(/only\*\* if the outgoing launch\s+endpoint was `enabled = true`/i);
  });

  it("ships a standalone read-only SQL check starting directly with SELECT", () => {
    const sqlPath = `${repository}docs/operations/check-active-app-panels.sql`;
    expect(existsSync(sqlPath)).toBe(true);
    const sql = readFileSync(sqlPath, "utf8");

    expect(sql).toMatch(/^SELECT\b/i);
    expect(sql).not.toMatch(/^\s*(--|\/\*)/);
    expect(sql).not.toMatch(/\b(INSERT|UPDATE|DELETE|ALTER|DROP|TRUNCATE|CREATE|GRANT|REVOKE|COPY|PERFORM|CALL)\b/i);
    expect(sql).toContain("atum.app_panels");
    expect(sql).toContain("atum.apps.active_version_id");
    expect(sql).toContain("atum.app_launch_endpoints");
    expect(sql).toContain("launch_profile");
    // P1 #1: distinguish strictly earlier activated predecessors from staged and later-activated panels.
    expect(sql).toContain("pv.first_activated_at IS NOT NULL");
    expect(sql).toContain("v.first_activated_at IS NOT NULL");
    expect(sql).toContain("pv.first_activated_at < v.first_activated_at");
    expect(sql).toContain("prior_activated_panel_count");
    expect(sql).toContain("staged_unactivated_panel_count");
    expect(sql).toContain("later_activated_panel_count");
    expect(sql).toContain("rolled_back_to_panelless_version");
    expect(sql).toContain("staged_only");
    expect(sql).toContain("MISSING_APP_PANEL");
  });
});

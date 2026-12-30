// Read-only operator aid. Run with Node's react-server condition because the
// same declaration parser is intentionally unavailable to browser bundles.
//
//   node --conditions=react-server --experimental-strip-types scripts/app-registration.mjs [slug ...] [--check]
//     [--db-url <postgres-url> [--trust <atum.app-registry-trust/1 file>]]
//
// Prints each configured entry's manifest_digest (and any staged P3 successor digest)
// and whether active + staged entries match apps/shell/src/lib/app-registration-approvals.json.
// --check exits 1 when any active or staged entry violates Guardrails G2-G4, G8-G9,
// or declares a glyph outside the shared vocabulary (atum.bot-api/1.5).
//
// With --db-url (the executor login `app-promote` uses) each line also carries `registry`:
// the app's versions in the database, whether each one's registration document is stored,
// and each current approval; --trust verifies those approvals locally. A slug with no
// bundled entry is then read from the registry alone. Nothing is written, and without
// --db-url no database is contacted (the ambient DATABASE_URL is deliberately ignored).
import { readFileSync } from "node:fs";
import {
  appRegistrations,
  appRegistrationDigest,
  hasAppRegistrationsOverride,
  validateCompleteBundledRegistrations,
} from "../apps/shell/src/lib/app-registration.ts";

const check = process.argv.includes("--check");
const requested = [];
const options = { "--db-url": null, "--trust": null };
for (let index = 2; index < process.argv.length; index += 1) {
  const argument = process.argv[index];
  if (argument === "--check") continue;
  if (Object.hasOwn(options, argument)) {
    options[argument] = process.argv[index += 1] ?? null;
    if (!options[argument]) throw new Error(`${argument} needs a value`);
    continue;
  }
  requested.push(argument);
}
const dbUrl = options["--db-url"];
if (options["--trust"] && !dbUrl) throw new Error("--trust needs --db-url");
const overrideActive = hasAppRegistrationsOverride(process.env);
const entries = appRegistrations();
const registryOnly = requested.filter(slug => !entries.some(entry => entry.specialist.id === slug));
if (registryOnly.length > 0 && !dbUrl) {
  throw new Error("Unknown registered app slug");
}
// Loaded only when a database is named: the default run stays a pure file check.
const registry = dbUrl ? await import("./app-promote-registry.mjs") : null;
const trust = registry && options["--trust"] ? registry.loadTrustConfig({ path: options["--trust"] }).config : null;
const registryView = appId => registry ? { registry: registry.readRegistryStatus({ dbUrl, appId, trust }) } : {};

// Guardrail G5: when ATUM_APP_REGISTRATIONS_JSON is set, never read app-registrations.staged.json
// and exclude bundled staged approval records from override diagnostics.
const rawStaged = overrideActive
  ? []
  : JSON.parse(readFileSync(new URL("../apps/shell/src/lib/app-registrations.staged.json", import.meta.url), "utf8"));
const approvals = JSON.parse(readFileSync(new URL("../apps/shell/src/lib/app-registration-approvals.json", import.meta.url), "utf8"));
const validation = validateCompleteBundledRegistrations({
  rawActive: entries,
  rawStaged,
  approvals,
  ignoreStaged: overrideActive,
});
const { stagedEntries, stagedIssues, approvalProblems: problems, glyphIssues } = validation;

const stagedBySlug = new Map(stagedEntries.map(entry => [entry.specialist.id, entry]));
const selected = entries.filter(entry => requested.length === 0 || requested.includes(entry.specialist.id));
for (const entry of selected) {
  const slug = entry.specialist.id;
  const stagedEntry = stagedBySlug.get(slug) ?? null;
  const ownProblems = [
    ...problems.filter(problem => problem.slug === slug || problem.slug === "*"),
    ...stagedIssues.filter(issue => issue.slug === slug || issue.slug === "*"),
  ];
  console.log(JSON.stringify({
    app_id: entry.appId,
    app: slug,
    manifest_digest: appRegistrationDigest(entry),
    ...(stagedEntry ? { staged_manifest_digest: appRegistrationDigest(stagedEntry) } : {}),
    ...(overrideActive ? { override_active: true, staged_ignored: true } : {}),
    // true: active (and any staged) entries match their committed approval records.
    approved: ownProblems.length === 0,
    approval_problems: ownProblems.map(problem => problem.message),
    ordinary_profile: entry.ordinaryProfile,
    memory_context: entry.memoryContext,
    memory_categories: entry.specialist.sharedMemoryCategories,
    connection_authorize_url: entry.connection?.authorizeUrl ?? null,
    web_origin: entry.surface?.web_origin ?? null,
    about: entry.presentation?.about ?? null,
    manage: entry.surface?.manage ?? null,
    ...registryView(entry.appId),
  }));
}
for (const slug of registryOnly) {
  const app = registry.readRegistryAppBySlug({ dbUrl, slug });
  if (!app) throw new Error("Unknown registered app slug");
  console.log(JSON.stringify({
    app_id: app.id,
    app: slug,
    bundled: false,
    app_status: app.status,
    active_version_id: app.active_version_id,
    ...registryView(app.id),
  }));
}
if (check && !validation.ok) {
  for (const issue of validation.activeIssues) console.error(`active invalid: ${issue}`);
  for (const issue of stagedIssues) console.error(`staged invalid: ${issue.message}`);
  for (const problem of problems) console.error(`not approved: ${problem.message}`);
  for (const issue of glyphIssues) console.error(`glyph: ${issue}`);
  process.exit(1);
}

import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { gzipSync } from "node:zlib";
import { createInterface } from "node:readline/promises";
import {
  AppSubmissionBundleV2Schema, AppSubmissionV2Schema, appSubmissionBundleV2ExpectedFiles,
  appSubmissionBundleV2Issues, appSubmissionBundleV2ManifestText, canonicalJson,
} from "@atum/protocol";
import { projectRegistration, projectVersionDeclarations } from "../apps/shell/src/lib/app-registration-projection.ts";
import { buildAppReviewRecord } from "../apps/shell/src/lib/app-submissions/review-record.ts";
import { fetchDomainProofDigest } from "../apps/shell/src/lib/app-submissions/guarded-fetch.ts";
import { buildLookPackPublished, canonicalAppIcon } from "../apps/shell/src/lib/look-packs/pipeline.ts";
import { artifactName, hash, validateEvidence } from "./app-submission-attestation.mjs";
import {
  admitRegistrationDocument, botChecklist, captureLookPointer, jsonLiteral, planEvidenceReference,
  putDocument, readRegistryAppBySlug, registryQuery, stageDraft, textLiteral, uuidLiteral,
} from "./app-promote-registry.mjs";

const requireShell = createRequire(new URL("../apps/shell/package.json", import.meta.url));
const workflow = ".github/workflows/app-submission-attestation.yml";
const read = path => JSON.parse(readFileSync(path, "utf8"));
const refuse = reason => { throw new Error(`refused:${reason}`); };

// The hourly sweep (0653 app_submission_cleanup) deletes every `<uuid>/<sha256>` object
// that has no expected-file row. Private renditions must outlive it from stage to apply,
// so they use a key shape it never lists.
export const renditionKey = (appId, sha256) => `${appId}/renditions/${sha256}`;

export function quarantine() {
  const { createClient } = requireShell("@supabase/supabase-js");
  const bucket = createClient(process.env.NEXT_PUBLIC_SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY,
    { auth: { persistSession: false, autoRefreshToken: false } }).storage.from("app-submission-quarantine");
  return {
    async get(key) {
      const { data, error } = await bucket.download(key);
      if (error && ![400, 404].includes(Number(error.statusCode ?? error.status))) refuse("quarantine_unavailable");
      if (error || !data) refuse("quarantine_object_missing");
      return Buffer.from(await data.arrayBuffer());
    },
    async put(key, bytes) {
      const { error } = await bucket.upload(key, bytes, { upsert: false, contentType: "application/octet-stream" });
      if (error && !/duplicate|exists/iu.test(error.message)) refuse("quarantine_upload_failed");
      if (hash(await this.get(key)) !== hash(bytes)) refuse("quarantine_object_missing");
    },
    async sign(key) {
      const { data, error } = await bucket.createSignedUrl(key, 900);
      if (error || !data) refuse("quarantine_url_failed");
      return data.signedUrl;
    },
  };
}

export function submissionRow(dbUrl, id) {
  const row = registryQuery({ dbUrl, authority: true, readOnly: true,
    expression: `atum.app_submission_read_for_stage(${uuidLiteral(id)})` });
  if (row.id !== id || !["accepted", "staged", "rolled_back", "live"].includes(row.state)
    || row.decision?.decision !== "accept" || row.owner?.developer !== row.developer
    || row.owner.latest_accepted_submission !== id || row.challenge?.normalized_origin !== row.origin
    || !row.challenge.proven_at || !row.reviewed_by) refuse("submission_not_current");
  return row;
}

export async function vettedBundle(row, store) {
  const manifest = AppSubmissionBundleV2Schema.parse(JSON.parse(row.manifest));
  const submission = AppSubmissionV2Schema.parse(row.submission);
  if (appSubmissionBundleV2Issues(submission, manifest).length ||
      appSubmissionBundleV2ManifestText(manifest) !== row.manifest || hash(row.manifest) !== row.manifest_sha256 ||
      manifest.bundle_id !== row.bundle_id || manifest.submission_digest !== row.submission_digest ||
      submission.declared_origin !== row.origin || submission.app_revision !== row.app_revision) refuse("bundle_mismatch");
  const expected = appSubmissionBundleV2ExpectedFiles(manifest);
  if (expected.length !== row.files.length) refuse("quarantine_object_missing");
  const files = new Map();
  for (const [i, entry] of expected.entries()) {
    const file = row.files[i];
    if (file.storage_state !== "stored" || Object.keys(entry).some(key => file[key] !== entry[key])) refuse("quarantine_object_missing");
    const bytes = await store.get(`${row.id}/${entry.sha256}`);
    if (!bytes || bytes.length !== entry.bytes || hash(bytes) !== entry.sha256) refuse("quarantine_object_missing");
    files.set(entry.path, entry.role === "manifest" ? Buffer.from(row.manifest) : Buffer.from(bytes));
  }
  return { manifest, files, submission };
}

export async function attestBundle({ row, store, out }) {
  const { files } = await vettedBundle(row, store);
  const inputs = { bundle_id: row.bundle_id, submission_digest: row.submission_digest, accepted_origin: row.origin };
  if (out) {
    mkdirSync(out, { mode: 0o700 });
    for (const [path, bytes] of files) {
      const dest = join(out, path);
      mkdirSync(dirname(dest), { recursive: true });
      writeFileSync(dest, bytes, { flag: "wx", mode: 0o600 });
    }
    return { ...inputs, directory: out };
  }
  const transfer = gzipSync(JSON.stringify({
    runner: readFileSync(new URL("./app-submission-attestation.mjs", import.meta.url), "utf8"),
    files: Array.from(files, ([path, bytes]) => [path, bytes.toString("base64")]),
  }));
  if (transfer.length > 8388608) refuse("transfer_too_large");
  const key = `${row.id}/${hash(transfer)}`;
  await store.put(key, transfer);
  return { ...inputs, bundle_url: await store.sign(key), expires_in: 900 };
}

async function project({ row, fields, store, bundledRegistrationsPath }) {
  const { submission, files, manifest } = await vettedBundle(row, store);
  const icon = await canonicalAppIcon(files.get(`assets/${submission.identity.icon.file}`));
  if (!icon.success) refuse(icon.reason);
  const operator = { iconAssetSha256: icon.icon.sha256, ...fields };
  if (operator.iconAssetSha256 !== icon.icon.sha256) refuse("icon_digest_mismatch");
  const raw = projectRegistration(submission, operator);
  const registration = admitRegistrationDocument({ raw, bundledRegistrationsPath });
  const appId = raw.appId;
  const slug = raw.specialist.id;
  if (row.owner.app_id && (row.owner.app_id !== appId || row.owner.assigned_slug !== slug)) refuse("origin_bound");
  return { ...registration, appId, slug, operator, manifest, files, icon: icon.icon };
}

async function renderLook({ dbUrl, row, entry, files, target }) {
  const { look } = row.submission;
  if (!look) return null;
  const pack = target ?? registryQuery({ dbUrl, readOnly: true, expression: `select jsonb_build_object(
    'packId', coalesce(p.id, ${uuidLiteral(entry.appId)}), 'version', coalesce((select max(v.version)
      from atum.look_pack_versions v where v.pack_id=p.id),0)+1)
    from (values (1)) x left join atum.look_packs p on p.app_id=${uuidLiteral(entry.appId)} and p.publisher_kind='app'` });
  const assets = Object.fromEntries(look.assets.map(({ file }) => [file, { bytes: files.get(`assets/${file}`) }]));
  const result = await buildLookPackPublished(look.submission, {
    ...pack, registration: entry, assets, publisher: { kind: "app", app_id: entry.appId },
  });
  if (!result.success) refuse(`look_invalid:${JSON.stringify(result.problems)}`);
  return { ...result, target: { ...pack, digest: result.published.digest } };
}

export async function stageSubmission({ dbUrl, row, fields, store, bundledRegistrationsPath, label, draftId, version }) {
  const projected = await project({ row, fields, store, bundledRegistrationsPath });
  const { appId, slug, entry, digest, document, icon, files } = projected;
  const app = readRegistryAppBySlug({ dbUrl, slug });
  if (app?.id !== appId || app.active_version_id !== row.predecessor_version_id) refuse("review_record_drift:predecessor_version_id");
  if (!["accepted", "staged"].includes(row.state)) refuse("submission_state");
  const pointer = captureLookPointer({ dbUrl, appId, label });
  const look = await renderLook({ dbUrl, row, entry, files });
  for (const blob of [icon, ...(look?.blobs ?? [])]) await store.put(renditionKey(appId, blob.sha256), blob.bytes);
  const authority = expression => registryQuery({ dbUrl, authority: true, expression });
  authority(`atum.app_origin_bind_app(${textLiteral(label)},${textLiteral(row.origin)},${uuidLiteral(appId)},${textLiteral(slug)})`);
  putDocument({ dbUrl, appId, label, document, digest });
  // 0651 permits source drafts only for first activation. Use the submission UUID
  // for a stable draft on retry and a distinct planned successor UUID.
  const draft = row.predecessor_version_id ? null : stageDraft({ dbUrl, label, appId, draft: {
    id: draftId ?? row.id, version: version ?? `${slug}-${row.bundle_id.slice(0, 12)}-draft`,
    config_digest: row.bundle_id, runtime_base_url: row.origin, manifest_digest: digest,
  } });
  authority(`atum.app_submission_mark(${textLiteral(label)},${uuidLiteral(row.id)},'staged')`);
  return { submission_id: row.id, app_id: appId, slug, manifest_digest: digest, source_draft: draft,
    registration: entry, declarations: projectVersionDeclarations(row.submission), look_pointer: pointer,
    icon: { sha256: icon.sha256, key: renditionKey(appId, icon.sha256) }, look: look?.target ?? null,
    published: false, checklist: botChecklist(dbUrl, appId, !!entry.connection) };
}

// Fetch the bytes from the run itself. A caller-provided evidence file or URL
// would allow a genuine run id to vouch for unrelated input.
function githubApi(path, binary = false) {
  const result = execFileSync("gh", ["api", `repos/atum-platform/atum-platform${path}`], { maxBuffer: 4 * 1024 * 1024 });
  return binary ? result : JSON.parse(result);
}

export function githubEvidence(runId, api = githubApi) {
  if (!/^[1-9][0-9]*$/u.test(runId)) refuse("invalid_run");
  const run = api(`/actions/runs/${runId}`);
  const branch = api("").default_branch;
  if (String(run.id) !== runId || run.path !== workflow || run.event !== "workflow_dispatch" ||
      run.status !== "completed" || run.conclusion !== "success" || run.head_branch !== branch ||
      run.head_repository?.full_name !== "atum-platform/atum-platform" || !/^[a-f0-9]{40}$/u.test(run.head_sha)) refuse("attestation_run");
  const comparison = api(`/compare/${run.head_sha}...${encodeURIComponent(branch)}?per_page=1`);
  if (!["ahead", "identical"].includes(comparison.status)) refuse("attestation_commit");
  const artifacts = api(`/actions/runs/${runId}/artifacts?name=${artifactName}`).artifacts;
  const [artifact] = artifacts;
  if (artifacts.length !== 1 || artifact.name !== artifactName || artifact.expired ||
      String(artifact.workflow_run?.id) !== runId || artifact.workflow_run.head_sha !== run.head_sha ||
      !Number.isSafeInteger(artifact.id)) refuse("attestation_artifact");
  const zip = api(`/actions/artifacts/${artifact.id}/zip`, true);
  if (artifact.digest !== `sha256:${hash(zip)}`) refuse("attestation_artifact_digest");
  const bytes = execFileSync("python3", ["-c", `import io,sys,zipfile
z=zipfile.ZipFile(io.BytesIO(sys.stdin.buffer.read()))
if z.namelist()!=['evidence.json'] or z.infolist()[0].file_size>300000: raise ValueError('artifact contents')
sys.stdout.buffer.write(z.read('evidence.json'))`], { input: zip });
  const { record, evidence_digest } = JSON.parse(bytes);
  if (hash(JSON.stringify(record)) !== evidence_digest) refuse("attestation_digest");
  return { record, commit: run.head_sha, runId };
}

function binding(row, manifest) {
  return { manifest, origin: row.origin, declarations: hash(canonicalJson(manifest.files)), linking: !!row.submission.endpoints.lifecycle_path };
}

export async function ingestEvidence({ dbUrl, row, runId, api, store, label }) {
  const { manifest } = await vettedBundle(row, store);
  const verified = githubEvidence(runId, api);
  validateEvidence(verified.record, { ...binding(row, manifest), ...verified });
  const text = JSON.stringify(verified.record);
  const digest = hash(text);
  // Retain the independently checked GitHub identifiers alongside the immutable
  // bytes so sign can compare them even after artifact expiry.
  const provenance = `github-actions:${verified.runId}:${verified.commit}${label ? " " + label : ""}`;
  if (provenance.length > 200) refuse("attestation_label_too_long");
  const evidence = registryQuery({ dbUrl, authority: true, expression:
    `atum.app_attestation_evidence_put(${textLiteral(provenance)},${uuidLiteral(row.app_id)},${textLiteral(text)},'${digest}')` });
  return { evidence, evidence_digest: digest, evidence_record: `registry-evidence:${digest}`, config_digest: row.bundle_id };
}

export async function domainRecheck(record, fetchProof = fetchDomainProofDigest) {
  const { digest } = await fetchProof(record.normalized_origin, record.submission_id);
  if (!digest || digest !== record.domain_proof.token_digest) refuse("domain_recheck_failed");
  return { checked_at: new Date().toISOString(), outcome: "passed" };
}

export async function withApplyRecheck(registry, fetchProof) {
  if (!registry?.reviewRecord) return registry;
  const apply = await domainRecheck(JSON.parse(registry.reviewRecord), fetchProof);
  return { ...registry, rechecks: { sign: registry.signRecheck, apply } };
}

export async function reviewSubmission({ row, fields, store, dbUrl, plan, signer, bundledRegistrationsPath, fetchProof }) {
  if ([row.reviewed_by, row.reviewed_by.replace(/^admin:/u, ""), row.review_operator_label].includes(signer)) refuse("signer_is_reviewer");
  const { manifest, icon, digest, entry, operator, files } = await project({ row, fields, store, bundledRegistrationsPath });
  const version = plan.expected.version;
  const declared = projectVersionDeclarations(row.submission);
  const expected = plan.expected;
  const active = readRegistryAppBySlug({ dbUrl, slug: plan.app.slug });
  if (active?.id !== row.app_id || active.active_version_id !== (row.state === "live" ? plan.successor.version_id : row.predecessor_version_id)) {
    refuse("review_record_drift:predecessor_version_id");
  }
  if ((plan.kind === "first" && (plan.source_draft?.config_digest !== row.bundle_id || plan.transport !== "bot_api"))
      || entry.appId !== row.app_id || plan.app.id !== row.app_id || entry.specialist.id !== plan.app.slug ||
      digest !== plan.successor.manifest_digest || version.config_digest !== row.bundle_id ||
      version.runtime_base_url !== row.origin || (plan.outgoing?.version_id ?? null) !== row.predecessor_version_id ||
      canonicalJson(expected.return_uris) !== canonicalJson(declared.return_uris) ||
      (expected.lifecycle?.delivery_url ?? null) !== declared.lifecycle_delivery_url ||
      (expected.launch?.path ?? null) !== (declared.launch?.path ?? null) ||
      (expected.launch?.audience ?? null) !== (declared.launch?.audience ?? null) ||
      canonicalJson(expected.network_origins) !== canonicalJson(declared.network_origins)) refuse("submission_plan_mismatch");
  const look = await renderLook({ dbUrl, row, entry, files });
  for (const blob of [icon, ...(look?.blobs ?? [])]) {
    const bytes = await store.get(renditionKey(entry.appId, blob.sha256));
    if (!bytes || hash(bytes) !== blob.sha256) refuse("quarantine_object_missing");
  }
  const ref = planEvidenceReference(plan);
  if (ref.record !== `registry-evidence:${ref.digest}` || ref.digest !== version.conformance_evidence_digest) refuse("attestation_reference");
  const retained = registryQuery({ dbUrl, authority: true, readOnly: true,
    expression: `atum.app_attestation_evidence_get(${textLiteral(ref.digest)})` });
  if (retained?.app_id !== row.app_id || hash(retained.record) !== ref.digest) refuse("attestation_reference");
  const evidence = JSON.parse(retained.record);
  const run = /^github-actions:([1-9][0-9]*):([a-f0-9]{40})(?: |$)/u.exec(retained.operator_label);
  if (!run) refuse("attestation_provenance_missing");
  validateEvidence(evidence, { ...binding(row, manifest), commit: run[2], runId: run[1] });
  const { deployed_revision, target_origin, protocol_tree_sha256, run_id } = evidence;
  const review = buildAppReviewRecord({
    ...row, submission_id: row.id, normalized_origin: row.origin,
    operator_fields_sha256: hash(canonicalJson(operator)),
    grants: { capabilities: entry.specialist.protocolCapabilities, memory_categories: entry.specialist.sharedMemoryCategories,
      tier: plan.grants?.verification_tier ?? plan.observed.app.verification_tier,
      roster: plan.grants?.roster?.state ?? canonicalJson(plan.observed.bot.roster), open: plan.open ?? null },
    attestation: { evidence_digest: ref.digest, deployed_revision, target_origin, protocol_tree_sha256, run_id },
    domain_proof: { token_digest: row.challenge.token_digest, proven_at: row.challenge.proven_at },
  });
  if (row.review_record && row.review_record.record !== review.text) refuse("review_record_drift:stored_record");
  return { ...review, icon: Buffer.from(icon.bytes), sign: await domainRecheck(review.record, fetchProof), look: look?.target ?? null };
}

export async function confirmReview(review, prefix) {
  process.stderr.write(`${review.text}\nreview_digest=${review.reviewDigest}\n`);
  if (prefix == null && process.stdin.isTTY) {
    const rl = createInterface({ input: process.stdin, output: process.stderr });
    try { prefix = await rl.question("Type the first 12 hex characters of review_digest: "); }
    finally { rl.close(); }
  }
  if (prefix !== review.reviewDigest.slice(0, 12)) refuse("review_confirmation_required");
}

export async function submissionCommand({ command, flags, dbUrl, label, bundledRegistrationsPath, store = quarantine(), api }) {
  const row = submissionRow(dbUrl, flags.submission);
  const common = { dbUrl, row, store, label, bundledRegistrationsPath };
  if (command === "attest-bundle") return attestBundle({ ...common, out: flags.out });
  if (command === "attest-evidence") return ingestEvidence({ ...common, runId: flags["run-id"], api });
  if (!flags["operator-fields"]) refuse("operator_fields_required");
  return stageSubmission({ ...common, fields: read(flags["operator-fields"]), draftId: flags["draft-id"], version: flags.version });
}

export async function publishSubmissionLook({ dbUrl, store, upload, sidecar, label, entry }) {
  const { text, look: target } = sidecar.review_record;
  const row = submissionRow(dbUrl, JSON.parse(text).submission_id);
  const { files } = await vettedBundle(row, store);
  const look = await renderLook({ dbUrl, row, entry, files, target });
  if (!look || look.published.digest !== target.digest) refuse("look_digest_mismatch");
  const query = expression => registryQuery({ dbUrl, expression });
  const pack = uuidLiteral(target.packId);
  const version = Number(look.published.version);
  const prior = query(`select to_jsonb(v) from atum.look_pack_versions v where pack_id=${pack} and version=${version}`);
  if (prior && prior.digest !== target.digest) refuse("look_pointer_moved");
  if (prior?.state === "published") return target;
  const actor = textLiteral(label ?? JSON.parse(sidecar.statement).signer);
  if (!prior) {
    for (const blob of look.blobs) {
      const { sha256, mime, width, height, use, kind, canonicalSha256 } = blob;
      const bytes = await store.get(renditionKey(entry.appId, sha256));
      if (!bytes || hash(bytes) !== sha256) refuse("quarantine_object_missing");
      await upload({ bytes, sha256, mime });
      const asset = { sha256, mime, width, height, use, kind, canonical_sha256: canonicalSha256,
        bytes: bytes.length, publisher: { kind: "app", app_id: entry.appId } };
      query(`atum.look_asset_register(${actor},${jsonLiteral(asset)})`);
    }
    const array = values => `array[${[...new Set(values)].sort().map(textLiteral)}]::text[]`;
    const submitted = query(`atum.look_pack_submit(${actor},'app',${uuidLiteral(entry.appId)},${textLiteral(entry.specialist.id)},
      ${jsonLiteral(row.submission.look.submission)},${jsonLiteral(look.published)},${array(look.canonicalAssetDigests)},
      ${array(look.blobs.map(blob => blob.sha256))})`);
    if (submitted.state === "published") return target;
  }
  query(`atum.look_pack_review(${actor},${pack},${version},'approve')`);
  return target;
}

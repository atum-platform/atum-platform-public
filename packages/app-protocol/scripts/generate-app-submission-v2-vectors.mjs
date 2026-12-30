// Regenerates the `atum.app-submission/2` vectors from the built package:
//
//   pnpm --filter @atum-platform/app-protocol build
//   node packages/app-protocol/scripts/generate-app-submission-v2-vectors.mjs [--check]
//
// Writes vectors/app-submission-v2.json, vectors/app-intake-v1.json and their
// pins in vectors/manifest-submission-v2.json. `--check` writes nothing and
// exits 1 when a committed file differs. `vectors/manifest.json` is the `/1`
// set and is never touched here.
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import {
  APP_INTAKE_ERROR_STATUS,
  APP_INTAKE_ROUTES,
  APP_SUBMISSION_BUNDLE_V2_PROFILE,
  APP_SUBMISSION_V2_PROFILE,
  AppIntakeBeginRequestSchema,
  AppSubmissionBundleV2Schema,
  AppSubmissionV2Schema,
  appIntakeDomainProofPath,
  appSubmissionBundleV2ExpectedFiles,
  appSubmissionBundleV2Id,
  appSubmissionBundleV2ManifestText,
  appSubmissionV2Digest,
  appSubmissionV2FileText,
} from "../dist/esm/index.js";

const check = process.argv.includes("--check");
const vectorsDir = new URL("../vectors/", import.meta.url);
const sha = (value) => createHash("sha256").update(value).digest("hex");
// Stand-in file content: the vectors pin hashes and sizes, not real artwork.
const stand = (label) => {
  const bytes = Buffer.from(`atum.app-submission/2 vector file: ${label}\n`, "utf8");
  return { sha256: sha(bytes), bytes: bytes.byteLength };
};

const chatOnly = {
  profile: APP_SUBMISSION_V2_PROFILE,
  declared_origin: "https://lotus.atum-app.example",
  app_revision: "3f1c2d4e5a6b7c8d9e0f1a2b3c4d5e6f7a8b9c0d",
  identity: {
    requested_slug: "lotus",
    name: "Lotus",
    name_i18n: { vi: "Sen", en: "Lotus" },
    subtitle: { vi: "Bạn đồng hành thiền mỗi ngày", en: "A daily meditation companion" },
    description: null,
    accent: "#2F7D6B",
    icon: { file: "icon.png", ...stand("lotus icon.png") },
  },
  legal: {
    terms_url: "https://lotus.atum-app.example/terms",
    privacy_url: "https://lotus.atum-app.example/privacy",
  },
  endpoints: { authorize_path: null, lifecycle_path: null, launch_path: null, return_paths: [] },
  transport: "bot_api",
  surface: null,
  requests: { capabilities: ["response.streaming"], memory_categories: [] },
};

const groundSvg = { sha256: "2c10a23ef1c66844f145320e6e9746d67cf52d2c0ab471d73b2823441e1c4aed", bytes: 193 };
const accountLinking = {
  profile: APP_SUBMISSION_V2_PROFILE,
  declared_origin: "https://harbor.atum-app.example",
  app_revision: "9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b",
  identity: {
    requested_slug: "harbor",
    name: "Harbor",
    name_i18n: { vi: "Bến Cảng", en: "Harbor" },
    subtitle: { vi: "Thư viện và tài khoản của bạn", en: "Your library and account" },
    description: {
      vi: "Trò chuyện với Harbor và mở thư viện của bạn sau khi liên kết tài khoản.",
      en: "Chat with Harbor and open your library once your account is linked.",
    },
    accent: null,
    icon: { file: "icon.png", ...stand("harbor icon.png") },
  },
  legal: {
    terms_url: "https://harbor.atum-app.example/legal/terms",
    privacy_url: "https://harbor.atum-app.example/legal/privacy",
    support_url: "https://harbor.atum-app.example/support",
  },
  endpoints: {
    authorize_path: "/atum/connect",
    lifecycle_path: "/atum/lifecycle",
    launch_path: "/atum/launch",
    return_paths: ["/atum/callback"],
  },
  transport: "bot_api",
  surface: {
    panel_menu: [
      { id: "chat", label_vi: "Trò chuyện", label_en: "Chat", icon: "chat-circle", path: "/chat" },
      {
        id: "library", label_vi: "Thư viện", label_en: "Library", icon: "book-open-text", path: "/library",
        ios_route: { id: "library-reader", path: "/reader/library" },
      },
      { id: "account", label_vi: "Tài khoản", label_en: "Account", icon: "user-circle", path: "/account" },
      { id: "settings", label_vi: "Cài đặt", label_en: "Settings", icon: "gear", path: "/settings" },
    ],
    composer_actions: [
      {
        id: "library", label_vi: "Thư viện", label_en: "Library", icon: "book-open-text", path: "/library",
        ios_route: { id: "library-reader", path: "/reader/library" },
      },
    ],
    chat_chips: true,
    ios_non_commerce_route_ids: ["chat", "library-reader", "account", "settings"],
    starter_chips: [
      {
        id: "open_library", label: { vi: "Mở thư viện", en: "Open library" }, icon: "book-open-text",
        action: { kind: "route", route_id: "library-reader" },
      },
    ],
    manage: { account_route_id: "account", settings_route_id: "settings" },
  },
  requests: { capabilities: ["response.streaming", "panel.embed"], memory_categories: ["preference", "fact"] },
  look: {
    submission: {
      profile: "atum.look-pack/1",
      name: { en: "Harbor", vi: "Bến Cảng" },
      accent: { light: "#1D625D", dark: "#68D4C8" },
      chat: {
        background: {
          light: {
            tone: "light", base: "#F1F5F4",
            layers: [{ asset: { file: "ground.svg" }, fit: "tile", tile_px: 64, position: "center", opacity: 0.25 }],
          },
          dark: { tone: "dark", base: "#172421", layers: [] },
        },
        tokens: null,
      },
      start_card: null,
      regions: {},
    },
    assets: [{ file: "ground.svg", ...groundSvg }],
  },
};

function manifestFor(submission, { inputs, assets, generatedAt }) {
  const text = appSubmissionV2FileText(submission);
  const submissionFile = { sha256: sha(text), bytes: Buffer.byteLength(text) };
  const report = stand(`${submission.identity.requested_slug} conformance-report.json at ${generatedAt}`);
  const source = { path: "source.tar", ...stand(`${submission.identity.requested_slug} source.tar`) };
  const files = inputs.map(path => {
    const asset = assets.find(entry => path === `atum/look/${entry.file}`);
    return asset ? { path, sha256: asset.sha256, bytes: asset.bytes }
      : { path, ...stand(`${submission.identity.requested_slug} ${path}`) };
  })
    .sort((left, right) => (left.path < right.path ? -1 : 1));
  const assetEntries = assets.map(asset => ({ file: asset.file, path: `assets/${asset.file}`, sha256: asset.sha256, bytes: asset.bytes }))
    .sort((left, right) => (left.path < right.path ? -1 : 1));
  const identity = {
    submission_digest: appSubmissionV2Digest(submission),
    submission_sha256: submissionFile.sha256,
    app_revision: submission.app_revision,
    files,
    assets: assetEntries,
    source,
    protocol_installed_tree_sha256: sha("atum.app-submission/2 vector protocol tree"),
  };
  const bundleFiles = [
    { role: "submission", path: "submission.json", ...submissionFile },
    { role: "report", path: "conformance-report.json", ...report },
    ...files.map(file => ({ role: "input", ...file })),
    ...assetEntries.map(({ path, sha256, bytes }) => ({ role: "asset", path, sha256, bytes })),
    { role: "source", ...source },
  ].sort((left, right) => (left.path < right.path ? -1 : 1));
  return AppSubmissionBundleV2Schema.parse({
    profile: APP_SUBMISSION_BUNDLE_V2_PROFILE,
    bundle_id: appSubmissionBundleV2Id(identity),
    ...identity,
    bundle_files: bundleFiles,
    generated_at: generatedAt,
    devkit: { name: "@anka-ventures/expert-atum-devkit", version: "0.3.0" },
  });
}

const submissions = { chat_only: chatOnly, account_linking: accountLinking };
for (const value of Object.values(submissions)) AppSubmissionV2Schema.parse(value);

const bundles = {
  chat_only: manifestFor(chatOnly, {
    inputs: ["atum/app.json"],
    assets: [chatOnly.identity.icon],
    generatedAt: "2026-12-14T03:00:00.000Z",
  }),
  account_linking: manifestFor(accountLinking, {
    inputs: ["atum/app.json", "atum/surface.json", "atum/look/submission.json", "atum/look/ground.svg"],
    assets: [accountLinking.identity.icon, ...accountLinking.look.assets],
    generatedAt: "2026-12-14T03:05:00.000Z",
  }),
};

const set = (path, value) => ({ op: "set", path, value });
const remove = (path) => ({ op: "remove", path });
const format = "Each case applies `ops` in order to a deep copy of the named `base` value. `set` assigns `value` at `path` (creating the last key); `remove` deletes the key or array index at `path`.";

const submissionVectors = {
  version: "atum.app-submission-v2.vectors/1",
  profiles: { submission: APP_SUBMISSION_V2_PROFILE, bundle: APP_SUBMISSION_BUNDLE_V2_PROFILE },
  format,
  digest: "sha256 over the UTF-8 canonical JSON of the validated document: NFC strings, object keys in ascending code-unit order, no insignificant whitespace.",
  file_text: "submission.json and MANIFEST.json are UTF-8 canonical JSON followed by one LF. The file hashes and byte counts include that LF.",
  submissions: Object.fromEntries(Object.entries(submissions).map(([name, value]) => [name, {
    endpoint_profile: name,
    digest: appSubmissionV2Digest(value),
    value,
  }])),
  submission_cases: [
    { name: "support_url may be declared by a chat-only app", base: "chat_only", valid: true,
      ops: [set(["legal", "support_url"], "https://lotus.atum-app.example/support")] },
    { name: "subtitle may be null", base: "chat_only", valid: true, ops: [set(["identity", "subtitle"], null)] },
    { name: "a chat-only app may declare a launch path", base: "chat_only", valid: true,
      ops: [set(["endpoints", "launch_path"], "/atum/launch")] },
    { name: "an account-linking app may omit the launch path", base: "account_linking", valid: true,
      ops: [set(["endpoints", "launch_path"], null)] },
    { name: "an account-linking app may have no surface", base: "account_linking", valid: true,
      ops: [set(["surface"], null)] },
    { name: "up to four return paths", base: "account_linking", valid: true,
      ops: [set(["endpoints", "return_paths"], ["/atum/callback", "/atum/callback/ios", "/atum/callback/web", "/atum/done"])] },
    { name: "look is optional", base: "account_linking", valid: true, ops: [remove(["look"])] },
    { name: "accent accepts lower-case hex", base: "chat_only", valid: true, ops: [set(["identity", "accent"], "#2f7d6b")] },

    { name: "wrong profile", base: "chat_only", valid: false, ops: [set(["profile"], "atum.app-submission/1")] },
    { name: "declared_origin with a trailing slash", base: "chat_only", valid: false,
      ops: [set(["declared_origin"], "https://lotus.atum-app.example/")] },
    { name: "declared_origin over http", base: "chat_only", valid: false,
      ops: [set(["declared_origin"], "http://lotus.atum-app.example")] },
    { name: "declared_origin with an upper-case host", base: "chat_only", valid: false,
      ops: [set(["declared_origin"], "https://Lotus.atum-app.example")] },
    { name: "app_revision shorter than 40 characters", base: "chat_only", valid: false,
      ops: [set(["app_revision"], "3f1c2d4")] },
    { name: "app_revision in upper case", base: "chat_only", valid: false,
      ops: [set(["app_revision"], "3F1C2D4E5A6B7C8D9E0F1A2B3C4D5E6F7A8B9C0D")] },
    { name: "hyphenated requested_slug", base: "chat_only", valid: false,
      ops: [set(["identity", "requested_slug"], "lotus-app")] },
    { name: "requested_slug with an underscore", base: "chat_only", valid: false,
      ops: [set(["identity", "requested_slug"], "lotus_app")] },
    { name: "one-character requested_slug", base: "chat_only", valid: false, ops: [set(["identity", "requested_slug"], "l")] },
    { name: "requested_slug starting with a digit", base: "chat_only", valid: false,
      ops: [set(["identity", "requested_slug"], "1lotus")] },
    { name: "name supplied only as a locale map", base: "chat_only", valid: false,
      ops: [set(["identity", "name"], { vi: "Sen", en: "Lotus" })] },
    { name: "name missing", base: "chat_only", valid: false, ops: [remove(["identity", "name"])] },
    { name: "blank name", base: "chat_only", valid: false, ops: [set(["identity", "name"], "   ")] },
    { name: "name with surrounding whitespace", base: "chat_only", valid: false, ops: [set(["identity", "name"], " Lotus")] },
    { name: "name longer than 120 characters", base: "chat_only", valid: false,
      ops: [set(["identity", "name"], "L".repeat(121))] },
    { name: "name_i18n supplied as a scalar", base: "chat_only", valid: false, ops: [set(["identity", "name_i18n"], "Lotus")] },
    { name: "name_i18n with one language", base: "chat_only", valid: false,
      ops: [set(["identity", "name_i18n"], { en: "Lotus" })] },
    { name: "name_i18n with a third language", base: "chat_only", valid: false,
      ops: [set(["identity", "name_i18n"], { vi: "Sen", en: "Lotus", fr: "Lotus" })] },
    { name: "subtitle with one language", base: "chat_only", valid: false,
      ops: [set(["identity", "subtitle"], { en: "A daily meditation companion" })] },
    { name: "subtitle supplied as a scalar", base: "chat_only", valid: false,
      ops: [set(["identity", "subtitle"], "A daily meditation companion")] },
    { name: "subtitle key missing", base: "chat_only", valid: false, ops: [remove(["identity", "subtitle"])] },
    { name: "description with one language", base: "account_linking", valid: false,
      ops: [set(["identity", "description"], { vi: "Trò chuyện với Harbor." })] },
    { name: "accent that is not #RRGGBB", base: "chat_only", valid: false, ops: [set(["identity", "accent"], "#2F7")] },
    { name: "icon without a hash", base: "chat_only", valid: false, ops: [remove(["identity", "icon", "sha256"])] },
    { name: "icon file with a path separator", base: "chat_only", valid: false,
      ops: [set(["identity", "icon", "file"], "assets/icon.png")] },
    { name: "icon with an extra key", base: "chat_only", valid: false,
      ops: [set(["identity", "icon", "url"], "https://lotus.atum-app.example/icon.png")] },
    { name: "terms_url missing", base: "chat_only", valid: false, ops: [remove(["legal", "terms_url"])] },
    { name: "privacy_url over http", base: "chat_only", valid: false,
      ops: [set(["legal", "privacy_url"], "http://lotus.atum-app.example/privacy")] },
    { name: "support_url with a query", base: "chat_only", valid: false,
      ops: [set(["legal", "support_url"], "https://lotus.atum-app.example/support?from=atum")] },
    { name: "hybrid endpoints: authorize without lifecycle", base: "account_linking", valid: false,
      ops: [set(["endpoints", "lifecycle_path"], null)] },
    { name: "hybrid endpoints: authorize and lifecycle without a return path", base: "account_linking", valid: false,
      ops: [set(["endpoints", "return_paths"], [])] },
    { name: "hybrid endpoints: lifecycle without authorize", base: "account_linking", valid: false,
      ops: [set(["endpoints", "authorize_path"], null)] },
    { name: "hybrid endpoints: chat-only with a lifecycle path", base: "chat_only", valid: false,
      ops: [set(["endpoints", "lifecycle_path"], "/atum/lifecycle")] },
    { name: "hybrid endpoints: chat-only with a return path", base: "chat_only", valid: false,
      ops: [set(["endpoints", "return_paths"], ["/atum/callback"])] },
    { name: "endpoint key missing", base: "chat_only", valid: false, ops: [remove(["endpoints", "launch_path"])] },
    { name: "five return paths", base: "account_linking", valid: false,
      ops: [set(["endpoints", "return_paths"], ["/a", "/b", "/c", "/d", "/e"])] },
    { name: "duplicate return paths", base: "account_linking", valid: false,
      ops: [set(["endpoints", "return_paths"], ["/atum/callback", "/atum/callback"])] },
    { name: "endpoint path traversal", base: "account_linking", valid: false,
      ops: [set(["endpoints", "authorize_path"], "/atum/../admin")] },
    { name: "endpoint path with a single-dot segment", base: "account_linking", valid: false,
      ops: [set(["endpoints", "lifecycle_path"], "/atum/./lifecycle")] },
    { name: "endpoint path that switches host", base: "account_linking", valid: false,
      ops: [set(["endpoints", "authorize_path"], "//evil.example/atum/connect")] },
    { name: "endpoint supplied as an absolute URL", base: "account_linking", valid: false,
      ops: [set(["endpoints", "authorize_path"], "https://harbor.atum-app.example/atum/connect")] },
    { name: "endpoint path with a query", base: "account_linking", valid: false,
      ops: [set(["endpoints", "return_paths"], ["/atum/callback?next=1"])] },
    ...["/@host", "/launch#fragment", "/a\\b", "//harbor.atum-app.example/path", "/%2e%2e/admin"].map(path => ({
      name: `invalid launch path ${path}`, base: "account_linking", valid: false, ops: [set(["endpoints", "launch_path"], path)],
    })),
    { name: "authorize only without return paths", base: "chat_only", valid: false,
      ops: [set(["endpoints", "authorize_path"], "/authorize")] },
    { name: "endpoint path without a leading slash", base: "account_linking", valid: false,
      ops: [set(["endpoints", "launch_path"], "atum/launch")] },
    { name: "endpoint path longer than 255 characters", base: "account_linking", valid: false,
      ops: [set(["endpoints", "launch_path"], `/${"a".repeat(255)}`)] },
    { name: "transport other than bot_api", base: "chat_only", valid: false, ops: [set(["transport"], "legacy_turn")] },
    { name: "surface key missing", base: "chat_only", valid: false, ops: [remove(["surface"])] },
    { name: "malformed surface URL is a validation failure", base: "account_linking", valid: false,
      ops: [set(["surface", "panel_menu", 0, "path"], "//")] },
    { name: "malformed look URL is a validation failure", base: "account_linking", valid: false,
      ops: [set(["look", "submission", "chat", "background", "light", "layers", 0, "asset"], { url: "bad" })] },
    { name: "surface carrying web_origin", base: "account_linking", valid: false,
      ops: [set(["surface", "web_origin"], "https://harbor.atum-app.example")] },
    { name: "surface glyph outside the shared vocabulary", base: "account_linking", valid: false,
      ops: [set(["surface", "panel_menu", 0, "icon"], "not-a-real-glyph")] },
    { name: "capability that is not a namespaced identifier", base: "chat_only", valid: false,
      ops: [set(["requests", "capabilities"], ["streaming"])] },
    { name: "duplicate capability", base: "chat_only", valid: false,
      ops: [set(["requests", "capabilities"], ["response.streaming", "response.streaming"])] },
    { name: "unknown memory category", base: "chat_only", valid: false,
      ops: [set(["requests", "memory_categories"], ["finances"])] },
    { name: "requests carrying a grant", base: "chat_only", valid: false,
      ops: [set(["requests", "granted"], ["response.streaming"])] },
    { name: "look asset sharing the icon's file name with other bytes", base: "account_linking", valid: false,
      ops: [set(["identity", "icon", "file"], "ground.svg")] },
    ...[
      ["app_id", "00000000-0000-4000-8000-000000000099"],
      ["appId", "00000000-0000-4000-8000-000000000099"],
      ["version_id", "11111111-1111-4111-8111-111111111111"],
      ["app_version_id", "11111111-1111-4111-8111-111111111111"],
      ["digest", "a".repeat(64)],
      ["manifest_digest", "a".repeat(64)],
      ["tier", "official"],
      ["verification_tier", "verified"],
      ["roster", { default: true }],
      ["roster_default", true],
      ["grants", { capabilities: ["response.streaming"] }],
      ["history", null],
      ["intake_profile", "atum.intake/1"],
      ["ordinaryProfile", "atum.turn/1"],
      ["ordinary_profile", "atum.turn/1"],
      ["specialist", { id: "lotus" }],
      ["presentation", { roster_default: true }],
      ["connection", null],
      ["web_origin", "https://lotus.atum-app.example"],
      ["state", "accepted"],
      ["reviewed_by", "operator"],
    ].map(([key, value]) => ({ name: `platform-owned key ${key}`, base: "chat_only", valid: false, ops: [set([key], value)] })),
    { name: "platform-owned key inside identity", base: "chat_only", valid: false,
      ops: [set(["identity", "slug"], "lotus")] },
  ],
  bundles: Object.fromEntries(Object.entries(bundles).map(([name, value]) => {
    const text = appSubmissionBundleV2ManifestText(value);
    return [name, {
      submission: name,
      bundle_id: value.bundle_id,
      manifest_text: text,
      manifest_sha256: sha(Buffer.from(text, "utf8")),
      expected_files: appSubmissionBundleV2ExpectedFiles(value),
      value,
    }];
  })),
  bundle_format: "`recompute_bundle_id: true` means: after the ops, replace `bundle_id` with the recomputed identity, so the case is not decided merely by the identity having changed. `same_bundle_id: true` means the recomputed identity equals the base bundle's.",
  bundle_cases: [
    { name: "a later generated_at keeps the identity", base: "account_linking", valid: true, same_bundle_id: true,
      ops: [set(["generated_at"], "2026-12-15T09:30:00.000Z")] },
    { name: "another devkit version keeps the identity", base: "account_linking", valid: true, same_bundle_id: true,
      ops: [set(["devkit", "version"], "0.3.1")] },
    { name: "another report hash keeps the identity", base: "chat_only", valid: true, same_bundle_id: true,
      ops: [set(["bundle_files", 2, "sha256"], "c".repeat(64))] },

    { name: "wrong profile", base: "chat_only", valid: false, ops: [set(["profile"], "atum.app-submission-bundle/1")] },
    { name: "claimed bundle_id that is not the recomputed identity", base: "chat_only", valid: false,
      ops: [set(["bundle_id"], "0".repeat(64))] },
    { name: "changed source hash under the old bundle_id", base: "chat_only", valid: false,
      ops: [set(["source", "sha256"], "d".repeat(64)), set(["bundle_files", 3, "sha256"], "d".repeat(64))] },
    { name: "source archive under another name", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [set(["source", "path"], "source.tar.gz")] },
    { name: "source archive over 4 MiB", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [set(["source", "bytes"], 4 * 1024 * 1024 + 1), set(["bundle_files", 3, "bytes"], 4 * 1024 * 1024 + 1)] },
    { name: "bundle over 8 MiB in total", base: "account_linking", valid: false, recompute_bundle_id: true,
      ops: [
        set(["source", "bytes"], 4 * 1024 * 1024), set(["bundle_files", 7, "bytes"], 4 * 1024 * 1024),
        set(["assets", 1, "bytes"], 4 * 1024 * 1024), set(["bundle_files", 1, "bytes"], 4 * 1024 * 1024),
        set(["files", 0, "bytes"], 1024), set(["bundle_files", 2, "bytes"], 1024),
      ] },
    { name: "manifest itself takes the bundle over budget", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 2, "bytes"], 8 * 1024 * 1024 - 1500)] },
    { name: "no checked inputs", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [set(["files"], []), remove(["bundle_files", 1])] },
    { name: "one storage hash with incompatible lengths", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 2, "sha256"], bundles.chat_only.source.sha256)] },
    { name: "input file also required as a directory", base: "account_linking", valid: false, recompute_bundle_id: true,
      ops: [set(["files", 0, "path"], "atum/Look"), set(["bundle_files", 2, "path"], "atum/Look")] },
    { name: "look input differs from the copied asset", base: "account_linking", valid: false, recompute_bundle_id: true,
      ops: [set(["files", 1, "sha256"], "4".repeat(64)), set(["bundle_files", 3, "sha256"], "4".repeat(64))] },
    { name: "bundle_files omits the conformance report", base: "chat_only", valid: false, ops: [remove(["bundle_files", 2])] },
    { name: "bundle_files omits the source archive", base: "chat_only", valid: false, ops: [remove(["bundle_files", 3])] },
    { name: "bundle_files omits an input file", base: "account_linking", valid: false, ops: [remove(["bundle_files", 2])] },
    { name: "bundle_files names a file twice", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 5], { role: "source", path: "source.tar", sha256: "e".repeat(64), bytes: 10 })] },
    { name: "bundle_files lists an undeclared file", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 5], { role: "input", path: "zz/extra.json", sha256: "e".repeat(64), bytes: 10 })] },
    { name: "bundle_files lists the manifest inside itself", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 0], { role: "manifest", path: "MANIFEST.json", sha256: "e".repeat(64), bytes: 10 })] },
    { name: "bundle_files out of path order", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 0], bundles.chat_only.bundle_files[1]), set(["bundle_files", 1], bundles.chat_only.bundle_files[0])] },
    { name: "bundle_files disagrees with an input file hash", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 1, "sha256"], "f".repeat(64))] },
    { name: "bundle_files disagrees with submission_sha256", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 4, "sha256"], "f".repeat(64))] },
    { name: "bundle_files gives an asset the wrong role", base: "chat_only", valid: false,
      ops: [set(["bundle_files", 0, "role"], "input")] },
    { name: "input file outside atum/", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [set(["files", 0, "path"], "src/app.json"), set(["bundle_files", 1, "path"], "src/app.json")] },
    { name: "input path traversal", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [set(["files", 0, "path"], "atum/../secrets.json")] },
    { name: "absolute input path", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [set(["files", 0, "path"], "/atum/app.json")] },
    { name: "asset path that is not assets/<file>", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [set(["assets", 0, "path"], "art/icon.png"), set(["bundle_files", 0, "path"], "art/icon.png")] },
    { name: "no asset at all", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [set(["assets"], []), remove(["bundle_files", 0])] },
    { name: "files out of path order", base: "account_linking", valid: false, recompute_bundle_id: true,
      ops: [
        set(["files", 0], bundles.account_linking.files[3]), set(["files", 3], bundles.account_linking.files[0]),
      ] },
    { name: "assets out of path order", base: "account_linking", valid: false, recompute_bundle_id: true,
      ops: [set(["assets"], [...bundles.account_linking.assets].reverse())] },
    { name: "paths that collide when case is ignored", base: "chat_only", valid: false, recompute_bundle_id: true,
      ops: [
        set(["files"], [
          { path: "atum/App.json", sha256: "a".repeat(64), bytes: 10 },
          { path: "atum/app.json", sha256: "b".repeat(64), bytes: 10 },
        ]),
        set(["bundle_files", 1], { role: "input", path: "atum/App.json", sha256: "a".repeat(64), bytes: 10 }),
        set(["bundle_files", 2], { role: "input", path: "atum/app.json", sha256: "b".repeat(64), bytes: 10 }),
        set(["bundle_files", 3], bundles.chat_only.bundle_files[2]),
        set(["bundle_files", 4], bundles.chat_only.bundle_files[3]),
        set(["bundle_files", 5], bundles.chat_only.bundle_files[4]),
      ] },
    { name: "generated_at without milliseconds", base: "chat_only", valid: false,
      ops: [set(["generated_at"], "2026-12-14T03:00:00Z")] },
    { name: "report hash promoted to a top-level key", base: "chat_only", valid: false,
      ops: [set(["report_sha256"], "c".repeat(64))] },
    { name: "app_revision as the /1 object", base: "chat_only", valid: false,
      ops: [set(["app_revision"], { commit: "3f1c2d4e5a6b7c8d9e0f1a2b3c4d5e6f7a8b9c0d", clean: true })] },
  ],
};

// ---------------------------------------------------------------------------
// Intake wire
// ---------------------------------------------------------------------------

const ID = "5d0c1f0e-7a3b-4c2d-9e1f-0a1b2c3d4e5f";
const PRIOR_SUBMISSION = "2b9d6c1a-4e5f-4a7b-8c9d-0e1f2a3b4c5d";
const PRIOR_VERSION = "7c1e2d3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f";

function statusFor(name, overrides = {}, fileStates = {}) {
  const bundle = bundles[name];
  const submission = submissions[name];
  const text = appSubmissionBundleV2ManifestText(bundle);
  return {
    id: ID,
    state: "uploading",
    origin: submission.declared_origin,
    requested_slug: submission.identity.requested_slug,
    app_revision: submission.app_revision,
    submission_digest: bundle.submission_digest,
    bundle_id: bundle.bundle_id,
    manifest_sha256: sha(Buffer.from(text, "utf8")),
    predecessor_version_id: null,
    supersedes_submission_id: null,
    files: appSubmissionBundleV2ExpectedFiles(bundle).map(file => ({
      ...file,
      storage_state: fileStates[file.path] ?? fileStates["*"] ?? "expected",
    })),
    domain_proof: null,
    decision: null,
    problems: [],
    withdrawal_requested_at: null,
    begun_at: "2026-12-14T03:10:00.000Z",
    received_at: null,
    state_changed_at: "2026-12-14T03:10:00.000Z",
    ...overrides,
  };
}

const proofPath = appIntakeDomainProofPath(ID);
const received = { "*": "stored" };
const uploading = statusFor("chat_only");
const partly = statusFor("chat_only", {}, { "*": "stored", "source.tar": "expected", "assets/icon.png": "missing" });
const iconStored = statusFor("chat_only", {}, { "*": "stored", "source.tar": "expected" });
const receivedStatus = statusFor("chat_only", {
  state: "received", received_at: "2026-12-14T03:12:00.000Z", state_changed_at: "2026-12-14T03:12:00.000Z",
}, received);
const awaitingStatus = statusFor("chat_only", {
  state: "awaiting_domain_proof", received_at: "2026-12-14T03:12:00.000Z", state_changed_at: "2026-12-14T03:13:00.000Z",
  domain_proof: { path: proofPath, expires_at: "2026-12-14T03:43:00.000Z", attempts_remaining: 10, proven_at: null },
}, received);
const pendingStatus = statusFor("chat_only", {
  state: "pending_review", received_at: "2026-12-14T03:12:00.000Z", state_changed_at: "2026-12-14T03:20:00.000Z",
  domain_proof: { path: proofPath, expires_at: null, attempts_remaining: 9, proven_at: "2026-12-14T03:20:00.000Z" },
}, received);
const acceptedStatus = { ...pendingStatus, state: "accepted", state_changed_at: "2026-12-14T05:00:00.000Z",
  decision: { decision: "accept", reason: null, decided_at: "2026-12-14T05:00:00.000Z" } };
const changesStatus = { ...pendingStatus, state: "changes_requested", state_changed_at: "2026-12-14T05:00:00.000Z",
  decision: { decision: "request_changes", reason: "local_conformance_unsupported", decided_at: "2026-12-14T05:00:00.000Z" } };
const rejectedStatus = { ...pendingStatus, state: "rejected", state_changed_at: "2026-12-14T05:00:00.000Z",
  decision: { decision: "reject", reason: "storage_fault", decided_at: "2026-12-14T05:00:00.000Z" } };
const withdrawnStatus = { ...pendingStatus, state: "withdrawn", state_changed_at: "2026-12-14T04:00:00.000Z" };
const liveWithdrawalStatus = { ...acceptedStatus, state: "live", state_changed_at: "2026-12-14T08:00:00.000Z",
  withdrawal_requested_at: "2026-12-15T01:00:00.000Z" };
const updateStatus = statusFor("account_linking", {
  predecessor_version_id: PRIOR_VERSION, supersedes_submission_id: PRIOR_SUBMISSION,
});

const beginChatOnly = { submission: chatOnly, manifest: bundles.chat_only };
const beginUpdate = {
  submission: accountLinking, manifest: bundles.account_linking,
  predecessor_version_id: PRIOR_VERSION, supersedes_submission_id: PRIOR_SUBMISSION,
};
AppIntakeBeginRequestSchema.parse(beginChatOnly);
AppIntakeBeginRequestSchema.parse(beginUpdate);

const iconFile = bundles.chat_only.bundle_files[0];
const wrongSubmissionHash = { ...bundles.chat_only, submission_sha256: "f".repeat(64) };
const liveStatus = { ...liveWithdrawalStatus, withdrawal_requested_at: null };
const intakeVectors = {
  version: "atum.app-intake.vectors/1",
  format,
  authentication: "Developer routes take `Authorization: Bearer <developer token>`. Every response is `Cache-Control: no-store`. The server derives the developer from the token; no body names one.",
  routes: APP_INTAKE_ROUTES,
  error_status: APP_INTAKE_ERROR_STATUS,
  domain_proof: {
    path_prefix: "/.well-known/atum-app-verification/",
    rule: "The developer serves the challenge token as the exact response body of `<declared_origin><path>`: status 200, at most 256 bytes, no redirect.",
  },
  begin: {
    requests: {
      first_submission: beginChatOnly,
      update: beginUpdate,
    },
    request_cases: [
      { name: "both ids may be null", base: "first_submission", valid: true,
        ops: [set(["predecessor_version_id"], null), set(["supersedes_submission_id"], null)] },
      { name: "an update may keep its predecessor version and name only the superseded submission", base: "update", valid: true,
        ops: [remove(["predecessor_version_id"])] },

      { name: "submission missing", base: "first_submission", valid: false, ops: [remove(["submission"])] },
      { name: "malformed nested slug returns validation issues", base: "first_submission", valid: false,
        ops: [set(["submission", "identity", "requested_slug"], "a-b")] },
      { name: "invalid endpoint returns validation issues", base: "update", valid: false,
        ops: [set(["submission", "endpoints", "launch_path"], "/a/../b")] },
      { name: "self-consistent manifest for unrelated submission bytes", base: "first_submission", valid: false,
        ops: [set(["manifest", "submission_sha256"], wrongSubmissionHash.submission_sha256),
          set(["manifest", "bundle_files", 4, "sha256"], wrongSubmissionHash.submission_sha256),
          set(["manifest", "bundle_id"], appSubmissionBundleV2Id(wrongSubmissionHash))] },
      { name: "wrong submission byte count", base: "first_submission", valid: false,
        ops: [set(["manifest", "bundle_files", 4, "bytes"], 1)] },
      { name: "manifest missing", base: "first_submission", valid: false, ops: [remove(["manifest"])] },
      { name: "manifest sent as text", base: "first_submission", valid: false,
        ops: [set(["manifest"], appSubmissionBundleV2ManifestText(bundles.chat_only))] },
      { name: "unknown envelope key", base: "first_submission", valid: false, ops: [set(["developer"], "someone-else")] },
      { name: "claimed bundle_id beside the manifest", base: "first_submission", valid: false,
        ops: [set(["bundle_id"], bundles.chat_only.bundle_id)] },
      { name: "predecessor_version_id that is not a UUID", base: "update", valid: false,
        ops: [set(["predecessor_version_id"], "v1")] },
      { name: "supersedes_submission_id that is not a UUID", base: "update", valid: false,
        ops: [set(["supersedes_submission_id"], "latest")] },
      { name: "manifest of another submission", base: "first_submission", valid: false,
        ops: [set(["manifest"], bundles.account_linking)] },
      { name: "manifest for another app_revision", base: "first_submission", valid: false,
        ops: [set(["submission", "app_revision"], "0000000000000000000000000000000000000000")] },
      { name: "submission edited after the manifest was written", base: "first_submission", valid: false,
        ops: [set(["submission", "identity", "name"], "Lotus Pro")] },
      { name: "icon hash that the manifest does not carry", base: "first_submission", valid: false,
        ops: [set(["submission", "identity", "icon", "sha256"], "9".repeat(64))] },
      { name: "manifest with a claimed bundle_id", base: "first_submission", valid: false,
        ops: [set(["manifest", "bundle_id"], "0".repeat(64))] },
      { name: "manifest that omits a required file", base: "first_submission", valid: false,
        ops: [remove(["manifest", "bundle_files", 3])] },
      { name: "/1 submission in the envelope", base: "first_submission", valid: false,
        ops: [set(["submission", "profile"], "atum.app-submission/1")] },
    ],
    responses: [
      { name: "first begin", status: 201, body: { submission: uploading } },
      { name: "retry of the same bundle returns the open submission", status: 200, body: { submission: partly } },
      { name: "update of an accepted origin", status: 201, body: { submission: updateStatus } },
    ],
  },
  file: {
    request: "The body is the file's raw bytes. `{sha256}` is the hash of an expected file; the server recomputes hash and size while streaming.",
    responses: [
      { name: "icon stored", status: 200,
        body: { stored: { sha256: iconFile.sha256, bytes: iconFile.bytes, paths: [iconFile.path] }, submission: iconStored } },
    ],
  },
  complete: {
    requests: [{ name: "empty object", valid: true, body: {} }, { name: "any key", valid: false, body: { force: true } }],
    responses: [{ name: "every file stored", status: 200, body: { submission: receivedStatus } }],
  },
  status: {
    responses: [
      { name: "uploading with files still expected or missing", status: 200, body: { submission: partly } },
      { name: "awaiting domain proof", status: 200, body: { submission: awaitingStatus } },
      { name: "pending review", status: 200, body: { submission: pendingStatus } },
      { name: "accepted", status: 200, body: { submission: acceptedStatus } },
      { name: "staged", status: 200, body: { submission: { ...acceptedStatus, state: "staged" } } },
      { name: "live", status: 200, body: { submission: liveStatus } },
      { name: "rolled back", status: 200, body: { submission: { ...liveStatus, state: "rolled_back" } } },
      { name: "superseded", status: 200, body: { submission: { ...acceptedStatus, state: "superseded" } } },
      { name: "expired upload", status: 200, body: { submission: { ...partly, state: "expired", state_changed_at: "2026-12-15T03:11:00.000Z" } } },
      { name: "changes requested", status: 200, body: { submission: changesStatus } },
      { name: "closed for a storage fault", status: 200, body: { submission: rejectedStatus } },
      { name: "withdrawal requested after live", status: 200, body: { submission: liveWithdrawalStatus } },
    ],
  },
  list: {
    responses: [
      { name: "no submissions", status: 200, body: { submissions: [] } },
      { name: "two submissions", status: 200, body: { submissions: [pendingStatus, { ...updateStatus, id: "1460baaf-ffd4-4d39-9013-eecd6582729e" }] } },
    ],
  },
  verify_domain: {
    requests: [
      { name: "check the issued token", valid: true, body: {} },
      { name: "rotate the token", valid: true, body: { reissue: true } },
      { name: "token supplied by the developer", valid: false, body: { token: "A".repeat(43) } },
      { name: "reissue that is not a boolean", valid: false, body: { reissue: "yes" } },
    ],
    responses: [
      { name: "token issued, shown once", status: 200,
        body: { submission: awaitingStatus, challenge: { path: proofPath, token: createHash("sha256").update("atum.app-intake vector token, never a real one").digest("base64url"), expires_at: "2026-12-14T03:43:00.000Z" } } },
      { name: "not yet served", status: 200,
        body: { submission: { ...awaitingStatus, domain_proof: { ...awaitingStatus.domain_proof, attempts_remaining: 9 } }, challenge: null } },
      { name: "proven", status: 200, body: { submission: pendingStatus, challenge: null } },
    ],
  },
  withdraw: {
    requests: [{ name: "empty object", valid: true, body: {} }, { name: "any key", valid: false, body: { reason: "changed my mind" } }],
    responses: [
      { name: "withdrawn before live", status: 200, body: { submission: withdrawnStatus } },
      { name: "recorded after live; nothing live changes", status: 200, body: { submission: liveWithdrawalStatus } },
    ],
  },
  review: {
    requests: [
      { name: "accept", valid: true, body: { decision: "accept" } },
      { name: "accept with a label", valid: true, body: { decision: "accept", reason: null, operator_label: "release desk" } },
      { name: "request changes", valid: true, body: { decision: "request_changes", reason: "local_conformance_unsupported" } },
      { name: "close for a storage fault", valid: true, body: { decision: "reject", reason: "storage_fault" } },
      { name: "accept with a reason", valid: false, body: { decision: "accept", reason: "policy" } },
      { name: "reject without a reason", valid: false, body: { decision: "reject" } },
      { name: "free-text reason", valid: false, body: { decision: "reject", reason: "we did not like it" } },
      { name: "unknown decision", valid: false, body: { decision: "approve" } },
      { name: "actor in the body", valid: false, body: { decision: "accept", reviewed_by: "someone" } },
      { name: "two-character label", valid: false, body: { decision: "accept", operator_label: "me" } },
    ],
    responses: [
      { name: "accepted", status: 200, body: { submission: acceptedStatus } },
      { name: "changes requested", status: 200, body: { submission: changesStatus } },
    ],
  },
  submission_cases: [
    { name: "received while files are missing", valid: false, value: { ...receivedStatus, files: partly.files } },
    { name: "proof before receipt", valid: false, value: { ...uploading, domain_proof: awaitingStatus.domain_proof } },
    { name: "unproven pending review", valid: false, value: { ...pendingStatus, domain_proof: null } },
    { name: "accepted without an acceptance", valid: false, value: { ...acceptedStatus, decision: null } },
    { name: "manifest hash differs from the frozen file", valid: false, value: { ...uploading, manifest_sha256: "0".repeat(64) } },
    { name: "app id in a developer view", valid: false, value: { ...pendingStatus, app_id: "00000000-0000-4000-8000-000000000099" } },
    { name: "reviewer in a developer view", valid: false, value: { ...acceptedStatus, reviewed_by: "operator" } },
    { name: "assigned slug in a developer view", valid: false, value: { ...acceptedStatus, assigned_slug: "lotus" } },
    { name: "token digest in a developer view", valid: false,
      value: { ...awaitingStatus, domain_proof: { ...awaitingStatus.domain_proof, token_digest: "a".repeat(64) } } },
    { name: "unknown state", valid: false, value: { ...pendingStatus, state: "approved" } },
    { name: "proof path of another submission", valid: false,
      value: { ...awaitingStatus, domain_proof: { ...awaitingStatus.domain_proof, path: appIntakeDomainProofPath(PRIOR_SUBMISSION) } } },
    { name: "unknown storage state", valid: false,
      value: { ...uploading, files: uploading.files.map((file, index) => index === 0 ? { ...file, storage_state: "uploaded" } : file) } },
    { name: "accepted decision carrying a reason", valid: false,
      value: { ...acceptedStatus, decision: { ...acceptedStatus.decision, reason: "policy" } } },
    { name: "ids omitted instead of null", valid: false,
      value: Object.fromEntries(Object.entries(uploading).filter(([key]) => key !== "supersedes_submission_id")) },
  ],
  errors: [
    { name: "validation failure lists each issue", status: 422, valid: true,
      body: { error: "invalid_request", request_id: "req_01JF3Z7Q2M", issues: [{ path: "submission.identity.requested_slug", message: "Invalid string: must match pattern /^[a-z][a-z0-9]{1,31}$/u" }] } },
    { name: "one body for every authentication failure", status: 401, valid: true,
      body: { error: "unauthorized", request_id: "req_01JF3Z7Q2N" } },
    { name: "origin owned by another developer", status: 403, valid: true,
      body: { error: "origin_owned", request_id: "req_01JF3Z7Q2P" } },
    { name: "unknown or foreign submission", status: 404, valid: true,
      body: { error: "not_found", request_id: "req_01JF3Z7Q2Q" } },
    { name: "supersedes_submission_id is not the latest accepted", status: 409, valid: true,
      body: { error: "stale_revision", request_id: "req_01JF3Z7Q2R" } },
    { name: "action not allowed in this state", status: 409, valid: true,
      body: { error: "invalid_state", request_id: "req_01JF3Z7Q2S" } },
    { name: "complete while files are missing", status: 409, valid: true,
      body: { error: "files_incomplete", request_id: "req_01JF3Z7Q2T", missing: partly.files.filter(file => file.storage_state !== "stored") } },
    { name: "hash that the manifest does not list", status: 422, valid: true,
      body: { error: "file_not_expected", request_id: "req_01JF3Z7Q2U", issues: [{ path: "sha256", message: "Unexpected file hash" }] } },
    { name: "bytes that do not match the frozen hash or size", status: 422, valid: true,
      body: { error: "file_mismatch", request_id: "req_01JF3Z7Q2V", issues: [{ path: "assets/icon.png", message: "Hash or size mismatch" }] } },
    { name: "validation failure without issues", status: 422, valid: false,
      body: { error: "invalid_request", request_id: "req_01JF3Z7Q33" } },
    { name: "body over the limit", status: 413, valid: true,
      body: { error: "payload_too_large", request_id: "req_01JF3Z7Q2W" } },
    { name: "budget reached", status: 429, valid: true,
      body: { error: "budget_exceeded", request_id: "req_01JF3Z7Q2X", retry_after_seconds: 3600 } },
    { name: "intake cannot write", status: 503, valid: true,
      body: { error: "temporarily_unavailable", request_id: "req_01JF3Z7Q2Y" } },
    { name: "budget refusal without a retry time", status: 429, valid: false,
      body: { error: "budget_exceeded", request_id: "req_01JF3Z7Q2Z" } },
    { name: "files_incomplete without the list", status: 409, valid: false,
      body: { error: "files_incomplete", request_id: "req_01JF3Z7Q30" } },
    { name: "authentication failure that explains itself", status: 401, valid: false,
      body: { error: "unauthorized", request_id: "req_01JF3Z7Q31", detail: "token expired" } },
    { name: "unknown error code", status: 400, valid: false,
      body: { error: "bad_request", request_id: "req_01JF3Z7Q32" } },
    { name: "refusal without a request id", status: 404, valid: false, body: { error: "not_found" } },
  ],
};

const render = (value) => `${JSON.stringify(value, null, 2)}\n`;
const outputs = {
  "app-submission-v2.json": render(submissionVectors),
  "app-intake-v1.json": render(intakeVectors),
};
const packageVersion = JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8")).version;
outputs["manifest-submission-v2.json"] = render({
  version: "atum.app-protocol.vector-manifest/1",
  package_version: packageVersion,
  scope: APP_SUBMISSION_V2_PROFILE,
  files: Object.fromEntries(Object.entries(outputs).map(([name, text]) => [name, {
    sha256: sha(Buffer.from(text, "utf8")),
    bytes: Buffer.byteLength(text, "utf8"),
  }])),
});

let stale = false;
for (const [name, text] of Object.entries(outputs)) {
  const target = new URL(name, vectorsDir);
  if (check) {
    let current = null;
    try { current = readFileSync(target, "utf8"); } catch { /* reported below */ }
    if (current !== text) {
      stale = true;
      console.error(`stale: ${fileURLToPath(target)}`);
    }
  } else {
    writeFileSync(target, text, "utf8");
    console.log(`wrote ${fileURLToPath(target)} (${Buffer.byteLength(text, "utf8")} bytes)`);
  }
}
if (stale) process.exit(1);
if (check) console.log("app-submission/2 vectors are current");

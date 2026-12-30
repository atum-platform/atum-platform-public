// atum.owner-language/1 — the per-owner language a client reports on the roster read so the headless cloud
// controller words fallback bodies in it (owner decision 2026-11-10, LOCALE-HARDCODED-1110; migration 0441,
// apps/shell src/lib/matrix-authority.ts; audit S1 step 2). It mirrors atum.owner-time-zone/1: an additive optional
// request header, an acknowledgement, one value per owner, delivered on the controller assignment. The value is a
// server PROJECTION of the setting the desktop owns (Matrix account data io.atum.desktop.language), never a second
// user-facing setting. No body, route or CORS change.
import { arr, enumOf, nullable, obj, ref, str } from "./lib.mjs";

const REQUEST_LANGUAGE = "Atum-Language";
const REQUEST_SOURCE = "Atum-Language-Source";
const ACK_HEADER = "Atum-Language-Ack";
export const OWNER_LANGUAGES = ["en", "vi", "ja", "zh", "zh-hant"];
export const OWNER_LANGUAGE_SOURCES = ["explicit", "reported"];

export function buildOwnerLanguage() {
  const contract = {
    contract_id: "atum.owner-language", version: 1, status: "frozen",
    row: "Owner direction 2026-11-10: some language text is hard coded; the cloud controller words fallback bodies in the owner's language (LOCALE-HARDCODED-1110)",
    providers: ["Shell GET /api/matrix/v1/agents (native)", "atum.owner_language_report (migration 0441, service_role only)"],
    consumers: ["desktop", "mobile", "cloud controller (assignment field)"],
    parameters: { report_timeout_ms: 1000 },
    types: {
      owner_language: enumOf(OWNER_LANGUAGES),
      owner_language_source: enumOf(OWNER_LANGUAGE_SOURCES),
      language_report_vector: obj({
        stored: nullable(ref("owner_language")),
        storedSource: nullable(ref("owner_language_source")),
        sent: ref("owner_language"),
        source: ref("owner_language_source"),
        result: ref("owner_language"),
        write: { type: "boolean" },
        wakesController: { type: "boolean" },
      }),
    },
    directions: {
      owner_to_platform: { description: "The authenticated native client's roster read; the owner is introspected, never named.",
        forbidden_fields: ["owner", "principal", "subject"] },
      platform_to_owner: { description: "Response headers only; the ack echoes the language now stored for the caller and nothing else.",
        forbidden_fields: ["owner", "principal", "subject"] },
      conformance: { description: "Synthetic report vectors and assignment fragments; never wire or storage.",
        forbidden_fields: [] },
    },
    messages: {
      "language.request.headers": { direction: "owner_to_platform",
        schema: obj({ [REQUEST_LANGUAGE]: ref("owner_language"), [REQUEST_SOURCE]: ref("owner_language_source") }) },
      "language.response.headers": { direction: "platform_to_owner",
        schema: obj({}, { [ACK_HEADER]: ref("owner_language") }) },
      "language.report.vectors": { direction: "conformance",
        schema: obj({ vectors: arr(ref("language_report_vector"), { min: 8, max: 16 }) }) },
      "language.assignment": { direction: "conformance",
        schema: obj({}, { ownerLanguage: ref("owner_language") }, true) },
    },
    invariants: [],
    state_machines: {},
  };

  const fixtures = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fixtures[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  for (const language of OWNER_LANGUAGES) {
    add(`request-header-${language}.json`, "language.request.headers", { [REQUEST_LANGUAGE]: language, [REQUEST_SOURCE]: "explicit" });
  }
  add("request-header-reported.json", "language.request.headers", { [REQUEST_LANGUAGE]: "en", [REQUEST_SOURCE]: "reported" });
  add("request-header-mixed-case.json", "language.request.headers", { [REQUEST_LANGUAGE]: "zh-Hant", [REQUEST_SOURCE]: "explicit" }, "reject", "enum");
  add("request-header-region.json", "language.request.headers", { [REQUEST_LANGUAGE]: "zh-CN", [REQUEST_SOURCE]: "explicit" }, "reject", "enum");
  add("request-header-unsupported.json", "language.request.headers", { [REQUEST_LANGUAGE]: "fr", [REQUEST_SOURCE]: "explicit" }, "reject", "enum");
  add("request-header-empty.json", "language.request.headers", { [REQUEST_LANGUAGE]: "", [REQUEST_SOURCE]: "explicit" }, "reject", "enum");
  add("request-header-bad-source.json", "language.request.headers", { [REQUEST_LANGUAGE]: "en", [REQUEST_SOURCE]: "guess" }, "reject", "enum");
  add("request-header-no-source.json", "language.request.headers", { [REQUEST_LANGUAGE]: "en" }, "reject", "missing");
  add("request-header-extra.json", "language.request.headers", { [REQUEST_LANGUAGE]: "en", [REQUEST_SOURCE]: "explicit", "X-Other": "1" }, "reject", "unknown_field");
  add("response-ack.json", "language.response.headers", { [ACK_HEADER]: "ja" });
  add("response-no-ack.json", "language.response.headers", {});
  add("response-ack-unsupported.json", "language.response.headers", { [ACK_HEADER]: "fr" }, "reject", "enum");
  const v = (stored, storedSource, sent, source, result, write, wakesController) =>
    ({ stored, storedSource, sent, source, result, write, wakesController });
  add("report.vectors.json", "language.report.vectors", { vectors: [
    v(null, null, "en", "reported", "en", true, true),
    v("en", "reported", "ja", "reported", "en", false, false),
    v("en", "reported", "en", "reported", "en", false, false),
    v("en", "reported", "ja", "explicit", "ja", true, true),
    v("ja", "explicit", "vi", "reported", "ja", false, false),
    v("ja", "explicit", "ja", "explicit", "ja", false, false),
    v("ja", "explicit", "zh-hant", "explicit", "zh-hant", true, true),
    v("en", "reported", "en", "explicit", "en", true, false),
    v(null, null, "ja", "explicit", "ja", true, true),
  ] });
  add("assignment-unreported.json", "language.assignment", {});
  add("assignment-reported.json", "language.assignment", { ownerLanguage: "zh-hant" });
  add("assignment-invalid.json", "language.assignment", { ownerLanguage: "zh-Hant" }, "reject", "enum");
  return { dir: "spec/owner-language/v1", contract, fixtures, readme: readme() };
}

function readme() {
  return `# \`atum.owner-language/1\`: the per-owner language a client reports

- **Row:** Owner direction 2026-11-10: some language text is hard coded; an English Mac shows the Vietnamese working indicator (LOCALE-HARDCODED-1110).
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. The route handling is in \`apps/shell/src/lib/matrix-authority.ts\`, the storage in migration \`0441\`; no client code is in this pack.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## Why

\`atum.agent-turns/1.5\` lets every client word template copy in its own language. The body that stays beside it (the fallback every other Matrix client shows) is written by the cloud controller, which is headless: it cannot read the human's Matrix account data (an agent's identity would read the agent's) and cannot know an English Mac's language. This is the narrow, authoritative current-owner language it may read for that body. It is a server **projection** of the setting the desktop already owns (Matrix account data \`io.atum.desktop.language\`), not a second user-facing setting.

## The report

The native roster read \`GET /api/matrix/v1/agents\` may carry two request headers, both required together:

\`\`\`
${REQUEST_LANGUAGE}: en | vi | ja | zh | zh-hant
${REQUEST_SOURCE}: explicit | reported
\`\`\`

The id is one of the five locales the desktop ships, in the desktop's lowercase wire id (a phone maps Traditional Chinese to \`zh-hant\` at the boundary; a regional tag such as \`zh-CN\` or a mixed-case id is refused). It is **optional and additive**: no body, no new route, no CORS change (native only), and a read without it behaves exactly as before. A report is **best effort and never fails the roster read**: the Shell pre-checks both values, applies a ~1 s deadline to the database call, and swallows every error. The browser roster read never reports.

- \`explicit\`: the language the owner chose in the app (the saved Matrix account-data choice). Send it when the choice is made, and once at sign-in when a saved choice exists and the server has not acknowledged it.
- \`reported\`: the supported effective (system) language of a client whose owner **never chose** one. Never send \`reported\` while a saved choice exists.

## Precedence

1. **Explicit** account choice. The latest explicit report wins and replaces anything.
2. The **first confirmed supported effective language** reported by a client. The first reported value is kept; later reports, from this or another Mac or phone, and every report after an explicit choice, are ignored.
3. The documented legacy default, **Vietnamese**, held by the controller when nothing is stored.

The language is never inferred from the time zone, a consent language, an onboarding or pair language, or the language of the conversation.

## The acknowledgement

The Shell sets one response header **only when the report was accepted**:

\`\`\`
${ACK_HEADER}: <the language now stored for the owner>
\`\`\`

The ack is the stored language, which may differ from the one sent: an \`explicit\` report is echoed; a \`reported\` one loses to a stored value and the ack says what is stored. A client records its value as reported only when the ack echoes it; a different ack tells it another source won, and it may adopt that language as information (the owner's explicit choice elsewhere is still applied through Matrix account data). A missing ack leaves the next roster read to retry. Logs and diagnostics carry only \`accepted\`, \`invalid\` or \`failed\`, never the value.

## What the server does

- **Same value, or a report that loses:** no write, no \`change_id\` bump.
- **A changed language** (a first report, or an explicit choice that differs): the row is written and the owner's non-revoked cloud enrollments are touched so the controller's next assignment poll (<= 5 s) sees it. Promoting a reported language to explicit with the same language is bookkeeping and wakes nobody.
- **A value outside the closed sets** is ignored and nothing is stored.
- One value per owner, no history, no per-device row. The principal is retained on erasure; the row is deleted by \`atum.owner_language_erase(uuid)\`, which the account-erasure step calls.

## The assignment field

An assignment in \`GET /api/matrix/v1/cloud/controller/assignments\` may carry \`ownerLanguage\` (one of the five ids). It is absent for an owner with no stored language, so that assignment is byte-identical to the pre-0441 output and the controller keeps its configured legacy default. The reader is the controller's existing assignment credential: no new route, grant, profile or credential data. A consumer ignores an invalid value. The controller resolves a language **once**, before it creates a durable outbox intent, and seals it with the intent, so a retry of the same Matrix transaction carries the same body whatever the owner has chosen since.

## What each client must write

- **Desktop:** when the language choice is saved (and once per sign-in while the server has not acknowledged the saved value), add \`${REQUEST_LANGUAGE}: <id>\` and \`${REQUEST_SOURCE}: explicit\` to the roster read; when no choice is saved, add the supported system-derived locale (\`desktopLocaleFor\`) with \`${REQUEST_SOURCE}: reported\`. Record it only after the ack echoes it.
- **Phone:** the same two headers on its roster read, with the iPhone's selected language (or, with none selected, the first supported preferred language) mapped to the same five ids.
`;
}

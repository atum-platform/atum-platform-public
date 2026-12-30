// atum.owner-time-zone/1 — A38: the per-owner time zone a client reports on the roster read
// (owner decision 2026-10-19, migration 0247, apps/shell src/lib/matrix-authority.ts). The request
// header is additive and optional; the acknowledgement exists so a client records "reported" only
// after the server stored it. No body, route or CORS change. The value shape is the one exact regex
// used by the Shell pre-check and by deploy/executor/configuration.ts / render.py.
import { arr, bool, enumOf, int, nullable, obj, ref, str } from "./lib.mjs";

const HOST = "atum.owner-time-zone/1";
export const IANA_TIME_ZONE = "^[A-Z][A-Za-z0-9_+-]{0,63}(/[A-Z][A-Za-z0-9_+-]{0,63}){0,2}$";
const REQUEST_HEADER = "Atum-Time-Zone";
const ACK_HEADER = "Atum-Time-Zone-Ack";

export function buildOwnerTimeZone() {
  const contract = {
    contract_id: "atum.owner-time-zone", version: 1, status: "frozen",
    row: "A38 per-owner time zone for cloud routines (owner, 2026-10-19)",
    providers: ["Shell GET /api/matrix/v1/agents (native)", "atum.owner_time_zone_report (migration 0247, service_role only)"],
    consumers: ["desktop", "mobile"],
    parameters: { report_timeout_ms: 1000, zone_max_length: 64 },
    types: {
      iana_time_zone: str(1, 64, IANA_TIME_ZONE),
      time_zone_report_vector: obj({
        sent: ref("iana_time_zone"),
        stored: nullable(ref("iana_time_zone")),
        result: bool,
        ack: ref("iana_time_zone"),
        write: bool,
        changeIdDelta: int(0, 1),
      }),
    },
    directions: {
      owner_to_platform: { description: "The authenticated native client's roster read; the owner is introspected, never named.",
        forbidden_fields: ["owner", "principal", "subject"] },
      platform_to_owner: { description: "Response headers only; the ack echoes the caller's own stored value and nothing else.",
        forbidden_fields: ["owner", "principal", "subject"] },
      conformance: { description: "Synthetic report vectors and assignment fragments; never wire or storage.",
        forbidden_fields: [] },
    },
    messages: {
      "time-zone.request.headers": { direction: "owner_to_platform",
        schema: obj({ [REQUEST_HEADER]: ref("iana_time_zone") }) },
      "time-zone.response.headers": { direction: "platform_to_owner",
        schema: obj({}, { [ACK_HEADER]: ref("iana_time_zone") }) },
      "time-zone.report.vectors": { direction: "conformance",
        schema: obj({ vectors: arr(ref("time_zone_report_vector"), { min: 5, max: 12 }) }) },
      "time-zone.assignment": { direction: "conformance",
        schema: obj({}, { ownerTimeZone: ref("iana_time_zone") }, true) },
    },
    invariants: [],
    state_machines: {},
  };

  const fixtures = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fixtures[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  add("request-header.response.json", "time-zone.request.headers", { [REQUEST_HEADER]: "Asia/Ho_Chi_Minh" });
  add("request-header-utc.response.json", "time-zone.request.headers", { [REQUEST_HEADER]: "UTC" });
  add("request-header-alias.response.json", "time-zone.request.headers", { [REQUEST_HEADER]: "Asia/Saigon" });
  add("request-header-offset.response.json", "time-zone.request.headers", { [REQUEST_HEADER]: "+07:00" }, "reject", "pattern");
  add("request-header-lowercase.response.json", "time-zone.request.headers", { [REQUEST_HEADER]: "asia/ho_chi_minh" }, "reject", "pattern");
  add("request-header-empty.response.json", "time-zone.request.headers", { [REQUEST_HEADER]: "" }, "reject", "pattern");
  add("request-header-too-long.response.json", "time-zone.request.headers", { [REQUEST_HEADER]: "A".repeat(65) }, "reject", "bound");
  add("request-header-extra.response.json", "time-zone.request.headers", { [REQUEST_HEADER]: "UTC", "X-Other": "1" }, "reject", "unknown_field");
  add("response-ack.response.json", "time-zone.response.headers", { [ACK_HEADER]: "Asia/Ho_Chi_Minh" });
  add("response-no-ack.response.json", "time-zone.response.headers", {});
  add("response-ack-offset.response.json", "time-zone.response.headers", { [ACK_HEADER]: "+07:00" }, "reject", "pattern");
  add("report.vectors.json", "time-zone.report.vectors", { vectors: [
    { sent: "Asia/Ho_Chi_Minh", stored: null, result: true, ack: "Asia/Ho_Chi_Minh", write: true, changeIdDelta: 1 },
    { sent: "Asia/Ho_Chi_Minh", stored: "Asia/Ho_Chi_Minh", result: true, ack: "Asia/Ho_Chi_Minh", write: false, changeIdDelta: 0 },
    { sent: "Asia/Tokyo", stored: "Asia/Ho_Chi_Minh", result: true, ack: "Asia/Tokyo", write: true, changeIdDelta: 1 },
    { sent: "Mars/Olympus", stored: "Asia/Tokyo", result: false, ack: "Asia/Tokyo", write: false, changeIdDelta: 0 },
    { sent: "UTC", stored: "Asia/Tokyo", result: true, ack: "UTC", write: true, changeIdDelta: 1 },
  ] });
  add("assignment-unreported.json", "time-zone.assignment", {});
  add("assignment-reported.json", "time-zone.assignment", { ownerTimeZone: "Asia/Tokyo" });
  add("assignment-invalid.json", "time-zone.assignment", { ownerTimeZone: "+07:00" }, "reject", "pattern");
  return { dir: "spec/owner-time-zone/v1", contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.owner-time-zone/1\`: the per-owner time zone a client reports

- **Row:** ${c.row}. Authored on 2026-10-20 on the platform's \`feat/owner-time-zone\` branch.
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. No route, migration, storage or client code is in this pack.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## The report

The native roster read \`GET /api/matrix/v1/agents\` may carry one request header:

\`\`\`
${REQUEST_HEADER}: <IANA name>
\`\`\`

It is **optional and additive**: no body, no new route, no CORS change (native only), and a read
without it behaves exactly as before. A report is **best effort and never fails the roster read**:
the Shell pre-checks the value, applies a ~1 s deadline to the database call, and swallows every
error, so the roster still answers 200 with or without a stored zone.

The value is one IANA time zone name, matched by this exact rule (the same regex as
\`deploy/executor/configuration.ts\` and \`render.py TIME_ZONE\`), and is at most 64 characters:

\`\`\`
${IANA_TIME_ZONE}
\`\`\`

Offsets (\`+07:00\`), lowercase names, empty values and longer values are refused by the pattern or
the bound. A lexically valid name the server does not know (\`Mars/Olympus\`) is refused by the
server, which is why the grammar alone is not the database's answer.

## The acknowledgement

The Shell sets one response header **only when the report succeeded**:

\`\`\`
${ACK_HEADER}: <the zone as stored>
\`\`\`

It appears on no other route and never on a failed report. A client records a zone as reported only
when the ack echoes the zone it sent; a missing ack leaves the next roster read to retry. Logs and
diagnostics carry only \`accepted\`, \`invalid\` or \`failed\`, never the value.

## What the server does

- **Same zone:** no write, no \`change_id\` bump; the report is accepted.
- **Different, known zone:** the row is replaced; the owner's non-revoked cloud enrollments are
  touched so their \`change_id\` advances and the controller's next assignment poll sees it.
- **Unknown zone:** ignored; the stored value does not change.
- **Latest accepted report wins**, ordered by commit. There is no history and no per-device row.

## The assignment field

An assignment in \`GET /api/matrix/v1/cloud/controller/assignments\` may carry
\`ownerTimeZone: string\` (IANA, at most 64 characters; see \`spec/cloud-execution/v1.9\`). It is
absent for an owner who has never reported, so that assignment is byte-identical to the pre-A38
output. A consumer ignores an invalid value. A zone is coarse location: one current value per
owner, never returned by a client-facing route (only the ack echoes the caller's own value), never
logged, and deleted when the account is erased.
`;
}

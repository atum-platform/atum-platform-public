// atum.owner-location/1 — coarse owner location for assistants (owner 2026-10-27, migration 0333,
// apps/shell src/lib/matrix-authority.ts). The platform edge's geo headers are read on the owner's
// authenticated native requests; one current city/region/country is stored per owner and delivered
// on the controller assignment. No coordinates, IP, history or per-device row. The owner's Settings
// view and its one switch are the only client-facing surface.
import { arr, bool, enumOf, int, nullable, obj, ref, str } from "./lib.mjs";

const HOST = "atum.owner-location/1";
export const CITY_MAX = 96;
export const REGION_MAX = 96;
export const COUNTRY_PATTERN = "^[A-Z]{2}$";
export const TEXT_PATTERN = "^[^\\u0000-\\u001f\\u007f]+$";
const ACK_HEADER = "Atum-Location-Ack";
const CITY_HEADER = "x-vercel-ip-city";
const REGION_HEADER = "x-vercel-ip-country-region";
const COUNTRY_HEADER = "x-vercel-ip-country";

export function buildOwnerLocation() {
  const contract = {
    contract_id: "atum.owner-location", version: 1, status: "frozen",
    row: "Owner 2026-10-27 all-knowing warm-up L3: coarse owner location",
    providers: [
      "Shell GET /api/matrix/v1/agents (native; edge geo headers)",
      "Shell GET/PUT /api/matrix/v1/owner-location (native; the owner's view and switch)",
      "atum.owner_location_report (migration 0333, service_role only)",
    ],
    consumers: ["cloud-controller", "desktop"],
    parameters: { report_timeout_ms: 1000, city_max_length: CITY_MAX, region_max_length: REGION_MAX },
    types: {
      city: str(1, CITY_MAX, TEXT_PATTERN),
      region: str(1, REGION_MAX, TEXT_PATTERN),
      country: str(2, 2, COUNTRY_PATTERN),
      location_source: enumOf(["edge", "zone"]),
      owner_location: obj({}, { city: ref("city"), region: ref("region"), country: ref("country") }),
      location_view: obj({ enabled: bool }, { city: ref("city"), region: ref("region"), country: ref("country") }),
      location_report_vector: obj({
        city: nullable(ref("city")),
        region: nullable(ref("region")),
        country: nullable(ref("country")),
        source: ref("location_source"),
        stored: bool,
        result: bool,
        write: bool,
        changeIdDelta: int(0, 1),
      }),
    },
    directions: {
      edge_to_platform: { description: "The platform edge's geo headers on an authenticated native request; the owner is introspected, never named.",
        forbidden_fields: ["owner", "principal", "subject", "latitude", "longitude", "ip"] },
      platform_to_owner: { description: "The owner's own Settings view and the roster ack; only the caller's own coarse value, never another person's.",
        forbidden_fields: ["owner", "principal", "subject", "latitude", "longitude", "ip"] },
      conformance: { description: "Synthetic assignment fragments and report vectors; never wire or storage.",
        forbidden_fields: [] },
    },
    messages: {
      "location.request.headers": { direction: "edge_to_platform",
        schema: obj({}, { [CITY_HEADER]: ref("city"), [REGION_HEADER]: ref("region"), [COUNTRY_HEADER]: ref("country") }) },
      "location.response.headers": { direction: "platform_to_owner",
        schema: obj({}, { [ACK_HEADER]: ref("location_source") }) },
      "location.assignment": { direction: "conformance",
        schema: obj({}, { ownerLocation: ref("owner_location") }, true) },
      "location.view": { direction: "platform_to_owner", schema: ref("location_view") },
      "location.report.vectors": { direction: "conformance",
        schema: obj({ vectors: arr(ref("location_report_vector"), { min: 5, max: 12 }) }) },
    },
    invariants: [],
    state_machines: {},
  };

  const fixtures = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fixtures[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  add("request-edge.response.json", "location.request.headers",
    { [CITY_HEADER]: "Ho%20Chi%20Minh%20City", [REGION_HEADER]: "SG", [COUNTRY_HEADER]: "VN" });
  add("request-country-only.response.json", "location.request.headers", { [COUNTRY_HEADER]: "VN" });
  add("request-missing.response.json", "location.request.headers", {});
  add("request-invalid-country.response.json", "location.request.headers", { [COUNTRY_HEADER]: "VNM" }, "reject", "pattern");
  add("request-city-too-long.response.json", "location.request.headers",
    { [CITY_HEADER]: "A".repeat(CITY_MAX + 1), [COUNTRY_HEADER]: "VN" }, "reject", "bound");
  add("response-ack.response.json", "location.response.headers", { [ACK_HEADER]: "edge" });
  add("response-no-ack.response.json", "location.response.headers", {});
  add("response-ack-invalid.response.json", "location.response.headers", { [ACK_HEADER]: "gps" }, "reject", "enum");
  add("assignment-absent.json", "location.assignment", {});
  add("assignment-reported.json", "location.assignment",
    { ownerLocation: { city: "Ho Chi Minh City", region: "Ho Chi Minh", country: "VN" } });
  add("assignment-country-only.json", "location.assignment", { ownerLocation: { country: "VN" } });
  add("assignment-invalid-city.json", "location.assignment",
    { ownerLocation: { city: "A".repeat(CITY_MAX + 1), country: "VN" } }, "reject", "bound");
  add("assignment-extra-key.json", "location.assignment",
    { ownerLocation: { city: "Hanoi", country: "VN", postalCode: "100000" } }, "reject", "unknown_field");
  add("view-on.response.json", "location.view",
    { enabled: true, city: "Ho Chi Minh City", region: "Ho Chi Minh", country: "VN" });
  add("view-off.response.json", "location.view", { enabled: false });
  add("view-not-a-boolean.response.json", "location.view", { enabled: "yes" }, "reject", "type");
  add("view-extra.response.json", "location.view", { enabled: true, source: "edge" }, "reject", "unknown_field");
  add("report.vectors.json", "location.report.vectors", { vectors: [
    { city: "Ho Chi Minh City", region: "Ho Chi Minh", country: "VN", source: "edge", stored: false, result: true, write: true, changeIdDelta: 1 },
    { city: "Ho Chi Minh City", region: "Ho Chi Minh", country: "VN", source: "edge", stored: true, result: true, write: false, changeIdDelta: 0 },
    { city: "Hanoi", region: "Hanoi", country: "VN", source: "edge", stored: true, result: true, write: true, changeIdDelta: 1 },
    { city: null, region: null, country: "VN", source: "edge", stored: true, result: true, write: true, changeIdDelta: 1 },
    { city: "Ho Chi Minh", region: null, country: null, source: "zone", stored: true, result: true, write: true, changeIdDelta: 1 },
    { city: null, region: null, country: null, source: "edge", stored: true, result: false, write: false, changeIdDelta: 0 },
  ] });
  return { dir: "spec/owner-location/v1", contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.owner-location/1\`: the owner's coarse location

- **Row:** ${c.row}. Authored 2026-10-27 on the platform's \`feat/owner-location\` branch.
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. No route, migration, storage or client code is in this pack.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## The report

An authenticated native request (\`GET /api/matrix/v1/agents\`, or the first \`POST /api/matrix/v1/assistant\`)
may carry the platform edge's coarse geo headers:

\`\`\`
${CITY_HEADER}: <city, URL-encoded>
${REGION_HEADER}: <region code or name>
${COUNTRY_HEADER}: <ISO 3166-1 alpha-2>
\`\`\`

They are **optional and additive**: no body, no new client header, no CORS change, and a request
without them behaves exactly as before. A report is **best effort and never fails the request**:
the Shell decodes and bounds the values, applies a ~1 s deadline to the database call, and swallows
every error. Diagnostics carry only \`accepted\`, \`disabled\`, \`invalid\` or \`failed\`, never the
place; a report refused by the owner's own off switch says \`disabled\`, not \`invalid\`.

The edge headers are trusted only as far as the bearer's own row. A client that spoofs
\`x-vercel-ip-*\` can poison nothing but its own stored value, and on Vercel those headers are
overwritten at the edge, so a browser or native client cannot supply them in production.

A report is **atomic**: a supplied value that is too long, contains a control character, or names a
country outside two uppercase letters refuses the whole report, so a truncated edge header never
half-updates a person's location. A city and region are optional; a country is required for an
\`edge\` report. When no usable edge fact exists and the request carries the owner's IANA zone, the
Shell may report that zone instead (\`source: "zone"\`); the server derives a city label from the
zone's last segment with underscores read as spaces. No coordinates, IP address, history or
per-device row is stored.

## The acknowledgement

The Shell sets one response header **only when the report succeeded**:

\`\`\`
${ACK_HEADER}: edge | zone
\`\`\`

It names where the stored fact came from, never the place. It appears on the native roster response
only, never on a failed report.

## Storage and the one switch

One row per owner: city (≤ ${CITY_MAX} characters), region (≤ ${CITY_MAX}), country (two uppercase
letters), the auxiliary time zone, the source, an enabled flag (default on) and \`updated_at\`.
The same value writes nothing and advances no \`change_id\`. A changed value touches the owner's
non-revoked cloud enrollments so the controller's next assignments poll sees it.

\`GET /api/matrix/v1/owner-location\` returns the owner's own view:

\`\`\`
{ "enabled": true, "city"?: string, "region"?: string, "country"?: string }
\`\`\`

\`PUT /api/matrix/v1/owner-location\` takes exactly \`{ "enabled": boolean }\`. Turning it off clears
every coarse value immediately and makes later reports no-ops; the row remains so the choice
survives. Turning it on stores no location by itself: the next authenticated request reports it
again. Both routes are native only and owner-only.

## The assignment field

An assignment in \`GET /api/matrix/v1/cloud/controller/assignments\` may carry:

\`\`\`
ownerLocation?: { city?: string, region?: string, country?: string }
\`\`\`

It is absent for an owner who never reported, disabled the feature, or has no coarse value; that
assignment is byte-identical to the pre-0333 output. A consumer ignores an invalid, non-object or
unknown-key value and never rejects the assignment for it (see \`spec/cloud-execution/v2.2\`). The
field rides in the per-turn context, never the system prompt, so prompt caching is untouched.

Erasure is explicit: \`atum.owner_location_erase(uuid)\` is the principals-keyed entry point the
account eraser must call. This tree has no deployed account-deletion path yet (see
\`spec/account-deletion/v1\`), so wiring the eraser into it is a tracked follow-up; until then the
function is called by that future eraser or by an operator. The value is never returned by a
client-facing route except the owner's own Settings view, and never logged.
`;
}

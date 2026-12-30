# `atum.owner-location/1`: the owner's coarse location

- **Row:** Owner 2026-10-27 all-knowing warm-up L3: coarse owner location. Authored 2026-10-27 on the platform's `feat/owner-location` branch.
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. No route, migration, storage or client code is in this pack.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## The report

An authenticated native request (`GET /api/matrix/v1/agents`, or the first `POST /api/matrix/v1/assistant`)
may carry the platform edge's coarse geo headers:

```
x-vercel-ip-city: <city, URL-encoded>
x-vercel-ip-country-region: <region code or name>
x-vercel-ip-country: <ISO 3166-1 alpha-2>
```

They are **optional and additive**: no body, no new client header, no CORS change, and a request
without them behaves exactly as before. A report is **best effort and never fails the request**:
the Shell decodes and bounds the values, applies a ~1 s deadline to the database call, and swallows
every error. Diagnostics carry only `accepted`, `disabled`, `invalid` or `failed`, never the
place; a report refused by the owner's own off switch says `disabled`, not `invalid`.

The edge headers are trusted only as far as the bearer's own row. A client that spoofs
`x-vercel-ip-*` can poison nothing but its own stored value, and on Vercel those headers are
overwritten at the edge, so a browser or native client cannot supply them in production.

A report is **atomic**: a supplied value that is too long, contains a control character, or names a
country outside two uppercase letters refuses the whole report, so a truncated edge header never
half-updates a person's location. A city and region are optional; a country is required for an
`edge` report. When no usable edge fact exists and the request carries the owner's IANA zone, the
Shell may report that zone instead (`source: "zone"`); the server derives a city label from the
zone's last segment with underscores read as spaces. No coordinates, IP address, history or
per-device row is stored.

## The acknowledgement

The Shell sets one response header **only when the report succeeded**:

```
Atum-Location-Ack: edge | zone
```

It names where the stored fact came from, never the place. It appears on the native roster response
only, never on a failed report.

## Storage and the one switch

One row per owner: city (≤ 96 characters), region (≤ 96), country (two uppercase
letters), the auxiliary time zone, the source, an enabled flag (default on) and `updated_at`.
The same value writes nothing and advances no `change_id`. A changed value touches the owner's
non-revoked cloud enrollments so the controller's next assignments poll sees it.

`GET /api/matrix/v1/owner-location` returns the owner's own view:

```
{ "enabled": true, "city"?: string, "region"?: string, "country"?: string }
```

`PUT /api/matrix/v1/owner-location` takes exactly `{ "enabled": boolean }`. Turning it off clears
every coarse value immediately and makes later reports no-ops; the row remains so the choice
survives. Turning it on stores no location by itself: the next authenticated request reports it
again. Both routes are native only and owner-only.

## The assignment field

An assignment in `GET /api/matrix/v1/cloud/controller/assignments` may carry:

```
ownerLocation?: { city?: string, region?: string, country?: string }
```

It is absent for an owner who never reported, disabled the feature, or has no coarse value; that
assignment is byte-identical to the pre-0333 output. A consumer ignores an invalid, non-object or
unknown-key value and never rejects the assignment for it (see `spec/cloud-execution/v2.2`). The
field rides in the per-turn context, never the system prompt, so prompt caching is untouched.

Erasure is explicit: `atum.owner_location_erase(uuid)` is the principals-keyed entry point the
account eraser must call. This tree has no deployed account-deletion path yet (see
`spec/account-deletion/v1`), so wiring the eraser into it is a tracked follow-up; until then the
function is called by that future eraser or by an operator. The value is never returned by a
client-facing route except the owner's own Settings view, and never logged.

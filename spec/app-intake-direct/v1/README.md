# Native provider forms v1

Implementation contract for platform issue #1012. This profile is in development.

## Registration and launch

An approved app version opts in with `intake_profile: "atum.app-intake-direct/1"`. Clients obtain its active version and intake profile from the authenticated catalog and verify the HTTPS web_origin using the authenticated app manifest. A client that understands the profile renders the provider's localized schema. An absent profile retains existing behavior. A declared unsupported profile or failure on the direct path must stop the direct attempt without sending answers to the legacy relay. Gate any real provider rollout on compatible clients and working provider endpoints.
A Shell may stage the new declaration while the previous approved version remains
active. When removing only `intake_profile` reproduces the exact active digest,
the app still has its legacy behavior and the catalog omits the profile. The
approved direct version takes effect when its matching digest becomes active.

After the existing app connection and consent checks, the client posts profile, app_version_id, the current setup initiation_id and locale to `/api/matrix/v1/apps/:slug/bot/intake/authority`. Atum returns profile, binding, origin, token, issued_at and expires_at. Binding includes app_version_id, initiation_id, link_epoch and session_id. The server derives app, installation and pairwise subject from the authenticated connection. The opaque 32-byte base64url token expires in at most five minutes and authorizes only intake status and submission for that app, link, version and session. Require the exact registered origin and exclude the Atum account API host from provider destinations. Reject redirects. Never send the Atum account bearer to the provider.

## Provider form

The client sends the scoped token as a bearer to the fixed provider path `/api/atum/native-intake/v1`. GET also supplies Accept-Language. The form response carries profile, binding, state=form, schema_revision, locale and fields. Each field has name, type, localized label and required, plus labeled options for selects. Use the existing bounded native field kinds. POST carries profile, schema_revision and values. The provider owns validation and durable storage. Handle a stale schema by presenting the current schema and requesting user confirmation before resubmission. Return validation errors as field identifiers and bounded error codes. Logs, diagnostics and callbacks must omit answers and credentials.

In the first Moon slice, submitted city values stay within Moon-operated
infrastructure for storage and processing, including any city lookup or
normalization. The intake declaration authorizes the registered Moon origin.
An external geocoder or any other new external destination requires separate
authorization before Moon sends the city there.

## Verification and completion

The provider verifies the authority with Atum over an authenticated server-to-server channel. Reuse the registered-app credential and pairwise-subject mechanisms used by app-launch. Scope the operation to intake. Check audience, expiry, session, active registration, current link and consent; recheck before accepting writes. Only the intended provider learns the pairwise subject. After saving the form, that provider attests completion to Atum and obtains an opaque receipt bound to the same session. Atum receives only the completion metadata.

The provider returns profile, binding, state=complete and receipt. The client posts profile, binding and receipt to `/api/matrix/v1/apps/:slug/bot/intake/complete` with its Atum account authorization. Atum validates current ownership, consent, version and link before returning profile, binding and room_id. Cross-account or cross-provider reuse is refused. A repeated completion for the same authorized attempt returns the same room. Recover lost responses by reading provider status and reconciling the existing attempt. Reissuing an expired grant for the same linked account must recognize a previously saved profile.

## Acceptance

Exercise Moon's current form and a changed schema, a second test-only registration with different labels and choices, and the real no-form registrations of Andy and Skinexa. Run both clients through the normal setup entry, including cancellation, account switching, expired authority and completion retries. Verify that only the registered provider receives synthetic answer values and both clients resume the same subject's chat. No live registration changes are part of contract development.

## Wire examples

All direct-intake responses are JSON with `Cache-Control: no-store`. The examples use
synthetic identifiers and placeholder credentials. Requests to Atum use
`Content-Type: application/json` for POST and carry no query parameters.

### Discover the setup entry and issue

Read `intake_profile` and `app_version_id` on the app descriptor from the
authenticated `GET /api/matrix/v1/apps` catalog. A declaration offers a native
setup action even when the app's Bot API Start message only has a provider
login URL. The same action can be reached from a supported authenticated
native setup notice. Do not infer a setup trigger from arbitrary bot text.

Read the exact enclosing workspace `web_origin` and the manifest's
`app.app_version_id` from `GET /api/matrix/v1/apps/moon/manifest`.
`Atum-App-Intake-Profile: atum.app-intake-direct/1` also exposes the declaration
at `manifest.intake_profile`, including unsupported profiles. A registration
with no direct profile omits the field in both reads.

Call `GET /api/matrix/v1/apps/moon/bot/intake/setup` with the Atum account
bearer. A 200 contains `profile`, `app_version_id` and `state`. The states
are `connect` for a new or unlinked account, `waiting` if Atum is waiting
for provider acknowledgement, and `ready` with `initiation_id` for the
current ready link. For `connect`, perform the normal Connect and confirm
flow. For `waiting`, retry the read after link delivery. On `ready`, use the
returned ID and current bot consent. This ID is the consumed initiation of
the ready link, or the settled lifecycle event ID when a pre-existing link
lacks a consumed initiation. It is always derived from the current
installation and link epoch server-side. Arbitrary client IDs and initiations
from a prior link cannot issue a grant.

```http
POST /api/matrix/v1/apps/moon/bot/intake/authority
Authorization: Bearer <Atum account access token>
Content-Type: application/json

{"profile":"atum.app-intake-direct/1","app_version_id":"11111111-1111-4111-8111-111111111111","initiation_id":"22222222-2222-4222-8222-222222222222","locale":"vi"}
```

```json
{
  "profile": "atum.app-intake-direct/1",
  "binding": {
    "app_version_id": "11111111-1111-4111-8111-111111111111",
    "initiation_id": "22222222-2222-4222-8222-222222222222",
    "link_epoch": 3,
    "session_id": "33333333-3333-4333-8333-333333333333"
  },
  "origin": "https://moon.example",
  "token": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  "issued_at": "2026-12-04T02:00:00.000Z",
  "expires_at": "2026-12-04T02:05:00.000Z"
}
```

Reuse the initiation ID and locale for a retry. Issuance is stable while
the grant is current and unexpired. Reissuing after grant expiry rotates only
the token while the bound session is retained. A fresh locale starts an
independent session. Read provider status with the fresh grant before prompting
for answers again. The provider resolves its current linked account from the
verified installation, pairwise subject and link epoch. It must not use a
profile left behind by a previously linked provider account.

### Provider calls to Atum

Use the provider's existing database-issued `app_to_platform` bearer with scope
`launch.redeem`. The browser or native client never sees this bearer. Verify on
each provider GET, and verify again as close to a provider POST's durable write
as possible. The exact origin returned by verification must match the provider's
configured public origin.

```http
POST /api/platform/apps/intake/verify
Authorization: Bearer <registered provider credential>
Content-Type: application/json

{"profile":"atum.app-intake-direct/1","token":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}
```

```json
{
  "profile": "atum.app-intake-direct/1",
  "binding": {
    "app_version_id": "11111111-1111-4111-8111-111111111111",
    "initiation_id": "22222222-2222-4222-8222-222222222222",
    "link_epoch": 3,
    "session_id": "33333333-3333-4333-8333-333333333333"
  },
  "origin": "https://moon.example",
  "installation_id": "44444444-4444-4444-8444-444444444444",
  "pairwise_subject": "ps_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  "locale": "vi",
  "expires_at": "2026-12-04T02:05:00.000Z"
}
```

After finding a previously saved profile or committing a new one, call
`POST /api/platform/apps/intake/complete` with the same headers and body as
verification. The provider must supply the same opaque token on retries. A
successful attestation returns this response. The provider adds `"state":"complete"`
for its client-facing response.

```json
{
  "profile": "atum.app-intake-direct/1",
  "binding": {
    "app_version_id": "11111111-1111-4111-8111-111111111111",
    "initiation_id": "22222222-2222-4222-8222-222222222222",
    "link_epoch": 3,
    "session_id": "33333333-3333-4333-8333-333333333333"
  },
  "receipt": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA"
}
```

Both calls return 200 on success, 400 `invalid_request` for an invalid body,
401 `app_credential_invalid` for an invalid credential, 403
`intake_authority_invalid` for a wrong app, stale link, expired token or
withdrawn authority, and 503 `temporarily_unavailable` for a server failure.
While a registration is changing, intake reads and mutations that encounter
an authority lock return 503 `temporarily_unavailable` with `Retry-After: 1`.
Retry with the same inputs. A completed version withdrawal refuses stale
authority.
A refusal exposes no subject. The completion call rechecks the same authority
as verification. If authority changes across the provider's local write and
attestation, Atum refuses the attestation. The provider reconciles any saved
profile using a fresh authorized request for that same pairwise subject.

### Native client calls to the provider and receipt redemption

Use `Authorization: Bearer <intake token>` on GET and POST at the exact
`/api/atum/native-intake/v1` path. Field identifiers are lowercase names of
1–64 characters (letters, digits and underscore, starting with a letter),
unique within the form. Field types are `text`, `date`, `time`, and `select`.
A form declares at most 32 fields. Each select has 1–64 unique values.
Labels, including option labels, are strings in the requested locale. Dates and
times use `YYYY-MM-DD` and `HH:mm`. Labels have at most 1,000 Unicode scalars,
option values and submitted strings at most 512. Provider bodies are bounded
to 128 KiB. A schema change uses a new opaque `schema_revision`. An invalid
submission returns 400 with `profile`, `binding`, `state:"invalid"` and
`field` set to a declared field identifier or null for a general rejection.
For a stale schema return 409 with the current `state=form` response.
A rejection does not echo submitted values.

Post the provider's `profile`, `binding`, and `receipt` to
`POST /api/matrix/v1/apps/moon/bot/intake/complete` with the Atum account
bearer and without the provider-only `state` field. A 200 echoes the profile
and binding and includes `"room_id":"!example:atumplatform.com"`. If the
canonical room has yet to be bound, Atum returns HTTP 409
`{"error":"room_pending"}`. Keep the receipt and binding and finish the
existing Start-chat flow for that app. Use a fresh Start request UUID for each
new Start attempt. Reuse that UUID for ambiguous results and for the room
binding continuation. If Start definitively returns `state:"unavailable"`,
use a fresh Start UUID on the next attempt and keep the same intake receipt.
Retry redemption when Start returns `ready`. A receipt can be replayed
for 30 minutes after attestation while ownership, consent, registration and the
link remain current. The maintenance sweep keeps retry state for 30 minutes
past the later of grant or receipt expiry. A refreshed grant can recover a
still-current receipt. If the receipt expired, the provider attests the
saved profile again. A successful redemption pins the room for that attempt.

The negotiated direct path must stop on a refusal. Once the approved direct
version is active, the legacy intake routes refuse before reading answers.
Matrix and browser legacy routes return HTTP 409
`{"error":"direct_intake_required","action":"upgrade_client"}`. The desktop
legacy route returns HTTP 409 with `error.code:"feature_unavailable"` and
`error.details` containing `reason:"direct_intake_required"` and
`action:"upgrade_client"`. Relay requests still preparing their upstream
call recheck the approved runtime before dispatch.
Promote a direct registration only after the target native builds and provider
endpoints support the exchange. Andy and Skinexa keep their existing no-form
setup and require no intake request.

See [fixtures.json](fixtures.json) for the exchange, two Moon schema revisions
and a different test registration's localized fields. The Moon fields mirror
the current registration's field kinds. The fixtures use synthetic values and
illustrative labels and required flags.

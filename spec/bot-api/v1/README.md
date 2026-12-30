# Atum Bot API contract v1.1

Status: **frozen implementation contract**

Protocol: `atum.bot-api/1.1`

Public origin: `https://api.atumplatform.com`
Normative mirror: `@atum/protocol/bot-api` 0.7.46

Version allocation: main is 0.7.42 and billing PR #698 owns 0.7.45, so the assembled Bot API mirror
uses 0.7.46. The local 0.7.43/0.7.44 Bot API draft mirrors are superseded and were not published.

This is a deliberately bounded, Telegram-shaped API for Atum application bots. The words MUST,
MUST NOT, SHOULD and MAY are normative.

## 1. Scope and invariants

V1.1 is DM-only and supports text plus one image. It never exports Atum memory, implicit room
history, another room message, raw Matrix identifiers, credentials or MAS subjects. A reply may
include one non-recursive `reply_to_message` only when the target already has a public `message_id`
for the same bot and chat; otherwise it is omitted. Apps own account creation, payments, retention
and durable deduplication.

Shell authenticates and reserves public calls. Private `atum.bot_api_*` SQL functions own IDs,
uniqueness, token buckets, queues, leases and fences. The existing bot host owns Matrix `/sync`,
decryption, publication, webhook delivery and media. The only v1 Matrix ingress is `client_sync`.
A per-app `transport_mode` (`legacy_turn|bot_api`) is read atomically at admission. Legacy admission
carries no Update or payload. In-flight work finishes in the mode recorded on its admission.
Operators change that flag only through the audited `bot_api_operator_set_mode` RPC and the cutover
runbook; callers and hosts cannot select an `app_id` or transport mode.

The bot's stable pairwise principal key is the literal `bot:<bot_id UUID>`. Person keys are stable
internal principal UUIDs and group keys are canonical room UUIDs. Public numeric IDs are independent
CSPRNG draws in the 52-bit range with unique-constraint retry, never counters, hashes or truncations.
Person and bot IDs share one collision domain; groups use its negative form. Usernames are independent
random values. `file_id` and `file_unique_id` are independent random values per `(bot,file)`.
Display name and locale remain weakly linkable by design; empty display name becomes `Atum user`,
never an mxid localpart.

## 2. HTTP, authentication and wire rules

Canonical methods are JSON `POST /bot<TOKEN>/<method>`. Only `getMe` and `getWebhookInfo` also accept
GET. Files use either compatible `GET /file/bot<TOKEN>/<file_path>` or preferred capability route
`GET /file/<file_path>` without a token. `file_path` has at least 128 random bits, is bot/chat scoped,
and remains valid for at least one hour and no longer than its declared retention.

POST requires `Content-Type: application/json`; malformed or other bodies return `400 Bad Request:
invalid JSON`. Method names are case-sensitive. Auth happens before method, body or chat probing.
Success is `{ok:true,result}`. Failure is `{ok:false,error_code,description,parameters?}` with the same
HTTP status. Unknown fields fail except the documented no-op send fields `disable_notification`,
`protect_content`, `allow_sending_without_reply`, and `link_preview_options`. Generic unexpected
failure is `500 Internal Server Error` with no internal details.

A token is `atum_<12 alphanumeric key id>_<43 base64url characters>`. The full token has 256 random
secret bits. Store SHA-256 of the **full token string** and compare in constant time; a credential
maps to exactly one `app_id` and `bot_id`. Rotation overlaps the new key with only the named
predecessor for at most 24 hours; other live keys are unchanged. Failed lookups are DB-rate-limited
without an `app_id`: always by key id, and by source IP when the Shell has a trusted edge address. Platform-edge paths may log tokens before app
code: use a dedicated host, minimize access-log retention, revoke exposed tokens within minutes, and
alert on new egress or webhook-host changes. A configured webhook-host allow-list is recommended.

## 3. Public methods

| Method | Request / result |
|---|---|
| `getMe` | empty / bot `User` |
| `setWebhook` | `url,secret_token?,allowed_updates:['message'],drop_pending_updates?,max_connections?:1..8` / `true`; empty URL removes it and needs no secret |
| `deleteWebhook` | `drop_pending_updates?` / `true` |
| `getWebhookInfo` | empty / Telegram-shaped info; may include `max_connections` and `ip_address`, never the secret |
| `sendMessage` | `chat_id,text,parse_mode?,reply_to_message_id?,disable_web_page_preview?,reply_markup?` / reserved `Message` |
| `sendPhoto` | same plus public HTTPS `photo` URL and optional `caption` / reserved `Message` |
| `getFile` | `file_id` / `File` |
| `sendChatAction` | `chat_id,action:'typing'` / `true` |

`chat_id` accepts a JSON number or decimal-integer string. Non-numeric strings receive `chat not
found`. `sendPhoto` does not accept multipart or prior `file_id`. Shell synchronously fetches the
remote URL with the SSRF rules in §8, verifies/normalizes the image, strips EXIF/XMP/GPS, and only
then reserves. Images are JPEG/PNG/WebP, at most 10 MiB and 40 MP.

`sendMessage` and `sendPhoto` succeed when an outbox row and public `Message` are durably reserved,
not when Matrix publication finishes. Ordered publish, stable transaction id, uncertain-send
read-back and reconciliation are private host work. Failure after reservation is surfaced only by
later access revocation. Optional `X-Atum-Idempotency-Key` matches `[A-Za-z0-9:_-]{1,128}` and is
retained 24 hours. Its digest is computed over canonical parsed fields, not raw JSON bytes. Repeating
the same key and fields, including while unresolved, returns the same reserved `Message`; different
fields return `409 Conflict: idempotency key reused`. Chunked apps SHOULD use `<update_id>:<n>`.

Default send limits are Telegram-like and database-owned: 30 messages per second per bot, three
messages in an immediate per-chat burst followed by one token refilled per second, and a 20-message
rolling-minute ceiling per chat. `sendChatAction` has
an independent one-per-three-seconds per-chat bucket and pending duplicate `typing` actions
coalesce. Every refusal carries `retry_after`.

Unknown methods and all editing, deletion, media groups, documents/audio/video, polling, payments,
commands, memberships and groups return `400 Bad Request: unsupported_method: <name>`.
`answerCallbackQuery` is not supported. `callback_data`, `web_app`, `login_url`, reply keyboards and
native keyboard types return `400 Bad Request: unsupported_button_type: <type>`. URL buttons are
rendered as labelled links in Matrix `formatted_body`; fragments are allowed. Andy is text-only.

## 4. Objects, ordering and first contact

`Update` contains exactly `update_id` and `message`. `Message` contains public per-chat id, original
Unix timestamp, chat, sender and text or ascending photo sizes, optional caption and one bounded
reply. Inbound `entities`, `caption_entities`, filenames and callbacks do not exist in v1.1.
Ordering is only within `(bot,chat)`. Gaps and cross-chat reordering are normal; apps dedupe the set
of `(bot instance,update_id)`, never a global high-water mark. The original `message.date` lets an app
discard stale work after an outage.

On first canonical DM creation and every explicit client Start action, Atum admits one synthetic
`/start` or `/start <payload>` message. Payload is `[A-Za-z0-9_-]{1,64}` and admission is idempotent
per start-request id.

## 5. Matrix-to-Update derivation and formatting

For an addressed verified DM event, the host reads only that event and, for eligibility only, its
explicit reply target. It removes Matrix legacy reply fallback lines and `<mx-reply>`, converts pills
and matrix.to permalinks to visible display text, ignores `m.replace` edits, and never exports thread
history. An image `body` is a filename when it differs from `filename`; in that case it is not a
caption. Inbound text over 4096 UTF-16 units or caption over 1024 yields a private limit notice and no
Update. Unsupported kinds may get a private text/photo-only notice.

For an inbound image the host computes MIME, byte size and SHA-256 over the verified decrypted bytes,
requests a fresh slug-scoped `ingress/photo-upload` capability, and PUTs the bytes directly to the
private `atum-messaging-v1` bucket. It then supplies only ascending
`photo:[{object_ref,sha256,mime,width,height,size}]` beside the draft (the last entry is the largest).
Shell re-downloads each app-prefixed object, checks its ten-minute Atum capability deadline, MIME,
magic bytes, size and SHA-256, then passes the same descriptors to SQL. No `mxc://` value or photo
bytes cross the bridge JSON boundary. Admission validates all entries and atomically registers their
SQL-generated `file_id`, `file_unique_id`, capability path and owning chat before exposing the public
photo array.

Omitted `parse_mode` is plain. `Markdown`, `MarkdownV2` and `HTML` accept Telegram's constructs used
by Moon and Andy: emphasis, underline, strike, spoiler, blockquote, code/pre and `http:`, `https:` or
`mailto:` links. They degrade safely to Matrix HTML. Mentions, `tg://` and `tg-emoji` are rejected;
raw HTML is never passed through. Malformed syntax returns `can't parse entities`; unknown modes
return `unsupported parse_mode`. The 4096/1024 limits are checked after parsing. The normative 20+
examples are in the conformance file.

## 6. Webhook delivery

Requests use `Content-Type: application/json`, a stable `User-Agent: AtumBotAPI/1.1`, exact
`Content-Length`, `X-Telegram-Bot-Api-Secret-Token`, and the exact reserved body. Any 2xx accepts it.
The app MUST durably dedupe and enqueue before ACK and before chargeable work.

One lowest non-terminal update per `(bot,chat)` is claimable; only one unexpired lease exists for
that lane. Up to eight chats run concurrently. The webhook secret is plaintext UTF-8 in the private,
RLS-fenced table, reachable only through service-role RPCs; v1.1 applies no app-layer encryption.
Claim includes endpoint, secret, exact body,
digest, epoch, owner, fence, expiry and attempt. A stale completion is `bot_api_lease_lost`.

Retryable failures use jittered 1s, 5s, 30s, 2m and 10m delays, capped at 10m during the first two
hours and 30m afterward. Bounded `Retry-After` is honored, but from attempt five onward it may only
lengthen, never shorten, the ladder delay; without `Retry-After`, the ladder's normal jitter remains.
Continuous retryable failure of a lane's
head reaches `terminal_not_received` at two hours and unblocks that chat. HTTP 404, 405, 3xx, 401,
403 and 410 pause the endpoint and preserve backlog. HTTP 400, 413, 415 and 422 dead-letter only after
at least five attempts spanning at least ten minutes. Other 4xx/5xx/network failures retry. Malformed
internal payloads quarantine. `setWebhook` (same URL allowed), any successful delivery, or operator
action clears pause/backoff and makes eligible work immediate. Drop and replay are explicit audited
operator actions; replay retains `update_id`.

## 7. Private SQL RPC contract

These exact names are authoritative. Requests/responses are mirrored in `bot-api.ts`; every error is
one of `BotApiRpcErrorCodeSchema` and maps to the public matrix in §9.

| Function | v1.1 signature / return |
|---|---|
| `atum.bot_api_app_register` | `(p_app uuid) -> {app_id,bot_id,mode}` |
| `atum.bot_api_token_put` | `(p_app,p_key_id,p_digest,p_expires_at,p_predecessor_key_id,p_revoke_predecessor_at) -> credential`; predecessor null means issue, while a named predecessor is revoked immediately when its time is null or after the bounded overlap when set |
| `atum.bot_api_token_authenticate` | `(p_key_id,p_digest) -> {app_id,bot_id,key_id,access_epoch}` |
| `atum.bot_api_token_revoke` | `(p_app,p_key_id) -> boolean` |
| `atum.bot_api_pairwise_id` | `(p_app,p_kind,p_principal_ref) -> bigint`; CSPRNG and bot key rule in §1 |
| `atum.bot_api_ingress_admit` | `(p_app,p_source_transport,p_room_ref,p_event_ref,p_source_kind,p_admitted_room_ref,p_draft jsonb) -> {admission_id,app_id,bot_id,mode,update|null,duplicate}`; display name is trimmed/control-stripped/64 characters and photo draft is ascending `[{object_ref,sha256,mime,width,height,size}]` |
| `atum.bot_api_webhook_info` | `(p_app) -> {config_epoch,info}` where `info` is Telegram-shaped and never contains the secret |
| `atum.bot_api_webhook_set` | `(p_app,p_expected_epoch,p_url,p_secret_token,p_allowed_updates,p_drop_pending,p_max_connections) -> {config_epoch,dropped,resumed}` |
| `atum.bot_api_webhook_claim` | `(p_app,p_lease_owner,p_limit) -> lease[]` with endpoint, secret and exact body |
| `atum.bot_api_webhook_complete` | `(p_app,p_delivery,p_lease_owner,p_lease_fence,p_config_epoch,p_outcome,p_retry_at,p_reason,p_http_status) -> {state,update_id}` |
| `atum.bot_api_chat_resolve` | `(p_app,p_chat_id) -> {app_id,bot_id,chat_id,room_ref,device_generation}`; unknown/wrong-app chat is indistinguishable and unpublished device state is transient |
| `atum.bot_api_outbound_reserve` | `(p_app,p_bot_id,p_chat_id,p_room_ref,p_method,p_request,p_request_sha256,p_idempotency_key text,p_device_generation) -> reservation`; `sendPhoto` uses normalized `request.photo_sizes=[{object_ref,sha256,mime,width,height,size}]` and SQL registers generated public media atomically |
| `atum.bot_api_outbound_idempotency_lookup` | `(p_app,p_idempotency_key,p_request_sha256) -> reservation|null`; exact replays return before chat resolution, media fetch or send-bucket charge, while a changed digest conflicts |
| `atum.bot_api_outbound_lease` | `(p_app,p_outbound,p_owner) -> full method/request/message/lease claim` |
| `atum.bot_api_outbound_claim` | `(p_app,p_owner,p_limit) -> lease[]`; up to 100 full lease objects, but only the lowest-created non-terminal row in each chat lane is eligible |
| `atum.bot_api_outbound_publish` | `(p_app,p_bot_id,p_outbound,p_owner,p_fence,p_outcome,p_matrix_event_ref) -> {state,message_id?}`; uncertain outcomes retry after 1s, 5s, 30s, 2m and 10m and the eighth uncertain attempt becomes `failed`; chat actions omit `message_id` |
| `atum.bot_api_media_fetch` | `(p_app,p_file_id) -> media+chat`; checks app access epoch, revocation and expiry |
| `atum.bot_api_media_resolve_path` | `(p_file_path) -> media+app+chat`; capability authority checks access epoch, revocation and expiry before returning `object_ref` |
| `atum.bot_api_ratelimit_check` | `(p_app,p_bucket,p_subject,p_cost) -> {allowed,retry_after,remaining}` for `token_api`, `chat_send`, `chat_action`, and `webhook_config` |
| `atum.bot_api_failed_token_ratelimit_check` | `(p_bucket,p_subject,p_cost) -> {allowed,retry_after,remaining}` for `failed_token_key` and `failed_token_ip`; no `app_id` |
| `atum.bot_api_operator_pause` / `_resume` | `(p_app,p_reason) -> {config_epoch,state}` |
| `atum.bot_api_operator_drop` / `_replay` | `(p_app,p_delivery,p_reason) -> {state,update_id}` |
| `atum.bot_api_operator_set_mode` | `(p_app,p_mode,p_reason) -> {app_id,bot_id,mode}`; the only audited transport activation path |
| `atum.bot_api_health` | `(p_app) -> {bot_id,pending_count,oldest_pending_age_s,dead_letter_count,last_2xx_at,endpoint_state}` |
| `atum.bot_api_access_revoke` | `(p_app) -> {app_id,access_epoch,revoked}` |
| `atum.bot_api_prune` | `(p_now,p_limit) -> counts`, including failed-token rows idle for more than one hour |

Exact Update bytes and webhook secrets live in locked-down non-public tables; Update bodies remain
for pending plus at most 24 terminal hours and neither value has application-layer sealing.
`outbound.publish` includes `bot_id`. Host adapter names map as
follows: `ingress/admit` → `atum.bot_api_ingress_admit`; `webhook/claim` →
`atum.bot_api_webhook_claim`; `webhook/complete` → `atum.bot_api_webhook_complete`;
`outbound/claim` → `atum.bot_api_outbound_claim`; targeted recovery lease →
`atum.bot_api_outbound_lease`; `outbound/complete` →
`atum.bot_api_outbound_publish`.

### Host bridge HTTP seam

All six operations are `POST` routes below
`/api/matrix/v1/app-bots/host/bots/<slug>/bot-api/` and use the existing host bearer plus
`X-Atum-Bot-Host` authentication. Shell authenticates that host by reading the existing host
catalog, derives `app_id` from `<slug>`, and verifies that catalog record owns the app. The request
body MUST NOT carry `app_id`, `operation`, or `instance`. The `/bots` catalog record adds
`transport_mode` and `bot_id` from `atum_private.bot_api_apps`.

`ingress/photo-upload` validates JPEG/PNG/WebP, a byte size from 1 through 10 MiB, and lowercase
SHA-256. Shell chooses a fresh app-prefixed path and returns a signed direct-upload URL plus the
Atum acceptance deadline:

```json
{
  "mime": "image/jpeg",
  "size": 4,
  "sha256": "32461d5bd1773012acef0ba15636752949bd7c2ce50f9172159d9f56cf0dd9af"
}
```

```json
{
  "upload_url": "https://project.supabase.co/storage/v1/object/upload/sign/atum-messaging-v1/bot-api-ingress/22222222-2222-4222-8222-222222222222/1792995000_4_32461d5bd1773012acef0ba15636752949bd7c2ce50f9172159d9f56cf0dd9af_0123456789abcdefghijklmnopqrstuv.jpg?token=signed",
  "object_ref": "bot-api-ingress/22222222-2222-4222-8222-222222222222/1792995000_4_32461d5bd1773012acef0ba15636752949bd7c2ce50f9172159d9f56cf0dd9af_0123456789abcdefghijklmnopqrstuv.jpg",
  "expires_at": "2026-10-26T06:10:00.000Z"
}
```

The host PUTs the exact bytes to `upload_url` with `Content-Type` equal to `mime`. Supabase's managed
signed-upload token has a provider-fixed lifetime, so `expires_at` is the stricter Atum capability
fence encoded into `object_ref`: after ten minutes `ingress/admit` refuses that object even if the
provider would still accept a late upload. Such a late object is unreferenced and removed by the
bucket lifecycle.

`ingress/admit` carries no bytes. Its JSON body is limited to 64 KiB; Shell returns HTTP `413` with
`{"error":"request_too_large"}` before any storage read when that limit is exceeded. Photo entries
are ascending by pixel area. The request and response are:

```json
{
  "room_ref": "!private:internal",
  "event_ref": "$event",
  "source_kind": "message",
  "admitted_room_ref": "!private:internal",
  "draft": {
    "sender_principal_ref": "person:internal",
    "display_name": "Ada",
    "timestamp": 1792994400,
    "kind": "photo",
    "caption": "receipt"
  },
  "photo": [{
    "object_ref": "bot-api-ingress/22222222-2222-4222-8222-222222222222/1792995000_4_32461d5bd1773012acef0ba15636752949bd7c2ce50f9172159d9f56cf0dd9af_0123456789abcdefghijklmnopqrstuv.jpg",
    "mime": "image/jpeg",
    "width": 1,
    "height": 1,
    "size": 4,
    "sha256": "32461d5bd1773012acef0ba15636752949bd7c2ce50f9172159d9f56cf0dd9af"
  }]
}
```

```json
{ "duplicate": false, "update_id": 103 }
```

The remaining requests are deliberately smaller than the SQL records because app authority is
slug-derived:

```jsonc
// webhook/claim
{ "owner": "host-a", "limit": 8 }

// webhook/complete
{
  "delivery_id": "66666666-6666-4666-8666-666666666666",
  "lease_owner": "host-a",
  "lease_fence": 19,
  "config_epoch": 7,
  "outcome": "accepted",
  "http_status": 204
}

// outbound/claim
{ "owner": "host-a", "limit": 25 }

// outbound/complete
{
  "bot_id": "22222222-2222-4222-8222-222222222222",
  "outbound_id": "77777777-7777-4777-8777-777777777777",
  "lease_owner": "host-a",
  "lease_fence": 4,
  "outcome": "confirmed",
  "matrix_event_ref": "$published"
}
```

`webhook/claim` returns the authoritative lease array unchanged, including `endpoint`,
`secret_token`, and `exact_body`; `webhook/complete` returns `{state,update_id}`.
`outbound/claim` returns the SQL lease array after Shell sets `request.body` from the stored plain
render and, when present, `request.formatted_body` from stored `rendered.formattedBody`. For
`sendPhoto`, Shell selects the last/largest registered size, rechecks its private object bytes,
then signs that exact object in the private `atum-messaging-v1` bucket for 600 seconds and adds:

```json
{
  "photo": {
    "url": "https://project.supabase.co/storage/v1/object/sign/atum-messaging-v1/bot-api-objects/photo.jpg?token=signed",
    "mime_type": "image/jpeg",
    "file_ref": "mref_0123456789abcdef",
    "width": 1,
    "height": 1,
    "sha256": "32461d5bd1773012acef0ba15636752949bd7c2ce50f9172159d9f56cf0dd9af",
    "size": 4
  }
}
```

Outbound claim never carries inline `bytes_base64`. A missing object or digest/size/MIME mismatch is
deterministic: Shell immediately completes that lease as `failed` and omits it from the claim
response. A signing or storage transport failure remains recoverable and leaves the lease for its
normal retry path.

`outbound/complete` returns `{state,message_id?}`. A definitive SQL rejection deletes the verified
direct-upload objects; an ambiguous SQL transport failure retains them so a committed admission can
never lose its bytes. A duplicate admission also retains its referenced object because it may be the
winner from an earlier response-lost attempt; the 31-day scheduled sweeper collects any unreferenced
retry.

`getFile` still returns the stable public `file_path`. Both the compatible token-bearing download
and preferred tokenless `/file/media/...` capability download reauthorize the path through SQL, then
return HTTP `302` to a new 600-second signed `atum-messaging-v1` URL. Shell never streams those bytes
through its function response; the storage service owns range delivery.

The private-bucket scheduled sweeper MUST delete objects under both `bot-api-objects/` and
`bot-api-ingress/` only after they are strictly older than 31 days. It runs in bounded batches through
the Storage API and skips active delivery references. This is deliberately one day longer than
`bot_api_prune`'s 30-day SQL media/admission window so a live SQL capability is never left pointing
at expired bytes. Production cutover evidence must include the database-backed deployed receipt.

Minimal operator actions are issue/rotate/revoke token, pause/resume endpoint, drop/replay delivery,
audited mode selection, and counts-only health. Health is `{bot_id,pending_count,oldest_pending_age_s,dead_letter_count,
last_2xx_at,endpoint_state}`. No dashboard is part of v1.

## 8. Network and media boundary

Webhook URLs, every delivery, and photo fetch require HTTPS port 443, valid TLS, no userinfo,
fragment or redirects. Reject IP literals, Atum's own origin, and all loopback/private/link-local/
multicast/reserved/metadata/IPv4-mapped IPv6 addresses after every A/AAAA resolution. Bind the socket
to an approved address while preserving SNI. Shell performs remote-photo validation synchronously
before reserve. Public `sendPhoto` by URL remains capped at 10 MiB: Shell fetches and normalizes the
URL server-side, uploads directly to private storage, and returns only the reserved Bot API Message;
uploaded bytes never pass through a response body. Delivered images have EXIF, XMP and GPS stripped
and get a MIME-derived extension. Public Bot API method and download routes allow at most 60 seconds.
Expired files return `400 Bad Request: file is no longer available`.

## 9. Public errors

- Invalid/revoked token: `401 Unauthorized`.
- Permanent block/removal: `403 Forbidden: bot was blocked by the user`; other permanent denial:
  `403 Forbidden: bot cannot access this chat`.
- Transient room/device/membership state: `429` or `503`, never 403 or `chat not found`.
- Unknown and wrong-app chat are indistinguishable: `400 Bad Request: chat not found`.
- Unsupported action: `400 Bad Request: unsupported action: <action>`.
- Inbound `reply_to_message` is best-effort and is emitted only for an earlier inbound message from
  the same person in the same app/chat. V1.1 never exposes the replied-to bot message and never
  recurses a reply object. Public outbound `reply_to_message_id` is syntactically accepted for
  Telegram compatibility but is not resolved to Matrix in v1.1, so it is omitted rather than
  returning `reply message not found`.
- Rate limit: 429 plus `retry_after`; idempotency conflict: 409.

## 10. Informative Moon HMAC login link

Moon may issue an app-owned login URL containing opaque `nonce`, expiry and an HMAC-SHA256 over a
versioned canonical payload binding Moon's bot id and the Atum pairwise `from.id`. Keep the lifetime
at most ten minutes, store the nonce as single-use before creating a session, compare HMAC in constant
time, and reject bot/user/route/expiry mismatch. This is informative and not an Atum identity proof
or shared signing service.

## 11. Deliberately cut from v1

Callbacks and callback transport; signed Atum binding; native keyboards; Application Service state;
cutover epochs/cohorts/choreography; status/outage UI; application-layer sealing; inbound entities;
`sendPhoto` file reuse; GET webhook mutation/getFile; dashboard UI; groups; inbound per-person
throttle; and all callback/native-client work are out. URL buttons remain labelled links in
`formatted_body`.

## 12. v1.1 assembled alignment

### P1 database
- Pairwise allocation is CSPRNG-backed and `bot:<bot_id>` is the only bot principal key.
- `bot_api_ingress_admit` constructs IDs, media and Update atomically from the draft; legacy mode
  stores no Update/payload. Ingress photo arrays use private object refs staged by the §7 bridge.
  Sealed-payload, callback, cutover choreography
  and transport-state machinery do not exist.
- Text idempotency keys, parsed requests, reserved Messages, exact webhook bytes, two-hour terminal
  handling, reset/resume, counts health and audited actions are database-owned.
- The read RPCs in §7 are the only Shell authority for webhook epoch/info, chat room/device binding,
  `file_id` lookup and capability-path lookup. Capability reads recheck expiry, access epoch and
  revocation.
- SQL owns every public media ID. Outbound reserve atomically turns normalized media descriptors
  into public photo sizes; no caller supplies `file_id`, `file_unique_id` or capability path.
- `bot_api_outbound_claim` is the host's normal per-chat-head batch path, with bounded retry/backoff.
  Targeted
  `bot_api_outbound_lease` remains for recovery/diagnostics.
- Failed-token buckets take no app id. Named rotation changes only its named predecessor. Send
  buckets enforce the documented 30/s bot, three-message chat burst followed by 1/s refill, and
  20/min chat defaults.
- There is no cohort/choreography machinery. Operators use the audited
  `bot_api_operator_set_mode` action for the per-app `transport_mode` flag.

### P2 Shell
- Authentication uses `bot_api_token_authenticate`; a failed lookup consumes the key-id bucket and,
  when the trusted edge provides it, the client-IP bucket. Successful calls use the app buckets.
- Webhook mutation reads the current epoch, sends the plaintext UTF-8 secret to the private
  service-role RPC, and `getWebhookInfo` uses the secret-free read RPC. No AES-GCM seam remains.
- Exact idempotency replays return before chat resolution and rate charging. New sends resolve chat
  room/device authority and charge the method-specific SQL bucket before any remote photo fetch.
  Shell then fetches, SSRF-checks, normalizes and strips remote photos, uploads private bytes under
  an internal object reference, and passes only the normalized descriptor to `outbound_reserve`;
  duplicate/failing reserves remove the upload.
- `getFile`, compatible token file URLs and tokenless capability URLs all reauthorize through SQL
  before private storage download. JSON/headers/HTTP negatives, decimal chat ids, period-capable
  paths, relaxed idempotency and minimal operator/health schemas remain enforced.
- `sendMessage`/`sendPhoto` return the database-reserved Message immediately, independent of Matrix
  publication.

### H1 bot host
- Use exactly the slug-scoped, host-authenticated bridge paths and JSON bodies in §7:
  `ingress/admit`, `webhook/claim`, `webhook/complete`, `outbound/claim`, `outbound/complete`.
- Claim webhook endpoint + secret + exact body; claim outbound method + request + lease fields;
  include bot id on publish; keep uncertain-send read-back internal. Remove callback/cutover/status
  wrappers, AS enums, sealing and host-side remote URL fetch.
- Apply reply stripping/pill replacement/edit ignore/start synthesis and DM-only gates.

### D1 desktop/client
- Remove callback/native-keyboard/status work. Render URL metadata as labelled links in
  `formatted_body`; keep failure non-destructive. No second chat surface.

### M1 Moon
- Use base URL/token/webhook secret and relaxed `<update_id>:<n>` idempotency keys; dedupe as a set.
- Replace `web_app` with URL login links using the informative HMAC recipe; remove callback use.
- Stop logging token-bearing legacy file URLs and prefer capability file URLs. Groups remain off.

### A1 Andy
- Text-only DM integration; use webhook secret, durable dedupe, reserved-success semantics and
  relaxed idempotency keys. Remove photo/callback/native keyboard assumptions.

### S1 Skinexa
- DM-only text/photo integration against the public schemas; use webhook secret, dedupe set and
  capability file URLs. No signed binding, callbacks, native keyboard or group work.

Any cross-lane field change requires a new contract revision. Consumers pin 0.7.46 and run the
conformance vectors.

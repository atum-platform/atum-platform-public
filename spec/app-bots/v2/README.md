# Guest-capable direct app bots — Phase 0 contract

Status: frozen Phase 0 dependency contract, 2026-10-20. This is the additive
successor to frozen `spec/app-bots/v1`; it does not edit or widen v1 wire bytes.
It implements the final authority adjudication in the approved Skinexa plan.

This pack is source-only. It activates no bot, app version, launch endpoint,
migration, provider, Matrix account, credential, hosted resource, or production
flag. Direct provider requests are authenticated by the existing dedicated
HTTPS bearer credential. A canonical SHA-256 is a fingerprint, not a signature.

## 1. Wire and registration

`atum.turn-memory/2` is the v1 object with `profile` changed to `/2` and a
strict discriminated `subject`:

- guest: the four v1 subject fields plus `authority: "guest"`; `link_epoch` is
  forbidden;
- linked: the four v1 subject fields plus `authority: "linked"` and integer
  `link_epoch` in `1..2147483647`.

No consent timestamp, principal, account id, Matrix id, launch id, quota key or
provider app-user id enters these bytes. `guest_consent_at` is platform-only.
The TypeScript authority is `TurnMemoryV2RequestSchema`; v1 remains
`TurnMemoryRequestSchema` and rejects every v2 field.

`atum.app-bot-status/1` gains `guest: {enabled,state}`. State is `unsupported`
only when the flag is off; otherwise `start_required`, `ready`, `linked`, or
`unavailable`. `ready` means G succeeds now. `linked` means the linked path has
authority and guest mode does not. Unknown/inconsistent authority is
`unavailable`, never a fabricated empty or ready state.

An app-bot catalog item has two additive fields. Missing fields mean
`guest_enabled=false` and `direct_profile="atum.turn-memory/1"`. The only valid
guest combination is `true` plus `atum.turn-memory/2`; v2 with the flag off and
the flag on with v1 are invalid. Skinexa's candidate is default-paused. Its
canonical origin and immutable approved version/digest must come from deployment
evidence, never a guessed fixture value.

## 2. Exact derivations

`K` is the existing 32-byte server-only app-bot conversation key. `uuid8` is
unchanged: HMAC-SHA256 over UTF-8, first 16 bytes, UUID version nibble 8 and RFC
variant bits, lower-case formatting. Every concatenation below has exactly one
LF (`0x0a`) between fields and no leading or trailing LF. UUIDs are lower-case
canonical text; an epoch is base-10 with no sign or leading zero.

```text
guest message =
  "atum.app-bot.dm-guest/2\n" + app_id + "\n" + principal + "\n" +
  installation_id + "\n" + guest_consent_at_text

linked message =
  "atum.app-bot.dm-linked/2\n" + app_id + "\n" + principal + "\n" +
  installation_id + "\n" + link_epoch
```

`guest_consent_at_text` is the exact PostgreSQL instant rendered in UTC as
`YYYY-MM-DDTHH:MM:SS.ffffffZ`, always six fractional digits. SQL must use
`to_char(value at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')`.
JavaScript must treat it as opaque text. It must never pass through `Date`,
whose millisecond precision would merge distinct reconsents.

The v1 message remains exactly
`"atum.app-bot.dm/1\n" + app_id + "\n" + principal`; Moon and Andy keep their
conversation ids and request bytes. Fixed HMAC and canonical fingerprint bytes
are in `fixtures/derivation-vectors.json`. The v2 metadata fingerprint includes
`subject.authority` and includes `subject.link_epoch` only for linked authority.
It does not include consent time directly because the derived conversation id
already binds the exact microseconds and the platform row separately freezes
and revalidates `guest_consent_at`.

## 3. Storage delta owned by Lane P

Lane P authors one allocated forward migration; Phase 0 allocates no number.
The migration adds, without rewriting old rows:

- `atum_private.app_bots.guest_enabled boolean not null default false` and widens
  `direct_profile` to v1 or v2 with a CHECK enforcing
  `guest_enabled = (direct_profile='atum.turn-memory/2')`;
- nullable `authority` and `guest_consent_at timestamptz` on
  `atum_private.app_bot_turns`; v2 rows require exactly guest/null epoch/non-null
  consent or linked/positive epoch/null consent. Non-v2 rows require both new
  columns null. Widen the direct-room profile check to v1 or v2; group remains
  exactly `atum.turn-room/1`;
- nullable `guest_consent_at timestamptz` on `atum.app_launch_codes`, permitted
  only when the existing `link_state='shadow'`; linked launch rows keep it null;
- outcome codes `guest_limit_reached` and `quota_unavailable` in the existing
  turn outcome constraint.

The turn immutability trigger must include both new turn columns. The grant
projection includes `authority` and `guest_consent_at` for the bot host, but the
host sends only the v2 subject fields to the provider. Do not add a guest table,
guest generation, guest lifecycle event, session-family table or signed direct
turn format.

## 4. Consent and deliberate identity preparation

The existing `app_bot_consent(uuid,text,integer,text)` signature and route stay.
For `guest_enabled=false`, preserve the current 0185 upsert byte-for-byte.
For `guest_enabled=true`, under the existing owner/app transaction:

1. reject a stale disclosure version;
2. on absent row, insert with `accepted_at=clock_timestamp()`;
3. on active same-version row, update locale if requested but preserve the
   exact `accepted_at`;
4. on a revoked row or version change, set
   `accepted_at=greatest(clock_timestamp(), old.accepted_at + interval '1 microsecond')`
   and clear `revoked_at`;
5. call `atum.matrix_app_installation(principal,app)` before commit and require
   its returned row to be active. This is deliberate Start/Resume, not listing
   or validation. Any failure rolls consent back.

`start_guest` and `resume_guest` both use the existing consent POST. Repeating
Resume on current active consent is idempotent. `revoke_guest` uses its existing
DELETE and leaves the stable active installation/quota identity intact.

Every successful disconnect of a guest-enabled app revokes active app-bot
consent in the same `matrix_member_disconnect_app_account` transaction. Put the
revoke after owner validation/identity locking but before any no-installation or
no-link early return. It is gated by `app_bots.guest_enabled`, so Moon/Andy keep
their behavior. A later explicit Start/Resume advances consent microseconds.

## 5. Predicate G and read-only validation

The exact private helper signature is:

```sql
atum_private.app_bot_guest_authority_is_current(
  principal uuid, app uuid, app_version uuid, installation uuid,
  subject_token text, guest_consent_at timestamptz
) returns boolean
```

It is read-only and callable only from security-definer platform functions. It
returns true only when all of these rows can be shared-locked in one statement
transaction:

1. app is active, `active_version_id` equals the artifact version, and that
   version is approved and conformance-passed;
2. bot is guest-enabled, v2, and active (or acceptance for this principal);
3. consent is active, current disclosure version, and `accepted_at` equals the
   frozen timestamp by PostgreSQL equality;
4. final `matrix_app_connection_state` is `never_linked` or `unlinked`;
5. the named installation belongs to the same principal/app, is active, and its
   primary active subject has the frozen subject token.

The reference implementation is `lane-p-reference.sql`. Validation must never
call `matrix_app_installation` or any create/resolve helper. Revoked
installations are refused, never revived.

## 6. Native admission and attempt boundary

`app_bot_turn_begin` keeps every existing host, person, version, event, room,
rate-limit and consent check. Groups and all v1 bots keep the linked path.
For a v2 direct turn only:

- linked state and ready lifecycle produce `authority=linked`, positive current
  epoch and no guest consent;
- `never_linked` or `unlinked` may produce `authority=guest` only after G. Read
  the already-prepared installation; do not create it. Freeze the consent's
  exact `accepted_at`, subject, app version and installation;
- derive the conversation with section 2; memory context remains the existing
  per-turn v1 derivation; fingerprint with the v2 helper;
- any other state returns the existing setup/unavailable outcome before a
  provider request.

`app_bot_turn_attempt_begin` calls G while holding the turn row before inserting
every guest `execution` or `retrieval` attempt. When false it returns
`{attempt:null,state:"refused",outcome:"needs_setup"}` and inserts no attempt.
For a not-yet-terminal execution row it also freezes `state='refused'` and
`outcome_code='needs_setup'`. For a completed reply awaiting canonical
retrieval, preserve the immutable completed receipt/reply evidence and return
the same refusal without changing `outcome_code='reply'`. Lane C must recognize
the null-attempt refusal before its integer-attempt assertion. No provider call
occurs in either case.

An attempt transaction that wins its check before a concurrent revoke may run
until the existing 285-second dispatch deadline. Nothing promises cancellation
of already-started remote effects. No execution, retry, or retrieval attempt can
begin after revocation commits.

## 7. Guest launch and browser checks

`matrix_issue_app_launch_code_for_version` keeps its exact version/route/origin,
eligibility, signer and owner checks. The owned issuer gains a guest branch for
Matrix principals only. It reads the active installation and current consent,
requires G, stores exact `guest_consent_at`, and emits the existing signed
`atum.app-launch/1` shadow subject. It must not call the identity resolver.
`unlinked` is allowed only through this G branch. Linked issuance is unchanged.

Redemption must recheck G for a guest shadow code before consuming it. Existing
idempotency, single-use signing, owner/app/version/route checks remain.
`app_launch_session_authorized(app,launch)` rechecks G for guest shadow codes;
linked and non-guest shadow behavior stays unchanged.

The existing `guard_connected_app_launch` trigger must gain the same guest
shadow exception: it accepts a Matrix-principal shadow row only when the row's
frozen consent and installation satisfy G. The final 0136 redemption body must
route guest shadow rows exclusively through G; they do not pass its existing
`connection_required=false`, `never_linked`, or linked-readiness clauses.

The existing `/api/platform/apps/launch/session` interface is frozen:

```json
{"profile":"atum.app-launch-session/1","launch_id":"<uuid>"}
{"profile":"atum.app-launch-session/1","authorized":true}
```

The app id comes only from the database-backed `launch.redeem` bearer
credential. False is HTTP 200; database/authority uncertainty is HTTP 503.
The provider calls it on page load and immediately before every generation,
with no positive cache. Its Atum-managed guest cookie contains `launch_id`,
expires within 3600 seconds, and never becomes a public guest identity inside
the embedded Atum surface. Public standalone Skinexa guest behavior is outside
this contract and unchanged.

## 8. Receipt, quota, retrieval and actions

Lane X owns one receipt per `turn_id` plus immutable request hash. Conditional
transitions are `received -> charging -> started -> completed`, with terminal
`refused_before_execution` or `outcome_unknown`. One caller can acquire
charging. A same-id/different-hash request is `turn_conflict`.

The charging winner uses the provider's INCR+EXPIRE variant with key
`anon_chat:atum:{stableGuestUserId}` and fails closed. Unknown increment,
Redis absence/error, or an expired charging lease terminates as
`quota_unavailable`; it never charges again or executes. A conservative lost
slot is accepted. Above-limit becomes `guest_limit_reached`. Live charging or
started duplicates are `busy`. Expired started without a stored reply is
`outcome_unknown` and never executes again. Completed duplicates and retrieval
return the stored canonical reply without model/tool work or another charge.
Linked requests bypass only guest quota, never receipt deduplication.

Canonical client mappings are frozen in `fixtures/phase0-contract.json`:

- `guest_limit_reached` -> `connect_account` for Skinexa;
- `quota_unavailable` -> temporary `retry_later`, never login advice;
- `busy` -> wait;
- `outcome_unknown` -> explicit no-auto-retry acknowledgement.

All four set `auto_redispatch=false`. Canonical retrieval is advertised only
after completed-receipt conformance; it cannot reconstruct an unstored reply.

## 9. Handoff ownership

- X owns provider mapping/quota/receipts/threads/browser session enforcement.
- P owns the forward migration and every platform authority function,
  projection, candidate registration and inactive provisioning template.
- C owns bot-host v2 serialization and the desktop catalog/setup/action/context
  boundary. Placeholder files remain Lane R's ownership until assembly.

No lane may silently change these fixtures. Integrated acceptance—not this
pack—proves real HTTP, persistence, signature verification and UI behavior.

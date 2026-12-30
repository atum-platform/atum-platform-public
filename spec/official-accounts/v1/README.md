# Official accounts v1 (`atum.official-accounts/1`)

Status: build contract, 2026-10-05, for desktop 0.18.2 and the platform deploy before it;
amended 2026-10-21 (optional Founder roster presentation, presentation only).
Canonical schema: `packages/protocol/src/official-accounts.ts`, package
`@atum/protocol@0.7.23`. Storage: migration `0187_account_verification.sql`. Operations:
`docs/operations/matrix-domain-authority.md`, "Official accounts and the Founder (0187)".

It answers two questions for every desktop: which accounts Atum vouches for, and which one
is the Founder. It builds the ID review's F1 to F4
(`docs/reviews/2026-09-29-id-provider-founder-g2-00g.md`); F5, the Atum updates channel, is
the next revision (last section).

## The owner's decisions

From 2026-09-29 (atum-app `docs/plans/2026-09-29-founder-chat.md`, launch checklist rows
G2-09, G2-09·ID, G2-21, G7-04), as amended on 2026-10-05:

- Support is a Founder chat on every account. The Founder is its own account, which the owner
  signs in to; the owner's personal account stays separate.
- The Founder's account is an ordinary person's account with an opaque Matrix ID
  (`@user-<32 hex>`), display name **Founder**, the raven avatar, and the public handle
  `founder`, assigned by an operator exception in the alias directory (0154). No personal name
  or address appears anywhere public.
- Verification tiers:
  - **official**, the filled mark: accounts Atum runs (the Founder; later Support) and Atum's
    own apps;
  - **verified**, the hollow mark: later, accounts and apps Atum has verified but does not run;
  - **unverified**: no mark.
- A mark follows the configured account only, never a display name, handle, room name or
  avatar. A look-alike gets no mark.

## Ownership

| Party | Owns |
| --- | --- |
| Platform (`apps/shell`, `supabase`) | the tiers and the Founder role (0187), their operator writes and audit, this endpoint |
| Contract (this README, `packages/protocol`) | the wire shape and the consumer rules |
| Desktop (atum-app `apps/desktop`) | reading this in main, drawing the marks, creating the Founder chat |

## Endpoint

`GET /api/matrix/v1/official-accounts`

- **Authentication:** the MAS native domain access token, exactly as `/me` and `/apps` (the
  existing native client ID, `openid` scope, active, type, expiry, not-before and issuer
  checks). Matrix SDK tokens, ID tokens and browser sessions cannot authorize it.
- **Native only.** A request with an `Origin`, a `Cookie` or an `x-atum-principal` header is
  refused with 403 before its token is read. There is no browser (`/api/matrix/web/v1`) route.
- **Request:** `GET`, an empty body, and no query parameters. Anything else is 400.
- **Gate:** `ATUM_MATRIX_OFFICIAL_ACCOUNTS_ENABLED=true` in the shell's environment; any other
  value answers 503, after authentication. It is off by default.

### 200

```json
{"profile": "atum.official-accounts/1",
 "founder": {"user_id": "@user-0123456789abcdef0123456789abcdef:atumplatform.com"},
 "accounts": [{"user_id": "@user-0123456789abcdef0123456789abcdef:atumplatform.com",
               "tier": "official", "role": "founder", "handle": "founder"}]}
```

| Field | Value |
| --- | --- |
| `profile` | exactly `atum.official-accounts/1` |
| `founder` | `{"user_id": <Matrix user ID>}`, or `null` when no Founder is configured, the configured one is suspended, or their Matrix ID is not recorded |
| `accounts[]` | at most 64 rows |
| `accounts[].user_id` | the person's Matrix user ID, in the grammar 0177 records: `^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$`, at most 1024 characters |
| `accounts[].tier` | `official` or `verified` |
| `accounts[].role` | `founder` or `null` |
| `accounts[].handle` | the account's assigned public handle (`^[a-z][a-z0-9_]{2,31}$`, 0154), or `null` |
| `accounts[].roster_default` | optional presentation (amendment 2026-10-21): effective owner-scoped default placement; absent on an older producer |
| `accounts[].roster_order` | optional presentation: effective order, `0..2147483647` |
| `accounts[].roster_state` | optional closed `available` or `coming_soon`; presentation only |

Content rules:

- Only accounts whose principal is an active person with a recorded Matrix ID (0177) are
  listed. A suspended account drops out at once and comes back when reinstated.
- At most 64 rows, ordered by tier (`official` first), then by `user_id` in byte order. If a
  Founder is named, their row is always among them.
- `founder` is not null exactly when one row has the role `founder`. That row has the same
  `user_id` and the tier `official`, and no other row has a role.
- An answer never contains a principal UUID, an email address, a MAS user ID or an issuer.
- Roster presentation (amendment 2026-10-21) is additive and optional. Today it is emitted on the
  Founder row only, resolved from the same authenticated owner's effective audience in migration
  0271. It moves no identity: `user_id`, `tier`, `role` and `handle` stay the only trust authority,
  and the `founder` wrapper stays exactly `{"user_id": …}`. It grants no chat, room, consent or
  launch operation. A malformed roster value makes the answer unavailable (503), never partial.
- Headers: `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`,
  `Referrer-Policy: no-referrer`.

### Errors

The existing envelope `{"error": "matrix_<status>"}`, nothing else:

| Status | When |
| --- | --- |
| 400 | a method other than GET, a query parameter, or a body |
| 401 | a missing, malformed, inactive or foreign token |
| 403 | an `Origin`, `Cookie` or `x-atum-principal` header; the caller's account is not active |
| 429 | more than 120 reads in one fixed hour by one signed-in person; `Retry-After` gives the seconds to the next hour. A refused read is not counted |
| 503 | the gate is off, configuration is missing, the database is unavailable, or its answer breaks this contract (never a partial list) |

## Consumer rules

1. Refuse an answer with any other `profile`.
2. Ignore unknown optional fields at every level. The next revision adds
   `founder.updates_room_id`.
3. Refuse an answer whose known fields break this contract: an unknown tier or role, an
   account listed twice, more than 64 rows, or a `founder` that is not exactly the one official
   row with the role. A new tier or role value is a new profile.
4. An unavailable read (any non-200, a refused answer, a timeout, no network) means **no marks
   and no Founder chat creation**. It is never an empty list.
5. An answer that names no Founder means: draw no Founder row and create no Founder chat.
   Existing Founder chats stay ordinary conversations without the mark.
6. Read on start and on an explicit refresh. After 429 or 503, wait at least `Retry-After`
   (or a bounded backoff) before reading again.
7. Draw the account mark from this answer only: `official` filled, `verified` hollow, nothing
   for anyone not listed. Apps take their mark from the catalog descriptor's `verification`
   (`spec/app-catalog/v1`). Never infer either from a name, handle, room name or avatar.

## Storage and operator writes (0187)

| Object | What |
| --- | --- |
| `atum_private.account_verifications` | one row per vouched-for person, keyed by principal: `tier` (`official`, `verified`), `role` (`founder` or null, at most one account, and only an official one), `generation`, `updated_at` |
| `atum_private.account_verification_events` | the append-only audit: one row per accepted operator request, unique per operator and request |
| `atum.account_verification_set(p_operator, p_matrix_user, p_tier, p_role, p_reason, p_request)` | sets a person's tier and role. Only an active person with a recorded Matrix ID. Returns `{principal, tier, role, generation}`, with `replayed: true` when the same request ran before |
| `atum.account_verification_clear(p_operator, p_matrix_user, p_reason, p_request)` | removes them from the list: the instant kill switch. Works for a suspended person too |
| `atum.account_verification_plan(p_matrix_user, p_handle)` | read-only: what the operator command's dry run prints |
| `atum.official_accounts(p_owner)` | the endpoint's answer without `profile`: `{founder, accounts}`, within the owner's read budget |

- All four functions are `security definer` with `search_path = pg_catalog, pg_temp`, and only
  `service_role` may execute them. No role has any privilege on the tables.
- The Matrix ID is joined at read time from 0177's `human_matrix_users` through the person's
  own identity row; nothing here stores it. Roster presentation lives in
  `atum_private.roster_policy` (0271) keyed by `entry_kind='official_account',
  entry_id='founder'`; no Matrix ID or email is stored there.
- Handles come from the alias directory. The Founder's `founder` is assigned only by
  `atum.alias_operator_assign(…, p_exception => true)` (0154); this contract never assigns one.
- Refusals: `22023 account_verification_invalid` (malformed input),
  `42501 account_verification_denied` (not an active person with a recorded Matrix ID),
  `PT409 account_verification_request_conflict` (a request ID reused for a different change),
  `PT409 account_verification_role_taken` (another account holds the role),
  `PT429 official_accounts_rate_limited` (the seconds to wait in `DETAIL`).
- Unchanged: `/me`, `atum.alias_lookup` and `atum.alias_directory_lookup` keep their exact
  shapes, because installed 0.18.1 desktops parse them with exact key sets.

The operator command is `scripts/matrix-authority/official-account.mjs` (dry run by default).

## Order, kill switches and rollback

- **Order:** apply 0187, then deploy the shell with the gate on. Until an operator records the
  Founder, the answer names none and desktops create nothing.
- **Kill switches:** `official-account.mjs --clear …` takes effect on the next read; or turn
  the gate off and redeploy, which desktops see as unavailable.
- **Rollback:** roll the shell back (or turn the gate off) first, then run
  `supabase/rollbacks/0187_account_verification.down.sql` once with `psql -1`.

## Next revision (not in this build)

The Atum updates channel (ID review F5): `founder.updates_room_id`, an optional field older
consumers ignore under rule 2. The shell already applies rule 2 to its own database read: SQL
that returns this field is accepted and the field is stripped from this profile's answer, so the
database can ship first. Any other extra field from SQL is still a 503.

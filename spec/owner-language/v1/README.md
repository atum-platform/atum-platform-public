# `atum.owner-language/1`: the per-owner language a client reports

- **Row:** Owner direction 2026-11-10: some language text is hard coded; an English Mac shows the Vietnamese working indicator (LOCALE-HARDCODED-1110).
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. The route handling is in `apps/shell/src/lib/matrix-authority.ts`, the storage in migration `0441`; no client code is in this pack.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## Why

`atum.agent-turns/1.5` lets every client word template copy in its own language. The body that stays beside it (the fallback every other Matrix client shows) is written by the cloud controller, which is headless: it cannot read the human's Matrix account data (an agent's identity would read the agent's) and cannot know an English Mac's language. This is the narrow, authoritative current-owner language it may read for that body. It is a server **projection** of the setting the desktop already owns (Matrix account data `io.atum.desktop.language`), not a second user-facing setting.

## The report

The native roster read `GET /api/matrix/v1/agents` may carry two request headers, both required together:

```
Atum-Language: en | vi | ja | zh | zh-hant
Atum-Language-Source: explicit | reported
```

The id is one of the five locales the desktop ships, in the desktop's lowercase wire id (a phone maps Traditional Chinese to `zh-hant` at the boundary; a regional tag such as `zh-CN` or a mixed-case id is refused). It is **optional and additive**: no body, no new route, no CORS change (native only), and a read without it behaves exactly as before. A report is **best effort and never fails the roster read**: the Shell pre-checks both values, applies a ~1 s deadline to the database call, and swallows every error. The browser roster read never reports.

- `explicit`: the language the owner chose in the app (the saved Matrix account-data choice). Send it when the choice is made, and once at sign-in when a saved choice exists and the server has not acknowledged it.
- `reported`: the supported effective (system) language of a client whose owner **never chose** one. Never send `reported` while a saved choice exists.

## Precedence

1. **Explicit** account choice. The latest explicit report wins and replaces anything.
2. The **first confirmed supported effective language** reported by a client. The first reported value is kept; later reports, from this or another Mac or phone, and every report after an explicit choice, are ignored.
3. The documented legacy default, **Vietnamese**, held by the controller when nothing is stored.

The language is never inferred from the time zone, a consent language, an onboarding or pair language, or the language of the conversation.

## The acknowledgement

The Shell sets one response header **only when the report was accepted**:

```
Atum-Language-Ack: <the language now stored for the owner>
```

The ack is the stored language, which may differ from the one sent: an `explicit` report is echoed; a `reported` one loses to a stored value and the ack says what is stored. A client records its value as reported only when the ack echoes it; a different ack tells it another source won, and it may adopt that language as information (the owner's explicit choice elsewhere is still applied through Matrix account data). A missing ack leaves the next roster read to retry. Logs and diagnostics carry only `accepted`, `invalid` or `failed`, never the value.

## What the server does

- **Same value, or a report that loses:** no write, no `change_id` bump.
- **A changed language** (a first report, or an explicit choice that differs): the row is written and the owner's non-revoked cloud enrollments are touched so the controller's next assignment poll (<= 5 s) sees it. Promoting a reported language to explicit with the same language is bookkeeping and wakes nobody.
- **A value outside the closed sets** is ignored and nothing is stored.
- One value per owner, no history, no per-device row. The principal is retained on erasure; the row is deleted by `atum.owner_language_erase(uuid)`, which the account-erasure step calls.

## The assignment field

An assignment in `GET /api/matrix/v1/cloud/controller/assignments` may carry `ownerLanguage` (one of the five ids). It is absent for an owner with no stored language, so that assignment is byte-identical to the pre-0441 output and the controller keeps its configured legacy default. The reader is the controller's existing assignment credential: no new route, grant, profile or credential data. A consumer ignores an invalid value. The controller resolves a language **once**, before it creates a durable outbox intent, and seals it with the intent, so a retry of the same Matrix transaction carries the same body whatever the owner has chosen since.

## What each client must write

- **Desktop:** when the language choice is saved (and once per sign-in while the server has not acknowledged the saved value), add `Atum-Language: <id>` and `Atum-Language-Source: explicit` to the roster read; when no choice is saved, add the supported system-derived locale (`desktopLocaleFor`) with `Atum-Language-Source: reported`. Record it only after the ack echoes it.
- **Phone:** the same two headers on its roster read, with the iPhone's selected language (or, with none selected, the first supported preferred language) mapped to the same five ids.

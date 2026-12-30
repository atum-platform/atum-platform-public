# `atum.company-board/1.1`

Status: pinned additive negotiated profile. The package version is intentionally
unchanged in this contract lane; a protocol package bump is required when the
coordinator assembles consumers.

`atum.company-board/1` remains byte-frozen at
`d66554aea988a777e0b2aafae0485937a656949ed0c2a402cb7fa7fd6704ced4`.
Callers that omit `X-Atum-Company-Board`, or send
`X-Atum-Company-Board: 1`, receive the existing `/1` request and response
shapes. A client opts into this pack with `X-Atum-Company-Board: 1.1`; a
server must never add 1.1 fields to an unnegotiated `/1` response.

## Card mechanics

- `priority` is the closed set `low | normal | high | urgent`. `normal` is the
  default for existing cards. There is no custom priority administration.
- `checklist` is an ordered array of at most 50 items. Every item has a stable
  UUID, 1–240 character text, zero-based contiguous `order`, `done`, and a
  paired completion actor/time when done. Checking the last item does not move
  the card or mark it Done.
- `attachments` contains at most 20 protected Company Drive references. The
  exact `CompanyAIFileRef` v1/v2 shapes are reused; this contract defines no
  new file store, public URL, media fallback, or cached authorization. Every
  open still requires the platform's current audience/grant check.
- `extensionProvenance` carries the same cited human-or-CoS provenance model as
  the frozen card fields for priority, checklist and attachments.

Native commands keep optimistic card revisions. `patch` adds priority;
`checklist` adds, updates/reorders or removes one stable item; `attachment`
adds an already-authorized Company Drive reference or removes one attachment;
and `undo` names the exact activity event to compensate. Completion actor/time,
attachment ids, provenance and mutation actors are server-owned. A stale
revision is the closed `stale_card_revision` result with both expected and
current revisions plus the current authorized card projection.

The CoS evidence proposal may suggest priority and ordered checklist drafts.
It cannot supply completion facts, attachment authority, or mark a card Done
without the frozen human completion authority.

## Finding work

Search is permission-filtered before serialization and searches exactly title,
description and checklist text. Requests carry a 1–160 character query, an
opaque cursor and a 1–50 page limit. Results expose compact authorized card
projections and the matched field names only: no snippets, hidden result count,
or inaccessible-card hint is returned. `nextCursor` is `null` at the end.

## Activity and precise Undo

Activity reads are paged at 1–100 events. Each event records the human or CoS
actor, cited source references, field-level `before` and `after` values, the
event it compensates when operation is `undo`, and current Undo availability.
An available Undo carries exactly this event id and the card revision the
client must present. Unavailable entries say why (`already_compensated`,
`superseded`, `not_reversible`, `not_authorized`, or `card_archived`). History
is append-only; Undo creates another event and never edits the target event.

## Per-member attention delivery

Assignment, direct `@mention` and material due/status/owner changes produce one
notification work item per member. Mention surfaces are title, description,
checklist and a reserved `comment` surface if a future canonical comment source
exists. Each item carries the triggering board event, cited sources, one
recipient fact, the existing 90-second claim fence and the same
published/suppressed commit semantics as reminders. Delivery uses the existing
reminder/outbox path; this pack creates no second delivery service or follower
system.

The earlier 1.1 reminder facts remain: claimed due/overdue work carries current
Matrix user ids, card time zone, and explicitly labelled company-default
mute/DND facts. The platform has not observed Matrix client preferences merely
because those booleans are false.

## Bounds

| Surface | Bound |
| --- | ---: |
| checklist items / item text | 50 / 240 characters |
| protected attachments | 20 |
| search query / page | 160 characters / 50 cards |
| activity page | 100 events |
| notification work page | 100 per-member items |
| reminder work page | 100 occurrences |

All objects are strict. Unknown fields, out-of-range values, enum drift,
authority-bearing client fields and stale optimistic writes fail closed.

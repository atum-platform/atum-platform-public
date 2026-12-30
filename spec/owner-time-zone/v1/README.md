# `atum.owner-time-zone/1`: the per-owner time zone a client reports

- **Row:** A38 per-owner time zone for cloud routines (owner, 2026-10-19). Authored on 2026-10-20 on the platform's `feat/owner-time-zone` branch.
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. No route, migration, storage or client code is in this pack.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## The report

The native roster read `GET /api/matrix/v1/agents` may carry one request header:

```
Atum-Time-Zone: <IANA name>
```

It is **optional and additive**: no body, no new route, no CORS change (native only), and a read
without it behaves exactly as before. A report is **best effort and never fails the roster read**:
the Shell pre-checks the value, applies a ~1 s deadline to the database call, and swallows every
error, so the roster still answers 200 with or without a stored zone.

The value is one IANA time zone name, matched by this exact rule (the same regex as
`deploy/executor/configuration.ts` and `render.py TIME_ZONE`), and is at most 64 characters:

```
^[A-Z][A-Za-z0-9_+-]{0,63}(/[A-Z][A-Za-z0-9_+-]{0,63}){0,2}$
```

Offsets (`+07:00`), lowercase names, empty values and longer values are refused by the pattern or
the bound. A lexically valid name the server does not know (`Mars/Olympus`) is refused by the
server, which is why the grammar alone is not the database's answer.

## The acknowledgement

The Shell sets one response header **only when the report succeeded**:

```
Atum-Time-Zone-Ack: <the zone as stored>
```

It appears on no other route and never on a failed report. A client records a zone as reported only
when the ack echoes the zone it sent; a missing ack leaves the next roster read to retry. Logs and
diagnostics carry only `accepted`, `invalid` or `failed`, never the value.

## What the server does

- **Same zone:** no write, no `change_id` bump; the report is accepted.
- **Different, known zone:** the row is replaced; the owner's non-revoked cloud enrollments are
  touched so their `change_id` advances and the controller's next assignment poll sees it.
- **Unknown zone:** ignored; the stored value does not change.
- **Latest accepted report wins**, ordered by commit. There is no history and no per-device row.

## The assignment field

An assignment in `GET /api/matrix/v1/cloud/controller/assignments` may carry
`ownerTimeZone: string` (IANA, at most 64 characters; see `spec/cloud-execution/v1.9`). It is
absent for an owner who has never reported, so that assignment is byte-identical to the pre-A38
output. A consumer ignores an invalid value. A zone is coarse location: one current value per
owner, never returned by a client-facing route (only the ack echoes the caller's own value), never
logged, and deleted when the account is erased.

# Audience-of-1 v6 — Turn/memory seam

This immutable S1c pack freezes `atum.turn-memory/1` without changing protocol v0. It gives an app an
opaque pairwise subject and installation, bounded current-Turn memory, and no raw Atum user UUID.

The provider memory channel has exactly two states. `supplied` carries 1–8 currently authorized
entries and at most 16 KiB of canonical entry bytes. `not_supplied` carries an empty array and is
byte-identical for granted-empty, no grant, prior revocation, excluded category, sensitivity above
the ceiling, and nonexistent data after normal correlation fields are held constant. Reasons remain
in the separately validated host decision and never cross the provider request.

All validators execute positive sensitive health and concern fixtures, the six-case privacy proof,
and the negative/mutation matrix. `seam.ts` carries exact canonical bytes TypeScript↔Python and
TypeScript↔Swift in both directions.

# Audience-of-1 v9 — memory-origin amendment

S1f freezes the additive memory-origin fields needed by Gate 6 at
`@atum/protocol` `0.7.9`. It keeps the existing `atum.audience-one/1` device
claim and mints `atum.approval-surface/2` for the local helper. The frozen strict
`atum.approval-surface/1` context-source key set remains unchanged.

Device `owner_memory[].provenance` accepts either no app origin or the complete
server-derived triple `source_app_id`, `recorded_at`, and `source_app_name`.
Partial triples fail closed. Local approval `context_sources[]` adds an optional
bounded `source_app_name`; absence represents an unknown non-owner app and must
not collapse to the owner band. `recorded_at` always means the memory row's
server `created_at`, never app-authored `source_date` or dispatch time.
Names reject Unicode control/format characters and whitespace-only text; origin
app IDs reject the nil UUID.

The origin describes context available to the turn. It never claims that an app
or memory entry produced the displayed command.

Never edit v1–v9 frozen artifacts in place. Amend with a later version and pin.

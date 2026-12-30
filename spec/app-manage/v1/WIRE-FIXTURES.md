# Slice 2 App Manage Wire Fixtures (`atum.app-manage/1`)

Status: **PENDING** (10 DB-backed live captures pending Mac mini capture). All 10 wire JSON
files are declared in `spec/app-manage/v1/contract.json` (`pack_files` and `fixtures`), so
both contract-pack validators (`contract_pack.py` / `contract_pack.mjs`),
`packages/protocol/test/app-manage-pins.test.ts`, and the CI wire seam fail closed until
the Mac mini capture lands and updates `spec/app-manage/v1/PINNED-SHA256`.

## Mac mini capture command (with local Supabase running)

```bash
node scripts/run-app-manage-wire-seam.mjs --write
```

Running with `--write` clones the local Supabase database, seeds the deterministic Slice 2
apps (`wiremanaged`, `wire-plain`, `wiresessionfree`, `wirebotv1`, `wirebotv1hidden`,
`wirebotv2`) through the canonical SQL registrars (`atum.app_launch_declaration_digest`,
`atum.register_app_launch_endpoint`, `atum.register_bot_panel_launch`,
`atum.register_app_panel`, `atum.configure_app_launch_eligibility` with `cohort_gated = false`,
`atum.set_app_launch_endpoint_enabled`, `atum.app_bot_enroll`, `atum.app_bot_provision`,
`atum.bot_api_app_register`) with explicit `launch_policy = 'linked_only'` and
`connection_required = true`, executes the two-capture DB-backed no-header proof on
`wiremanaged` (capturing the no-header manifest once with `presentation.about` /
`surface.manage` declared and once after reseeding `wiremanaged` on the same disposable
database without `about` / `manage` while keeping the app id, version id, launch, panel,
policy, eligibility, bot enrollment, and headers identical, asserting `Buffer.compare === 0`), stores the
**exact raw response bytes** from `Response.arrayBuffer()` (no re-serialization, no
pretty-printing, no appended newline) into the 10 live wire files (committing only the
with-declarations capture as `desktop-manifest-no-manage-header.json`), updates
`spec/app-catalog/v1.2/PINNED-SHA256` and `spec/app-manage/v1/PINNED-SHA256`, and verifies
both packs with `spec/_tools/contract_pack.py` and `spec/_tools/contract_pack.mjs`.

Normal verify runs (`node scripts/run-app-manage-wire-seam.mjs`, invoked in CI via
`SUPABASE_TEST_WORKDIR="$CI_SUPABASE_WORKDIR" pnpm test:app-manage-wire-seam`) never write
or re-pin fixtures; they require every declared fixture file to exist on disk, repeat the
DB-backed with-vs-without declarations byte equality check on `wiremanaged`, verify exact
raw bytes for all 10 live captures, assert the real-DB unbound Bot API v1 omission case
(`wirebotv1hidden`), and verify both frozen pack digests.

## Separate unit-level parent serialization proof (not a DB wire capture)

The 2,267-byte parent baseline captured from commit `7adc66677` over mocked service inputs
(SHA-256 `f2795a5dd70661909f9d8f9d1c7603f6fe379451e746b1e5006497bb0d8c55aa`) is NOT part of
this DB wire inventory. It lives under unit test fixtures at
`apps/shell/src/lib/__tests__/fixtures/desktop-manifest-no-manage-header.parent-7adc66677.mocked-service.json`
and is verified by `apps/shell/src/lib/__tests__/app-manage-wire-seam-helpers.test.ts`
(explicitly labelled `"parent 7adc66677, mocked service inputs"`).

## Volatile fields normalized in verify mode

`SLICE2_VOLATILE_FIELDS = []` (none). Every field in the Slice 2 manifest responses is
deterministic across runs (no timestamps, random UUIDs, or host-dependent values), so
verify mode compares live HTTP bytes directly against committed bytes with
`Buffer.compare(liveBytes, committedBytes) === 0`.

## Declared DB-backed wire fixture files (10 files)

- `desktop-manifest-no-manage-header.json` — desktop `wiremanaged` (with `about` and `manage` declared) without `Atum-App-Manage-Profile`; asserted byte-identical to `wiremanaged` without `about`/`manage` on the same seeded disposable DB in both verify and `--write` mode.
- `desktop-manifest-manage.json` — desktop `wiremanaged` (enrolled `legacy_turn` v1 launch) with `Atum-App-Manage-Profile: atum.app-manage/1` (emits `account` + `settings`).
- `ios-manifest-review-manage.json` — iOS `wiremanaged` (enrolled `legacy_turn` v1 launch) with `Atum-App-Route-Review: ios-non-commerce/1` + `Atum-App-Manage-Profile: atum.app-manage/1` (emits `account-reader` variant + `settings`).
- `ios-manifest-manage-without-review.json` — iOS `wiremanaged` with `Atum-App-Manage-Profile: atum.app-manage/1` only (Rule 2: `app_manage` omitted).
- `desktop-manifest-dropped-session-free.json` — desktop `wiresessionfree` enrolled `legacy_turn` v1 app (Rule 5 drops session-free `help`; `account` survives).
- `ios-manifest-dropped-unlisted.json` — iOS reviewed `wiresessionfree` (Rule 4 drops unlisted roles; `app_manage` omitted).
- `desktop-manifest-bot-api-v1-dropped.json` — desktop enrolled Bot API v1 app `wirebotv1` (R3-A1 drops all v1 roles; `app_manage` omitted).
- `ios-manifest-bot-api-v1-dropped.json` — iOS reviewed enrolled Bot API v1 app `wirebotv1` (R3-A1 drops all v1 roles; `app_manage` omitted).
- `desktop-manifest-bot-api-v2-manage.json` — desktop enrolled Bot API v2 app `wirebotv2` (R3-A1 positive: emits `account` + `settings`).
- `ios-manifest-bot-api-v2-manage.json` — iOS reviewed enrolled Bot API v2 app `wirebotv2` (R3-A1 positive: emits `account-reader` variant + `settings`).

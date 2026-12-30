# Integration — Moon and Andy against `atum.artifact/1`

The acceptance test is that a second app's deliverables render with **zero
client code changes**. This file maps two real apps onto the descriptor. Both
mappings are conformance vectors — `moon_library_set` and `andy_ladder_set` in
[`conformance/vectors.json`](conformance/vectors.json) — so they are validated,
not asserted.

Sources: `docs/research/moon-capability-audit.md` §1.2, §1.3, §2 (read-only
audit of `moon2-app` @ `297f2029` plus prod shape queries) and
`~/projects/andy/ARTIFACTS.md`. Neither repository was modified.

---

## 1. Moon — five artifact kinds, five sibling tables, no polymorphism

Moon has **no `artifacts` table and no `deliverables` table** — verified across
all 163 migrations and against prod. Artifact type is encoded *by which table
the row lives in*, and the "which kinds exist" list is re-declared in at least
seven places that disagree. `/thu-vien`, the user-facing library, is a
hard-coded four-way fan-in (`app/(app)/thu-vien/page.tsx:122-127`) that infers a
reading's title from **which interpretation columns are non-null**
(`:73-82`) because there is nothing better to read.

All five become one descriptor:

| Moon kind | table | rows (prod) | `kind` | `panel` | notes |
|---|---|---:|---|---|---|
| **Lá số / full reading** | `readings` | 181 | `moon.artifact.reading` | `open` / `interactive_view` | the flagship; has `is_shared`/`share_token` — **not carried**, sharing is an authority decision |
| **Compatibility (hợp)** | `compatibility_reports` | 28 | `moon.artifact.compatibility` | `open` / `interactive_view` | `report_type ∈ romantic\|work\|friendship` is app-internal detail, not a platform vocabulary |
| **Bát Tự Luận Mệnh** | `battu_luanmenh` | 20 | `moon.artifact.luanmenh` | `none` while generating | v2 runs as three self-POSTing batches — the case for a v2 progress fraction |
| **Birth Time Explorer** | `birth_time_explorer_reports` | **0** | `moon.artifact.birthtimeexplorer` | `none` | shipped, never used; see §1.2 |
| **Chart** | `chart_vault` | 727 | `moon.artifact.chart` | `none` | a compute cache, not a library item — see §1.3 |

### 1.1 The two states that unlock the library

`/thu-vien` renders a Vietnamese status pill with four values
(`page.tsx:88-94`). Today's wire carries two. The vector `moon_library_set`
carries all four:

| Moon pill | Moon source | `state` | descriptor fields |
|---|---|---|---|
| "Sẵn sàng" | `status = completed` | `ready` | `reference ≠ null`, `panel.intent = open` |
| "Đang tạo" | `status = generating` | `generating` | `reference ≠ null` (id stable before bytes), `panel.intent = none` |
| **"Lỗi"** | `status = failed` | **`failed`** | `failure = {reason: provider_error, retryable: true}`, `panel.intent = none` |
| **"Cần thêm dữ kiện"** | `paid_unstarted` — a `purchases` row with no artifact row | **`start_required`** | `reference = null`, `requirement = {affordance_id: "luan_giai", gate_key: "moon.gate.birthtime_paid"}` |

**`failed` is the one that is currently a lie.** `ArtifactStatusSchema` has no
`failed` (`packages/protocol/src/index.ts:198`), so a failed Moon deliverable
reaching Atum is either dropped or pinned at "generating" forever. The user
paid and is told the work is still in progress. This is not a cosmetic gap.

**`start_required` is the one that is currently impossible.** The BTE case is a
purchase with no artifact behind it — Moon's own library links it to
`/birth-time-explorer/start?purchase_id=…` (`page.tsx:179`). Under this contract
the descriptor carries the obligation with no artifact row and no URL, and
`requirement.affordance_id` sends the user back through the declared affordance.

### 1.2 What the BTE mapping is *not* an argument for

Birth Time Explorer has **0 rows in prod**. It is mapped here because it is the
only live example of the `start_required` shape, not because the feature should
be generalised — the framework proposal excludes it from the pilot for exactly
that reason ("never generalize from an unused feature"). It also **can never be
shared**: it has no `is_shared`/`share_token` columns at all, and
`app/api/readings/share/route.ts:7-11` covers only `reading | luanmenh |
compat`. That asymmetry disappears here because sharing is not a field.

### 1.3 What does not map, and why that is correct

- **`chart_vault` is not a library item.** Keyed `(user_id, subject_name, dob)`,
  no `html_content`, no share token, not browsable; `/charts` is a four-line
  `redirect('/profile')`. It is mapped with `panel.intent = none` — present in
  the descriptor set as a durable object, never opened as a document. If a
  future client wants to open it, Moon changes one field, not the contract.
- **Daily Tarot pull and paid Tarot session are session-shaped, not
  document-shaped.** `tarot_pulls` is `UNIQUE(user_id, day_key)`, free and
  LLM-free; `tarot_sessions` is a 3-hour / 20-message / 12-spread windowed chat
  context. Neither is a deliverable with a title, a body, and a state machine.
  Forcing them in would produce exactly the "sibling tables sharing a shape by
  convention while sharing no type" disease this pack exists to cure, one level
  up. They are out of scope for v1 and named as such.
- **`html_content` is not carried.** Four Moon tables store rendered HTML.
  `html`, `markdown`, and `svg` are forbidden keys. The bytes stay app-side and
  are fetched through the authenticated resource route; the descriptor carries
  the pointer and the presentation intent, never the payload.

### 1.4 Today's baseline

Of Moon's 5 artifact kinds, Atum reaches **1**. Of 4 lifecycle states, **2**.
The `moon_library_set` vector reaches 5 and 4, and adds no client code.

---

## 2. Andy — the second app, declared before it ships

Andy's `app/api/atum/artifacts/route.ts` returns `{ artifacts: [] }` with a
comment that the adapter "produces no durable Atum-renderable outputs… If Andy
ever gains artifacts, this route maps the existing durable outputs newest-first."
`ARTIFACTS.md` describes the ladder that is coming. That makes Andy the honest
test: nothing about it is retrofitted to a shape Moon already had.

| Andy rung | `kind` | `state` in the vector | `panel` | what it shows |
|---|---|---|---|---|
| 0 Hồ sơ tâm lý (intake, SHIPPED) | `andy.artifact.intake` | `ready` | `open_focused` / `document` | the only rung where the app wants the panel brought to the front |
| 1 Tấm thẻ Andy (free share card) | `andy.artifact.sharecard` | `ready` | `open` / **`image`** | a view kind Moon never uses |
| 2 Nhìn lại 30 ngày | `andy.artifact.reportmonthly` | `start_required` | `none` | requirement points at the affordance, gate `andy.gate.reportmonthly_ready` |
| 3 Bản đồ những phần trong bạn | `andy.artifact.reportpartsmap` | `failed` | `none` | `{reason: input_incomplete, retryable: false}` — the honest depth-gate failure |
| 5 Cuốn sổ một năm | `andy.artifact.reportannual` | `generating` | `none` | a long-running job |

Andy exercises `open_focused`, the `image` and `document` view kinds, and the
`input_incomplete` failure reason — none of which Moon uses. **No client code
distinguishes the two apps.** The renderer reads `state`, `panel`,
`presentation`, and (for a failure) `failure.reason`; it never reads `kind`.

### 2.1 Where Andy's design pushes back on v1

- **Andy artifacts are dated and versioned by design** ("the psyche changes;
  every artifact is dated and versioned"). `reference.revision` carries this —
  the field `DeliverableResumeCandidate` lacked. A re-issued Hồ sơ tâm lý keeps
  its `artifact_id` and changes its `revision`, so a client can tell a refresh
  from a cache hit without a timestamp it would have to trust.
- **Andy wants a progress meter on locked rungs**, not a boolean ("depth-gating
  is honest AND it converts"). v1 has no progress fraction. Named as a v1 gap
  (README §8); it is the strongest concrete driver for a v2 field, and it comes
  from a shipped product requirement rather than speculation.
- **Andy's `moderate+` risk tier suppresses all artifact upsells.** That is
  live conversational state the platform does not hold. Andy suppresses at the
  source by omitting the artifact from the set. The alternative — an
  app-authored visibility predicate — is explicitly rejected in both packs.

---

## 3. The zero-client-change ledger

| Client concern | Moon | Andy | Same code? |
|---|---|---|---|
| Card title / body / CTA | 6 descriptors, vi + en | 5 descriptors, vi + en | yes — one locale-map renderer |
| State treatment | all four states | all four states | yes — four generic treatments |
| Failure sentence | `provider_error` | `input_incomplete` | yes — platform-authored from the code |
| Panel behaviour | `open` × 2, `none` × 4 | `open_focused`, `open`, `none` × 3 | yes |
| View kind | `interactive_view` | `document`, `image` | yes — closed set, host renderers |
| Resume an owed artifact | BTE → affordance `luan_giai` | monthly report → affordance `nhin_lai_30_ngay` | yes — one generic resume control |
| Fetching bytes | authenticated resource route | authenticated resource route | yes — no URL in either descriptor |

If any row of that table ever needs to know which app it is rendering, the
framework failed and we shipped integration #2.

# Integration — Moon and Andy against `atum.affordance/1`

The acceptance test for the whole framework is: **a second app declares its
equivalents and appears in Atum with zero client code changes.** This file
maps two real apps onto the contract to check that claim before any code is
written. Both mappings are conformance vectors —
`moon_composer_plus_set` and `andy_composer_plus_set` in
[`conformance/vectors.json`](conformance/vectors.json) — so they are validated,
not asserted.

Sources: `docs/research/moon-capability-audit.md` §1.4 (Moon's live menu,
`moon2-app/components/ChatPlusMenu.tsx:29-40`) and `~/projects/andy/ARTIFACTS.md`
(Andy's ladder). Neither repository was modified.

---

## 1. Moon — the live 5-entry "+" menu

`ChatPlusMenu.tsx` mounts five items. They become **six declarations**, because
v1 has no state-dependent label mutation (§8 of the README).

| # | Moon today | `id` | `kind` | domain | `emits.action_kind` | gate / visibility |
|---|---|---|---|---|---|---|
| 1 | **Luận Giải** — opens `LuanGiaiPurchaseModal`, the reading/compat/luanmenh picker | `luan_giai` | `moon.affordance.luangiai` | `self` | `moon.reading.request` | `moon.gate.reading_catalogue` / `locked_when_unmet` |
| 2a | **Tarot** — free daily pull | `tarot_daily` | `moon.affordance.tarotdaily` | `self` | `moon.tarot.pulldaily` | `moon.gate.tarot_session_active` / `when_gate_unmet` |
| 2b | **"Rút thêm Tarot"** — the same entry, relabelled mid-session (`chat/page.tsx:1666-1667`) | `tarot_session` | `moon.affordance.tarotsession` | `self` | `moon.tarot.pullsession` | same key / `when_gate_met` |
| 3 | **Nhân Duyên** — opt-in matchmaking | `nhan_duyen` | `moon.affordance.nhanduyen` | **`outbound`** | `moon.nhanduyen.optin` | none / `always` |
| 4 | **Nạp tin nhắn** — *navigates* to `/messages?source=chat_plus_menu` | `nap_tin_nhan` | `moon.affordance.messagetopup` | **`platform`** | `moon.entitlement.topup` | `moon.gate.messages_remaining` / `when_gate_unmet` |
| 5 | **Liên kết Zalo** — shown only when `navNags.zaloLinked !== true` (`:178`) | `lien_ket_zalo` | `moon.affordance.linkzalo` | `self` | `moon.channel.linkzalo` | `moon.gate.zalo_linked` / `when_gate_unmet` |

### What the mapping proves, and what it costs

**Entry 3 is the reason `action_domain` matters.** Nhân Duyên initiates contact
with a second human being. It is `outbound`, which the platform derives to
`risk = high` (`0029:390`) and which therefore gets a stronger platform-authored
consent sentence than the other four. Moon does not write that sentence and
cannot; it only declares the domain. This is DR-5 working exactly as intended.

**Entry 4 is the one that must change shape.** On the web it is a navigation to
a URL. Under this contract a label cannot contain a URL (rule L7) and the
affordance has no `url` field at all (rule F1). It declares an action kind in
the `platform` domain, and the destination is resolved host-side. This is the
single largest behavioural difference between Moon's web menu and Moon's Atum
menu, and it is deliberate: **`docs/GENERIC-ACTIONS-AND-RECEIPTS.md:52` makes
payments an explicit non-goal, and letting an app navigate the host to an
arbitrary URL from a menu entry would reintroduce it through the side door.**

**Entry 5 shows why `gate_key` is opaque rather than an "entitlement".**
"Is Zalo linked?" is not a purchase, a tier, or a product — it is an app-side
boolean. One opaque gate axis covers both it and entry 4's message balance, so
the client renders both with the same generic locked state and knows nothing
about Moon's pricing. That is the requirement "render a gated state without
knowing the app's pricing", satisfied by having exactly one axis instead of two.

**Entry 2 costs one extra declaration.** Moon mutates the label of a single
menu item based on session state. v1 declares two affordances keyed to opposite
sides of the same gate. More rows, no client code. If a future audit shows this
pattern is common, a v2 can add a state-keyed label map — additively.

**What does not survive v1:** the dismissible red "nag" dots on entries 1–3
(`CHAT_PLUS_MENU_NAG_KEYS`) and the divider between 3 and 4. Neither has a
field. Both are named in README §8 rather than smuggled in as chrome.

### Today's baseline

`select count(*) from atum.app_version_action_capabilities` on prod returns
**0**. Of Moon's 5-entry menu, Atum reaches **0** entries. This document is what
makes the count non-zero without a client deploy per entry.

---

## 2. Andy — the second app, which is the actual test

Andy's `app/api/atum/artifacts/route.ts` currently returns
`{ artifacts: [] }` with a comment that the adapter "produces no durable
Atum-renderable outputs." `ARTIFACTS.md` describes the ladder that is coming.
Declared against this contract, it needs **no client change relative to Moon**:

| Andy ladder rung | `id` | `kind` | domain | `emits.action_kind` | gate / visibility |
|---|---|---|---|---|---|
| 0 Hồ sơ tâm lý (intake, shipped) | `ho_so_tam_ly` | `andy.affordance.intakeprofile` | `self` | `andy.artifact.intake` | `andy.gate.intake_available` / `locked_when_unmet` |
| 1 Tấm thẻ Andy (free share card) | `the_andy` | `andy.affordance.sharecard` | `self` | `andy.artifact.sharecard` | `andy.gate.intake_done` / `when_gate_met` |
| 2 Nhìn lại 30 ngày | `nhin_lai_30_ngay` | `andy.affordance.reportmonthly` | `self` | `andy.artifact.reportmonthly` | `andy.gate.reportmonthly_ready` / `locked_when_unmet` |
| 3 Bản đồ những phần trong bạn | `ban_do_cac_phan` | `andy.affordance.reportpartsmap` | `self` | `andy.artifact.reportpartsmap` | `andy.gate.reportpartsmap_ready` / `locked_when_unmet` |
| 4 Hồ sơ gắn bó | `ho_so_gan_bo` | `andy.affordance.reportattachment` | `self` | `andy.artifact.reportattachment` | `andy.gate.reportattachment_ready` / `locked_when_unmet` |
| 5 Cuốn sổ một năm | `cuon_so_mot_nam` | `andy.affordance.reportannual` | `self` | `andy.artifact.reportannual` | `andy.gate.reportannual_ready` / `locked_when_unmet` |

Andy's ladder is entirely `self` domain: every rung writes a document about the
user, for the user. Moon's set spans three domains. The client renders both from
the same five fields and never learns either app's name — which is the whole
claim.

**Andy's material requirements** ("≥80 user messages", "≥30 days") map to
`locked_when_unmet` gates. Andy's own design calls for a *progress meter* on
the locked state ("depth-gating is honest AND it converts"). v1 gives a boolean,
not a fraction. That is a real, named gap (README §8), and it is the strongest
concrete argument for a v2 `progress` field on the gate — driven by a shipped
app's requirement rather than by speculation.

**Andy's safety rule** — "Safety is never merchandise; `moderate+` risk tier
suppresses all artifact upsells in-chat" — is *not* expressible as an
`availability` condition, because it depends on live conversational risk state
that the platform does not hold. Andy suppresses at the source by not returning
the affordance set, or by resolving every gate to false. Naming this here
prevents someone later inventing an app-authored predicate language to solve it.

---

## 3. The zero-client-change ledger

| Client concern | Moon | Andy | Same code? |
|---|---|---|---|
| Menu row label | 6 vi/en label maps | 6 vi/en label maps | yes |
| Row ordering | `order` 0..5 | `order` 0..5 | yes |
| Glyph | `document`, `sparkles`×2, `people`, `wallet`, `link` | `note`, `gift`, `calendar`, `compass`, `people`, `document` | yes — closed token set, host assets |
| Locked state | 4 gated rows | 5 gated rows | yes — one generic locked treatment |
| Consent sentence | platform-authored from `self`/`outbound`/`platform` | platform-authored from `self` | yes — existing `copy_key` catalogue, untouched |
| Press → proposal | `action.request` × 6 | `action.request` × 6 | yes — existing `ActionProposal` path |

No row of that table requires a client to know which app it is rendering. If a
client ever needs to, the framework failed and we shipped integration #2.

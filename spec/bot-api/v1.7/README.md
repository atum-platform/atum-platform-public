# Bot API 1.7 · Panel context

This amendment lets a private message to an app's bot carry one small hint: which of that app's panel
pages the person had open when they pressed send. `spec_level` values do not change. The base is
[1.6](../v1.6/README.md).

## What an app receives

An enabled app may see one optional field on a private human `message`:

```json
"atum_panel_context": {
  "surface": "panel",
  "route_id": "market",
  "path": "/atum/market/FPT",
  "entity": { "kind": "ticker", "id": "FPT", "label": "FPT" }
}
```

* `surface` and `route_id` are always present. `path` and `entity` are optional. An entity always comes
  with a path.
* The field appears only on newly admitted text and photo messages. It never appears on `/start`, on a
  bot message, in a group or inside `reply_to_message`. Retries repeat the stored bytes exactly.
* A page that is not eligible, a dismissed hint, an older client or a disabled app all look the same:
  the field is absent and the message is otherwise normal.

`getCapabilities.features` includes `"panel_context"` only for an app the operator has enabled. There
is no webhook subscription. A strict reader must accept the field before its app is enabled.

## Trust

The whole value is a **hint supplied by the person's device**. `route_id` and `path` were observed by
the host and checked by Atum against the app's approved registration. `entity` is the app's own page
speaking through that device. None of it proves identity, ownership or permission.

1. Look up the entity, and any ID read from `path`, with the linked person's own access rules, as if
   they had typed it. Treat a miss as no context. Never report that a record exists.
2. Explicit words in the message win over the hint.
3. Never use it to select, confirm or authorize an action, a payment or a permission.
4. Never paste labels, paths or IDs into model instructions. Pass a resolved, structured item instead.
5. Do not log the value.

## Bounds

One definition applies at every hop.

| Field | Rule |
|---|---|
| `route_id` | `^[a-z][a-z0-9_-]{0,63}$` |
| `path` | `^/(?:[A-Za-z0-9._~-]{1,64}(?:/[A-Za-z0-9._~-]{1,64}){0,7})?$`, at most 160 bytes, no `.` or `..` segment. A pathname only: no query, fragment or percent-encoding. |
| `entity.kind` | `^[a-z][a-z0-9_]{0,31}$` |
| `entity.id` | `^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$` |
| `entity.label` | 1–48 Unicode scalars in NFC. No control or format character (`Cc`, `Cf`), U+2028, U+2029, `<`, `>` or `://`, and no unbroken run of 32 or more characters from `[A-Za-z0-9_-]`. |
| Size | Each guest message and each complete value is at most 512 bytes as compact UTF-8 JSON. |

Unknown keys, malformed Unicode and NUL are refused. An invalid value is dropped whole and never
repaired. The message that carried it is still delivered. Only the host that builds a snapshot may
leave out a path it cannot share and fall back to the route alone.

## The chain

| Hop | Shape | Fixture |
|---|---|---|
| Panel page → its own top window | `atum.panel/1` message, type `context` | `guest.context.json` |
| Desktop → Matrix | `io.atum.app_bot.panel_context` on the person's own `m.room.message` | `matrix.event.json` |
| Bot host → Shell | `draft.panel_context` in the admit body | `host.admit.json` |
| Shell → SQL | the reconstructed draft | `sql.draft.json` |
| Atum → app webhook | `message.atum_panel_context` | `webhook.update.json` |

The five files are one synthetic example. The `route-only.*` files show a page with no code of its
own. `clear.guest.json` omits `entity`, which clears the focus. `bound.matrix.json` pairs Matrix
content with the app ID of the bot reading it: a bot ignores a context that names another app.

The guest message has exactly four top-level keys. Its `nonce` names one document generation. It
authenticates nobody. The Matrix value adds `v: 1` and `app_id`, and the draft and the public value
drop both. Matrix and draft shapes are private to Atum. In an encrypted room the Matrix value is
encrypted with the rest of the message.

## Eligible routes

Atum takes the panel pages of the current approved registration and keeps those that are also menu
routes. It then removes chat, the bot's open and purchase routes, manage, commerce, launch, sign-in
and callback routes. A composer action alone never qualifies.

A path is kept only when one approved route is its unique longest whole-segment match among **all**
of the app's routes, before those exclusions. The path must then be exactly that route's root, or
match a reviewed detail template for that app. Any other path refuses the whole value. The reviewed
templates and their cases are in `panel-context-v1.json` of `@atum-platform/app-protocol`. Desktop
applies the same rules before Matrix, and Shell applies them again.

## Negotiation

`Atum-Panel-Context-Profile: atum.panel-context/1` has two uses. Neither grants anything.

* A desktop client sends it with a workspace read. For an enabled app with an eligible panel, the
  response gains `"panel_context": {"profile": "atum.panel-context/1"}` beside `app_panel`.
* Shell returns it on the bot host's `GET /bots` to say its parser accepts the draft field. A host
  that does not see it removes the field before admission.

The grant is server-side, per app, and off by default.

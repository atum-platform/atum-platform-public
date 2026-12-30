# `atum.app-bots/1.1`: conversational first contact and guarded completion

- **Row:** D13/M06b, owner asks of 2026-10-10 and 2026-10-20; coordinator UX decisions of 2026-10-20.
- **Base:** frozen README-only `atum.app-bots/1` at `spec/app-bots/v1/README.md`, raw-file SHA-256
  `b3f894fd44fcd10b94b97bcd2bd5719ec50c9ae1c64b351ba782539c084394c6`. It remains unchanged.
- **Related contracts:** `atum.claims/2.1`, `atum.mobile-native-api/1.3`, and
  `atum.canonical-room/1` (pin `664b6d4df6fbe9834e8a6b58d043806ffad8881aec0612b8c2112cfe234d751f`).
- **Status:** frozen when merged. This contract changes no runtime, database, registration, app version, route,
  launch wire, feature flag, or production state.

Everything in `/1` remains except the inline presentation and completion rules explicitly superseded below. Its
full privacy/storage truth remains required; shorter first contact moves detail behind the versioned terms link and
does not silently erase it.

## First contact and disclosure versions

The new inline disclosure is a new per-app version:

| App | Previous current version | New short first-contact version |
|---|---:|---:|
| Moon | 2 (linked-history consent) | **3** |
| Andy | 1 | **2** |

The platform continues to advertise the current integer in `bot.disclosure_version` and `consent.disclosure_version`.
The client displays and POSTs that exact version; no client guesses or increments it. The short disclosure bundle is
`atum.app-bot-first-contact/1` and has the five required locales `vi`, `en`, `ja`, `zh`, and `zh-hant`. Its source of
truth is the atum-app shared copy; the phone pins an export of the same bundle. Locale fallback may display another
complete supported locale, but it must record the locale actually displayed.

Readers ship before activation. Until desktop and phone readers know Moon 3 and Andy 2, the platform keeps the old
versions current. A reader that does not know the advertised version must leave consent required, must not POST an
older version or begin Connect, and must show update/fallback recovery. Existing recorded consent is not silently
rewritten: when the new version activates, any older acceptance becomes non-current as `/1` §7.2 already requires.

The canonical Vietnamese first-contact bot messages are:

- Moon: “Chào bạn, mình là Moon — mình đọc lá số và bản đồ sao cho bạn. Liên kết tài khoản Moon để bắt đầu nhé.”
- Andy: “Chào bạn, mình là Andy — mình ở đây để lắng nghe. Liên kết tài khoản Andy để bắt đầu nhé.”

The app sends this once as a real bot-authored message in its canonical direct room. The client never fabricates it,
never sends or prefills a person's message, and never inserts a synthetic user event. The message is followed by one
inline consent row:

> “{App} sẽ nhận tên và nội dung bạn chia sẻ trong cuộc trò chuyện này để trả lời bạn.” · “Điều khoản” · **“Bắt đầu”**

The terms link opens the complete disclosure for that exact app/version. It preserves `/1`'s actual processing and
retention statements and includes the app's memory/history behavior, plaintext processing, group behavior where
available, age/data-use rule, app-owned account and purchase boundary, and how to stop/revoke. The inline sentence
is concise presentation, not the whole policy and not a lesser consent.

Consent remains per principal and app. `POST …/bot/consent` carries only `{disclosure_version, locale}`. The platform
stores principal, resolved app, exact current version, displayed locale, server time, and server-derived
`accepted_via` (`desktop` or `ios`). A request field named `accepted_via`, identity, account, room, timestamp, or
provenance is refused. `DELETE` keeps `/1` behavior.

## Canonical conversation and completion

`GET /api/matrix/v1/apps/{slug}/bot` carries the required `room_id` from `atum.canonical-room/1`. First contact,
setup progress, the intake gate, and the first app reply all resolve to that room. A missing `room_id` is incompatible;
explicit `null` means no recorded mapping and never asks a client to create, discover, migrate, or choose a room.
The platform owns any mapping/creation repair.

Old mobile S5 state C's mandatory final confirmation tap is superseded. The sequence is:

1. `Bắt đầu` records the current chat disclosure and starts one principal/app initiation.
2. The app's page authenticates its own account and records the person's explicit exact-pair action
   (“Liên kết {account} với Atum?” → “Liên kết”).
3. A validated one-shot return closes the sheet/session. Return possession alone changes no link or consent.
4. The client sends `atum.claims/2.1` guarded auto-confirm with both consent sources. There is no additional
   “Hoàn tất kết nối” or “Kết nối và vào chat” tap.
5. The platform re-reads the current principal, latest live initiation, current disclosure acceptance, attached
   provider exact-pair claim, return-code proof, and connection state before committing. Provider delivery/readiness
   remains separate.
6. While readiness is pending, the bot types and the transient client line is “Đang kết nối với {App}…”. A real
   failure is one plain line with “Thử lại”; it is not a bot message unless the app actually authored one.

Callback arrival and status polling are observations only. They never create chat consent, exact-pair consent, or a
link. A confirm replay returns the same receipt and never creates a second grant. Clients always re-read readiness
and canonical `room_id` after a receipt.

Closing/cancelling the sheet discards local proof, leaves the inline row with `Bắt đầu`, and adds no bot or person
message. A fresh Start gets a fresh initiation. Switching Atum account/profile/session cancels the local attempt;
the old principal-bound initiation cannot confirm under the new principal. Changing the selected app account is a
new exact-pair decision on the app page, not a client-side account substitution.

## Intake and first value

- Moon uses the existing native missing-fields intake. Known values are prefilled. Birth time remains required and
  the helper is “Giờ gần đúng cũng được”. Field refusals are rendered in plain, field-specific language.
- Andy keeps conversational intake and declares no native fields.
- After readiness/intake, Moon posts its deterministic teaser as a real bot message. Andy posts its short welcome as
  a real bot message. A returning account that already received its teaser gets “Chào mừng bạn quay lại” plus the
  reading action. Delivery is idempotent. A non-empty user draft is never changed.

## Route and surface boundary

Moon remains `readings` and `chat`; Andy remains `chat`. The composer shows catalog placements only: Moon's
`readings` action (“Xem lá số” in Vietnamese) and no Andy action beyond chat. This amendment adds no panel parity,
pricing, purchase, top-up, route, app-version bump, or app-launch field. Results use the existing desktop panel and
phone `SFSafariViewController`; authentication uses the contained desktop sheet or iOS `ASWebAuthenticationSession`.

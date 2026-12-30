# MiniMax video-generation consent: endpoint and host contract (v1, draft for build)

Owner ruling (2026-11-17): "Go with video generation - minimax is fine. If needed, one time consent from users
when they first start using video gen". The chat key keeps every ZDR flag on. Video uses a separate per-owner key
whose guardrail allows only `minimax/hailuo-3-max`, with `enforce_zdr_other=false` on that key alone.

## Shell owner endpoint: `/api/media/video-generation/consent`

Auth is identical to `/api/connections/openai-codex/training-confirmation`: either the Shell owner cookie (same-origin
mutation rules, plus membership, beta and CSRF checks) or the desktop MAS owner bearer verifier. Send
`X-Atum-Host-Bridge-Contract: atum.s2.host-bridge/1.0.0`. Responses are `Cache-Control: no-store`. Owner, locale,
timestamps, hashes and revision are server-owned.

GET (no body) → 200:
```json
{"current":false,"wordingVersion":null,"provider":"minimax","providerModel":"minimax/hailuo-3-max","locale":"en","confirmedAt":null,"revision":null}
```
`locale` is the wording the card must show. It comes from server-owned `owner_languages`: `vi` when the owner is
Vietnamese, else `en`. Production lacks that table today, so it is `en` until 0441 lands.

POST, body exactly `{"wordingVersion":"minimax-video-v1"}` → 200, the same projection with `current:true`,
`wordingVersion`, `confirmedAt` (RFC 3339) and `revision` (integer). The card must show the wording below for
`locale` and collect an explicit, initially unchecked, affirmative action before POST. Repeating a POST while
consent is current is a read: no new revision. An unknown wordingVersion returns 409.

DELETE (no body) with header `Idempotency-Key: <UUID>` → 200 `{"current":false,"revision":<int>}`. New video
admissions and video-key pulls are refused immediately. The next billing tick defunds the video key
(limit = settled usage), preventing new paid jobs after that limit is applied. A host already holding
the key may finish nonbillable polling and downloading of jobs submitted before revoke. The app
must use that already-held key for poll and download, with no fresh selection or key pull. A replay with the same key returns the original receipt. Revocation never
deletes or disables the chat key.

Errors match training-confirmation. `{"state":"refused"}` covers 400 (malformed body or key), 401
(unauthenticated), 403 (unauthorized or CSRF) and 409 (unknown wording or stale contract). 503 is
`{"state":"unavailable"}`. A read failure is 503, never `current:false`.

### Wording v1 (`minimax-video-v1`)

SHA-256 is taken over the UTF-8 sentence, with no quotes and no trailing newline. The server records the hashes for
the displayed locale, and the build pins them in tests and docs.

- en checkbox: "I agree that Atum may send my video-generation prompts and any images I provide to MiniMax through OpenRouter to make videos."
- en disclosure: "MiniMax keeps video prompts, input images and generated videos for a time to process and deliver each job. Zero data retention is not available for video generation. My other Atum chats keep zero data retention."
- vi checkbox: "Tôi đồng ý để Atum gửi câu lệnh tạo video và mọi hình ảnh tôi cung cấp đến MiniMax qua OpenRouter để tạo video."
- vi disclosure: "MiniMax lưu câu lệnh video, hình ảnh đầu vào và video được tạo trong một thời gian để xử lý và trả kết quả. Tính năng không lưu dữ liệu (ZDR) không áp dụng cho tạo video. Các cuộc trò chuyện Atum khác của tôi vẫn được bảo vệ không lưu dữ liệu."

(The desktop/product side may refine the copy before build freeze. Any change bumps wordingVersion and the pinned hashes.)

## Host bridge (S2 host to bridge, existing headers)

- `POST /v1/runtime/model-selection {"owner","agent","generation","media":"video_generate"}`
  - Consent current → 200 with 0506's video-output selection plus `"keyPurpose":"video"`.
  - No current consent → 403 `{"error":{"kind":"refused","code":"video_consent_required","retryable":false}}`.
  - Google-protected or latched agents are still refused first, using 0507's durable latch rule. Latched image/video use 0507's protected routing.
  - `image` and `video` selections are unchanged and have no `keyPurpose`, meaning the chat key.
- `POST /v1/runtime/model-key {"owner","agent","generation","purpose":"video"}` → 200 `{"api_key","key_hash"}` for
  the owner's video key.
  - Absent `purpose` means the chat key, unchanged.
  - No current consent → 403 `video_consent_required`, checked before any key is unsealed.
  - Video key not provisioned yet → 503 `authority_unavailable` (retry), as for the chat key.
- The host must pull the video key only after a 200 `video_generate` selection, and must never use the video key for
  any other model. The video key's guardrail also enforces this upstream (allowed_models is that one model).

## Settlement and money

The video key is funded and settled through the same owner wallet path as the chat key: actual cumulative USD
usage per key and idempotent receipts. The $2 unsettled allowance is owner-wide across both keys.
With current consent and successful video-selection demand less than 30 minutes old,
video may receive up to $1.25 and chat keeps the remaining $0.75 of that same $2.
These shares are named `video_allowance_micro_usd` and `chat_floor_micro_usd` in
`BillingConfig`; they partition the owner-wide bound rather than add to it.
Both remain limited by wallet headroom, including gateway earmarks; chat's
floor is reserved first when the wallet is short. Video never receives a gateway
earmark. With no fresh demand, video targets settled usage and chat may use the
full $2. Re-consent needs a fresh successful selection before video funding resumes.
Unknown or unconfirmed lowers keep their reservation until readback, so a change
of split can require another tick before the new share is fully available.
Settlement reserves sibling observed unsettled usage plus its gateway earmark.
Video's 30-day loss history spans all of the owner's video keys, including rotated
keys; video loss stops remain video-scoped and chat loss stops remain payer-wide.
The daily platform loss brake remains one aggregate across both purposes at the
existing threshold, not a separate allowance for each purpose.

Accepted trust model: video funding requires any eligible owner agent to be
unlatched, with fresh owner-wide demand. Selection and key pull enforce the
requesting agent's latch. A key pulled before that agent was latched can therefore
still be used while another eligible owner agent keeps demand fresh; the latch
does not revoke an already-held owner credential.

Chat allowlists and chat media backfill exclude video-generation models. No production chat key
has MiniMax yet because the 0506 backfill has not run; no removal pass is needed.

Hard rollback rule: no gateway image rollback below 0508 while any non-final video key exists;
retire video keys first.

## Pinned SHA-256 values

- en checkbox `c6a62b6ab9e77b2cf058c155b230005a2b4af01a91c27184fdc6185ada83a5ca`
- en disclosure `0f233f9f8402ed9dc5ed3e78370ac08ae1982ae865f1bcd257366648bb12f880`
- vi checkbox `8b1ddba977956f6eb18788f37a8cf103324340cb4c4ccc8c9ca419c60a65d1f1`
- vi disclosure `5edfc042a10c709893beb2f961fa06227cf62552ea7aac0b09c3b26b66e366ac`

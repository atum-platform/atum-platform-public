# Bot API 1.6 · Optional composer refresh

This amendment keeps `spec_level` at `atum.bot-api/1.3` for approved chips. It changes no client response.
The chips GET still returns only `profile`, `revision`, `cleared` and `chips`.

## Subscription

Only `setWebhook` subscribes. Include `message` exactly once, and optionally `chip_dismiss` and
`chip_refresh` once each. The server stores them in that order. Both chips and refresh must be enabled
or a refresh request gets HTTP 400 with `Bad Request: invalid parameters`. Deleting resets to message.
`getCapabilities` advertises refresh only to a subscribed app with approved chips and both flags on.
Reconfiguration discards unfinished hints. Unsubscribe and check the full webhook info before rolling
back a consumer.

## Delivery and privacy

A read can indicate recent activity (open, focus, reconnect or bot event). It carries no room, device,
principal or chip content. Only a current, consenting person in the canonical room with a reported
link is eligible. The server verifies eligibility at enqueue and lease. Chat and sender use the same
pairwise ID. Date is Unix seconds. The revision is the exposed revision at enqueue.

* `expired` means at least one chip expired, even if others remain.
* `empty` means a valid empty array is at least an hour old.
* `never_set` means revision zero, including invalidation and version changes.

Each chat gets at most one hint per ten minutes (hourly for empty), each app at most 120 per minute.
Hints expire after five minutes in the queue. An already leased POST cannot be recalled.

1. Recompute and call `setChatChips` or do nothing. Answer promptly.
2. On `never_set`, avoid publishing an empty array just because nothing is available. That hides starters.
3. Never send messages or record presence or analytics from hints.
4. Expect one delivery attempt with no retry, replay or ordering guarantee against messages.
5. Verify the link now. Return 2xx only for a verified link, 410 for a verified absence and 503 for a
   failed lookup, disabled consumer or other uncertainty. Once leased, the chat stays fenced until
   this delivery commits as accepted with explicit HTTP 200–299 or a newer linked report applies.
6. Report every link and unlink, including changes outside the platform. Reassert a verified link after
   uncertainty, for example on a later user message.

## reportBinding

Send the app's pairwise `user_id`, `state` (linked or unlinked), a stable `report_id` matching
`^[A-Za-z0-9_-]{16,64}$`, and an integer `report_seq` from 1 through 9007199254740991 increasing in
change order per person. Persist that sequence with the change. A smaller sequence is stale. An equal
sequence with the same ID and state is a duplicate. Reuse with different data gives HTTP 409
`Conflict: report_seq_conflict`. A higher sequence applies. The result always supplies the three
exclusive booleans `applied`, `stale`, `duplicate` plus current `binding_revision`, `linked` and
`link_confirmed`. No report completes a desktop attempt. After a desktop completion, send a newer
report to confirm that generation. Never retry a stale report.

## Revision conflicts

Only for subscribed apps with both flags on, a `setChatChips` revision mismatch may include
`parameters.current_revision_source` (`set` or `dismiss`) for a positive, valid revision with the
same binding. An absent field or zero revision proves nothing. Only a set exactly one revision ahead
with the same expected binding can confirm progress past a lost response. Recheck eligibility and use
both preconditions again. A set does not identify the writer's particular request.

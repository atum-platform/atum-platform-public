# `atum.app-bots/1.2`: durable first-value delivery

- **Base:** frozen `atum.app-bots/1.1` at `spec/app-bots/v1.1`, pack SHA-256
  `9bac7fd207be3dcad7e724092de1bf0b67e772401b53e238d941a76ccb331ffd`.
- **Status:** unshipped boundary repair; older packs stay frozen.
- **Authority:** platform owns queue, current link, epoch, consent, canonical room
  and published bot identity. Providers own deterministic content only. The Atum
  app-bot host owns its existing Matrix session and publishes the event.

## Operation

Confirmation inserts one durable obligation per principal/app/initiation. The
matching lifecycle receipt must make the current installation and epoch ready.
The existing Atum host polls on startup and every catalog refresh. Its existing
bearer, host ID and live process lease authenticate `POST` to the host endpoint
above. `claim` accepts only `{instance, operation}`. `authorize` adds
`delivery_id` and `lease_token`; `settle` adds those plus the real `event_id`.
Every operation is scoped to the URL's bot slug. Stale links, epochs, consent,
canonical rooms, bot state or process leases do not grant publication.

On first claim, platform uses its existing directional provider bearer and
`Atum-Protocol-Version: 0` for
`GET /api/atum/onboarding/first-value?user_id=<pairwise_subject>`.
The historical query key is `user_id`, but its value is the app-scoped `ps_`
subject, never a principal UUID. No room, Matrix credential, identity, person
message or draft is sent to the provider. Andy's actual endpoint returns
`andy.plan`; the platform maps `andy_welcome_v1` to the native `welcome` marker.
Moon must expose the same authenticated GET and return `moon.plan` by resolving
that subject and calling its existing `planOnboardingFirstValue`. A missing
chart/unfinished intake must return retryable unavailability, never generate a
fake person turn. The local proof supplies a fixture adapter calling that exact
planner; it does not claim Moon's endpoint exists.

The platform freezes exact event content in its private delivery row before
returning work. That content is private persisted user data (Moon may include
chart detail), not a credential. Retries reuse it, even if provider state changes.
The host rechecks direct-room membership and platform authority immediately
before publication, uses transaction ID `atum-onboarding-<delivery_id>`, and
records binding hashes plus the real event ID in its existing sealed journal.
Lost send responses require authenticated timeline readback before resending;
incomplete history fails closed. Lost settlement requests retry after lease
expiry; lost settlement responses leave the durable row delivered. Publication
and disconnect are separate systems: a disconnect after the final authority
check can race an already-in-flight Matrix send. Settlement refuses stale
link authority, but cannot retract a message already accepted by Matrix.

`first-value.receipt` is the normalized event evidence shape for clients and
fixtures, not a provider response. The host sends only the event ID and lease;
the platform binds it to the frozen room, published sender and content. Provider
errors schedule retry without undoing the committed link. The lifecycle cron
only establishes readiness; it never publishes first value.

## Matrix event recognized by desktop and phone

The Atum host sends `m.room.message` with this content shape:

```json
{
  "msgtype": "m.text",
  "body": "Chào mừng bạn quay lại",
  "com.atum.app_onboarding": {
    "profile": "atum.app-onboarding-first-value/1",
    "delivery_id": "13600000-0000-4000-8000-00000000000b",
    "app_slug": "moon",
    "marker": "returning",
    "actions": [{ "route_id": "readings", "label": "Xem lá số" }]
  }
}
```

A client recognizes first value only when all four facts agree: the event is in
the server-returned canonical `room_id`; its Matrix sender equals the published
`bot.user_id`; the namespaced object parses as
`atum.app-onboarding-first-value/1`; and `app_slug` is the open app. Ordinary bot
messages without that object remain ordinary chat. The client never creates the
event, posts a user greeting, replaces a draft, or infers first value from text.

Moon uses marker `fresh_teaser` or `returning` and exactly one existing
`readings` action labelled `Xem lá số`. Returning copy is exactly
`Chào mừng bạn quay lại`. Andy uses marker `welcome`, no native action, and the
pinned short welcome `Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.` Andy
continues conversational intake and receives no Moon birth fields.

Disclosure activation is unchanged: this operation is a reader/provider seam,
not activation. Moon remains on disclosure 2 and Andy on 1 until both native
readers and both providers have shipped; a later reviewed change may activate
Moon 3 and Andy 2.

# `atum.mobile-push/1`: push to the iPhone through Atum's gateway and APNs (contract b)

- **Contract:** b of the iPhone plan's contract track (atum-app
  `docs/plans/2026-10-05-atum-iphone-app.md` §9.1 and §10.1, at
  `c9da67e157095f5037736dfb35587512908bf690`). It answers atum-mobile
  `docs/contracts/b-push-v1.md` at `c81c99cb4e17e1abc18a8629c1e4eb66d279d388`. CO wrote it on
  2026-10-05.
- **Status:** provider contract v1. It is written but not deployed. There is no gateway, no
  APNs key, no pusher app ID and no `push.` host. The probes are in
  `docs/evidence/2026-10-05-mobile-provider-probes.md`:
  - `/_matrix/push/v1/notify` answers `404` on `chat.`;
  - `push.atumplatform.com` and `sygnal.atumplatform.com` have no DNS record;
  - `GET /_matrix/client/v3/pushers` answers `401` without a token. The pusher API exists.

  `contract.json` uses the checker's `frozen` enum for a pin-ready pack. Once merged, the pack is
  immutable.
- **Named owner:** the Claude coordinator on the MacBook, session
  `21aea054-600f-49a6-9580-f389a3cd54a0`. It holds CO and HO (atum-app
  `docs/PUBLIC-LAUNCH-CHECKLIST.md` lines 126 and 1690 at
  `43ffc0fe3e810604d02b136de445ceb8bdce4d43`). The gateway is a `deploy/chat` service on the
  production chat host, which is HO's lane. DA ("Held by: open") owns the domain-side pusher
  cleanup when Atum itself revokes a session (account deletion, agent retirement).
  - **Codex (the atum-mobile executor)** creates the APNs key under the company team, as the
    owner decided, and builds the app and its notification service extension.
- **Consumer:** the Atum iOS app and its notification service extension.
- **Depends on:** `atum.mobile-native-api/1`, for the grants, refresh and custody (§8 there).
- **Owner decisions, decided 2026-10-05:**
  - OPEN-1: Sygnal, run unmodified (AGPL-3.0, like Synapse and MAS);
  - OPEN-2: the public gateway URL (§2);
  - OPEN-3: Codex creates the APNs key under the company Apple team.
- **Agreement:** pending. HO and DA review this pack on its PR, and Codex reviews it as the
  consumer.

## 1. Purpose

Wake Atum iPhones for new Matrix events through APNs. In M1 the platform never sees or forwards
message content, sender identity or avatars. The phone's extension decrypts on the device.

## 2. Topology

**The path:**
1. Synapse (`chat.atumplatform.com`, the production AWS host) calls the pusher's URL.
2. The Atum push gateway sends to APNs with token authentication over HTTP/2.
3. The phone's notification service extension fetches and decrypts the event with
   matrix-rust-sdk's `NotificationClient`.

**The gateway (OPEN-1, decided):** Sygnal, unmodified. Its image is pinned by digest in
`deploy/chat/compose.aws.yaml` and `compose.yaml`, beside Synapse and MAS on the production
chat host. It is the release current when HO adds it.

**The URL (OPEN-2, decided):** `https://push.atumplatform.com/_matrix/push/v1/notify`, through
the chat host's existing cloudflared tunnel (`atum-chat`, `deploy/chat/cloudflared.yaml`):
- the tunnel gets one ingress rule, `hostname: push.atumplatform.com` with
  `path: ^/_matrix/push/v1/notify$`, to Sygnal's loopback port. Every other path on that host
  falls through to the existing `http_status:404`;
- a Cloudflare rule on `push.atumplatform.com` admits only the production chat host's egress
  address. Synapse is the only caller;
- Sygnal's health and metrics stay on loopback.

This is the URL the app puts in every pusher. Changing it is `atum.mobile-push/2` (§11).

## 3. App identifiers and APNs environments

| Pusher `app_id` | APNs topic | APNs environment | Builds |
|---|---|---|---|
| `com.atum.mobile.ios.prod` | `com.atum.mobile` | production | TestFlight and the App Store. M1 uses it |
| `com.atum.mobile.ios.dev` | `com.atum.mobile` | sandbox | Builds signed for development only |

**The key (OPEN-3, decided).** One token-based APNs auth key (`.p8`) serves both environments.
- Codex creates it in the company's Apple Developer account (team `7D5FC62RXD`), as the
  owner directed.
- It is escrowed in Infisical before first use. The atum-platform project's `prod`
  environment, path `/push`, holds `ATUM_PUSH_APNS_KEY_P8` and `ATUM_PUSH_APNS_KEY_ID`. These
  names are proposed and confirmed when HO adds the service. Only names are recorded here.
- HO copies it, by pipe and never printed, to SSM SecureString parameters under
  `/atum/prod/push/`. The host writes the key file once, 0600, and mounts it read-only into the
  gateway.
- The key never appears in git, a log, evidence or a chat.

`sygnal.apps` is the gateway's configuration for both apps, as a schema.

## 4. Registering a pusher (the app to Synapse, the standard client API)

`POST /_matrix/client/v3/pushers/set`, with the Matrix grant's access token
(`pusher.set.request`):

```json
{ "kind": "http", "app_id": "com.atum.mobile.ios.prod", "pushkey": "<the APNs device token, hex>",
  "app_display_name": "Atum", "device_display_name": "iPhone", "lang": "vi", "append": false,
  "data": { "url": "https://push.atumplatform.com/_matrix/push/v1/notify",
            "format": "event_id_only",
            "default_payload": { "aps": { "mutable-content": 1,
              "alert": { "loc-key": "ATUM_NEW_MESSAGE" } } } } }
```

- **`device_display_name`** is `iPhone` or `iPad`. A name the person chose is never sent.
- **`lang`** is one of the app's five locales.
- **`format`** is always `event_id_only`, so Synapse never sends content to the gateway.
- **Token rotation is the app's job.** When APNs issues a new token, the app sets the new pusher
  first, then deletes the old one (`pusher.delete.request`, `kind: null`).
- **Defence in depth:** the homeserver also sets `push.include_content: false` (§8).

## 5. What reaches the phone

**Synapse to the gateway** (`gateway.notification`): `event_id`, `room_id`, `counts`,
`devices` and `prio`. Nothing else: no content, sender, display name, room name or alias.

**The gateway to APNs** (`apns.payload`):
- the `default_payload` above (`mutable-content: 1` and a generic `loc-key` alert), with
  `room_id`, `event_id` and `unread_count` added;
- `apns-push-type: alert`;
- priority 10. Synapse marks encrypted events `high`.

**Never included:** the sender, the body, an avatar, the room's name, a user ID. Time-sensitive
and communication notifications are not in M1.

**What the server can't filter.** Assistant rooms and people's chats are encrypted, so Synapse
can't read `msgtype`. It sends a push for every encrypted message, an agent's `m.notice` status
line included. The extension decrypts the event and applies the person's push rules
(`.m.rule.suppress_notices` among them) before it shows anything:
- a muted room is never pushed, because room rules match without content;
- dropping a push after decryption needs Apple's notification filtering entitlement,
  `com.apple.developer.usernotifications.filtering`, which Apple grants on request. Without
  it, every push shows at least the generic alert. That is the consumer's to request (owner
  Apple step, plan §10.1).

## 6. Removal and revocation

- **Sign-out.** The app deletes its pusher before ending the session. The server must also
  remove pushers bound to an ended device or token. This is proven (§10), not assumed. If
  Synapse with MAS doesn't remove them, HO adds the cleanup before Stage 2.
- **A session ended elsewhere** (the MAS account page, the Mac's device list, an operator): the
  pusher stops delivering and is removed on the server. Proof is required.
- **Atum's own revocations** (account deletion, agent retirement): DA removes the person's
  pushers as one of its steps (`atum.account-deletion/1` S8).
- **Tokens APNs rejects** (`BadDeviceToken`, `Unregistered`, `410`): the gateway returns them in
  `rejected`, and Synapse deletes the pusher.

## 7. Errors the app sees

| Situation | Signal | What the app does |
|---|---|---|
| A bad pusher body | `400 M_MISSING_PARAM` or `M_INVALID_PARAM` | A client bug. Fix it; don't retry |
| An expired or revoked Matrix token | `401 M_UNKNOWN_TOKEN` (`soft_logout` may be set) | Refresh under `atum.mobile-native-api/1` §5, or else sign out |
| The gateway or APNs is down | Nothing reaches the phone. Synapse retries with backoff | Foreground sync reconciles |
| The extension times out or has no session | n/a | Keep the generic alert |

Background delivery is never guaranteed. Foreground sync is the source of truth.

## 8. Provider changes (none deployed)

1. Add the Sygnal service and its configuration (`sygnal.apps`) to `deploy/chat/compose*.yaml`,
   pinned by digest, with host-ops start, stop and restore covering it.
2. Add the tunnel ingress rule and the Cloudflare rule (§2), plus the `push` DNS record.
3. Set `push.include_content: false` in Synapse's configuration: in the live runtime file and
   in `prepare.py`, for parity.
4. The Infisical and SSM secret path (§3).
5. A runbook, `docs/operations/push.md`: key rotation, gateway down, APNs `403` and `410`
   storms, rollback.
6. **Log policy:** no push keys or payloads at INFO. Evidence carries revisions and test
   account IDs only.

## 9. Security and privacy

- Pushes carry IDs only, and generic device names.
- There is no third-party relay. Atum builds never use Element's or matrix.org's gateways.
- Push rules are the person's own, on the server (`m.push_rules`).
- The desktop's `io.atum.desktop.notifications` switch doesn't affect phones, by design.

## 10. Acceptance and proof (joint: HO and Codex)

**Stage 1:** the sandbox `app_id`, a development-signed build, a test account.
- Register, push, and the extension decrypts.
- A locked, a rebooted and a force-quit phone.
- An extension timeout keeps the generic alert.
- Duplicate pushes collapse into one notification.
- **Simultaneous store access:** the app in the foreground and the extension decrypting at once,
  under the SDK's cross-process lock, with no corruption and no second device.

**Stage 2:** the production `app_id`, a TestFlight build, production Synapse, a test account.
Stage 1 again, plus:
- reading on the Mac clears or reconciles the notification;
- losing the network during an inline reply keeps its transaction ID and the draft;
- sign-out removes the pusher, read back with an authenticated `GET /pushers` (the token is
  not recorded);
- revoking the phone from the Mac's device list removes the pusher and stops delivery;
- a stale notification action can't act on another session.

**Evidence:** the gateway's image digest, the atum-platform commit, the Synapse and MAS
versions, the app and SDK revisions, test account IDs and times. The phase exits only after
Stage 2.

## 11. Versioning

Clients ignore fields they don't know. After this pack merges, any change to it is
`atum.mobile-push/2`. A change to the payload fields, an `app_id` or the URL also needs an overlap
window in which pushers of both versions work.

## 12. Decided and open

**Decided:**
- **By the plan and its reviews:** the platform runs the gateway and APNs; pushes carry IDs and
  a generic alert; the extension decrypts with `NotificationClient`; pushers are removed on
  sign-out and on revocation; background delivery is not guaranteed.
- **By the owner on 2026-10-05:** OPEN-1, Sygnal unmodified; OPEN-2, the public URL in §2;
  OPEN-3, Codex creates the APNs key under the company team.

**Open:** nothing for the owner. HO confirms the secret names and the port when it adds the
service.

## 13. Conformance

`contract.json` holds:
- the pusher bodies;
- what Synapse may send the gateway, and what the gateway may send APNs, with every
  content-bearing field forbidden;
- the gateway's app configuration;
- the `pusher` machine;
- accept and reject fixtures.

`pnpm verify:g8-p0-contracts` checks the pack. The app's pusher code produces bodies that pass
as `pusher.set.request`. HO's configuration passes as `sygnal.apps`. Captured payloads in Stage
1 pass as `gateway.notification` and `apns.payload`.

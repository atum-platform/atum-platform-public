# `atum.mobile-push/1.1` — preserve APNs hex device tokens

- **Status:** frozen on merge; additive configuration amendment, built not live.
- **Base:** `atum.mobile-push/1`, `../v1`, SHA-256 `1766e34a028e7dd1393812c3c62d792905b876f58215704af53f13ec10ff4184`.
- **Rule:** all v1 types, messages, directions, routes, privacy restrictions and
  pusher lifecycle rules remain in force. This focused pack restates only
  `apns_app`, `sygnal.apps` and its configuration direction, adding the required
  `convert_device_token_to_hex: {const: false}` field. It supersedes v1's
  configuration field list only; legacy configurations must be re-rendered.
  No frozen v1 file is edited. Pin and validate both packs together.

The app's `pushkey` is the APNs device token as **lowercase hex** (v1 README §4),
not base64. Unmodified Sygnal v0.17.0 defaults conversion to true: it base64-decodes
that string and hex-encodes the result before constructing the APNs request.
For a 32-byte token, its 64 hex characters become 48 unrelated bytes (96 hex
characters). Set **`convert_device_token_to_hex: false`** for both app IDs:

| App ID | APNs platform | Topic |
|---|---|---|
| `com.atum.mobile.ios.prod` | `production` | `com.atum.mobile` |
| `com.atum.mobile.ios.dev` | `sandbox` | `com.atum.mobile` |

This preserves the exact 64-character string passed to
`NotificationRequest.device_token`; no client token-format change is needed.
[Upstream conversion rule](https://github.com/element-hq/sygnal/blob/v0.17.0/sygnal/apnspushkin.py#L218-L225).

Fixtures accept both configured apps and reject a missing, true, numeric zero or
string flag on either app, as well as an inline key and the wrong team. The
renderer additionally retains its fixed mounted key path, per-app platform mapping
and quiet logs. All non-configuration fixtures remain in the pinned base.

Validate with `python3 spec/_tools/contract_pack.py spec/mobile-push/v1.1`,
`node spec/_tools/contract_pack.mjs spec/mobile-push/v1.1` and
`pnpm verify:g8-p0-contracts`. Offline byte-seam and host-probe tests live in
`deploy/chat/test_push_sygnal.py` and `deploy/chat/test_aws_host.py`.
Deployment follows `docs/operations/push.md`: coordinator review/merge, dry-run,
plan, then apply and real-device acceptance. A fake-token rejection cannot prove
that a real device token delivers.

# `atum.mobile-native-api/1.2`: cloud at sign-up (text amendment to `/1.1`)

- **Row:** cloud at sign-up (owner, 2026-10-19). Authored on 2026-10-19 on the platform's `feat/cloud-at-signup` branch.
- **Base:** `atum.mobile-native-api/1.1` at `spec/mobile-native-api/v1.1`, pinned `aa7c9df2c736bbb0e34ccfcba4de5b5e26a4048bd3b7857c866479dbc11432ef`. Neither it nor `/1` is edited.
- **Specified by:** `atum.cloud-first-use/1.1` at `spec/cloud-first-use/v1.1`, pinned `fc4af91bbb833b821ffce90120b69e56740109fa75ee12544bbbbec3b86276c9`.
- **Status:** unmerged 1.2 candidate; frozen when merged, and never edited after.

## Changes to the route table

| Operation | Was | Now |
|---|---|---|
| `POST /assistant` | request `{}` | request `{}` or `{disclosureVersion}` (cloud-first-use/1.1 A1); response unchanged |
| `GET /agents` | rows as `agent_entry` | the default agent's row may add `cloud_signup` (cloud-first-use/1.1 A4); `agent_entry` already allows additional keys |

A phone that sends `{}` and ignores `cloud_signup` is unchanged. A phone that shows the cloud consent line sends `{disclosureVersion}` with the version it showed and may say "getting ready" for `pending_trust` and "no seat right now" for `capacity`.

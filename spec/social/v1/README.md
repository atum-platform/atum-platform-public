# Atum social contract v1

`atum.social/1`, fixture profile `s5.1-social-v1`, is the frozen S7 provider
boundary required by the S5.1 direct-connection slice. It is additive to
`atum.local-macos.hosted-messaging/1`; it does not change message or attachment
bytes.

The provider model is deliberately adapted from shipped authority:

- `atum.handles` owns the public profile and a new opaque `social_profile_id`;
- one directional `atum.contacts` row is a pending request and reciprocal rows
  are connected;
- `atum.blocks` remains the authoritative pairwise send denial;
- `atum.ensure_direct_conversation` remains the sole direct-thread minter;
- `atum.account_memberships.id` is the account epoch; and
- the new ledger and operation rows add only projection replay, monotonic
  versions, and idempotency around those authorities.

All unavailable lookup causes have exactly the fixture in
`fixtures/lookup-unavailable.response.json`. A blocked peer cannot distinguish
block, missing account, privacy, policy, or inactive membership. Auth subject
UUIDs, email, phone, and denial reason never appear in this contract.

The SQL migration freezes the underlying RPC behavior and the source routes
project it through the existing desktop bearer/error boundary. Production
migration application and deployment are outside this source-only slice.

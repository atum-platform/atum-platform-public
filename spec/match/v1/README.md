# Atum app-match v1 (migration-only)

`atum.match/1` is the language-neutral, server-to-server discovery contract
used by a short-lived migration adapter. It answers one question: do the
calling Atum member's already-verified identifiers resolve to exactly one
existing account in the target app?

The answer may decide whether Atum offers a Connect card. It is never authority
to link, merge, authenticate, or disclose an app account. A durable link still
requires the app to authenticate its own account holder and issue a short-lived
`atum.claims/1` claim.

## Privacy and authority invariants

1. Browser code never calls the probe. Both services authenticate the channel
   independently of this payload and enforce their own kill switch and quota.
2. Atum sends only identifiers that its Auth provider reports as verified. The
   target app compares only identifiers whose ownership it has independently
   verified. User-supplied probe values are forbidden.
3. The services share a purpose-scoped 32-byte `ATUM_MATCH_KEY`, never the Atum
   membership fingerprint key. Keys are random, versioned, rotated separately,
   and never derived from one another.
4. Normalize email with trim, Unicode NFKC, and lowercase. Normalize phone to
   canonical E.164. Compute unpadded base64url of
   `HMAC-SHA256(key, "atum.match/v1\0" + kind + "\0" + normalized)`.
5. A success response contains only `matched: true|false`. If the supplied
   fingerprints resolve to different app accounts, the provider returns the
   typed `match_ambiguous` error rather than treating failure as no match.
6. Neither service logs identifiers, fingerprints, provider account IDs, raw
   request bodies, claim tokens, or full URLs. Counts and typed outcomes only.

The schema and canonical vectors in this directory are frozen for this
migration adapter. This profile is not a general contact-discovery capability
and must not be advertised as one.

Run `pnpm verify:match-v1` from the repository root.

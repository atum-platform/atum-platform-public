# Audience-of-1 v8 — exact-byte agent grant delivery

S1e freezes the additive `atum.agent-grant-delivery/1` executable-authority envelope at
`@atum/protocol` `0.7.8`. The envelope base64url-transports the exact PostgreSQL-authored UTF-8
bytes already signed under `atum.agent-grant.v1\0`. Consumers verify those bytes before strict JSON
scanning and never normalize or reserialize them.

This pack also amends proposal replay responses to report any durable grant state. Ordinary v4/v7
grant acknowledgements remain lifecycle metadata; they are not executable authority. Old companions
may continue to read that metadata but fail closed because they cannot fetch this profile.

- `agent-grant-delivery-contract.json` is the frozen UTF-8 artifact.
- `PINNED-SHA256` pins its exact bytes.
- TypeScript, Python, and Swift validators verify Ed25519 over the same NFD bytes and reject every
  adversarial vector after the mandated decode/verify/scan order.
- `seam.ts` exchanges real canonical outer frames and proves the decoded NFD command/path bytes are
  unchanged in both directions.

Never edit v1–v8 frozen artifacts in place. Amend with a later version and pin.

# Atum brain embedding meter v2 (unshipped)

Status: frozen but unshipped native ManagedBrain amendment to the v1 financial
boundary. Migration 0262 and the private gateway route remain unchanged and
source-dark. This pack does not authorize activation, provider spend, customer
debit, migration apply or deployment.

## Why v2 exists

Pinned GBrain owns chunking and current-query bytes. Those bytes do not exist
until its OpenRouter-compatible client constructs the HTTP request. A v1-style
capability placed directly in a persistent child environment would therefore be
bound before the runtime knew the exact batch digest, and one child credential
could span multiple logical batches. Production must not guess a payload from a
page body or precomputed chunks to make that shape appear valid.

V2 adds only a private process boundary. Each account `PostgresGbrain` owns a
loopback HTTP adapter in the same server process. GBrain receives an ephemeral
local bearer and loopback base in its scrubbed child environment. Neither is an
Atum capability or provider credential. The adapter observes the exact native
`/embeddings` body, normalizes omitted `dimensions`/`encoding_format` exactly as
the gateway does, computes the canonical digest, then binds one `embcap_v1_…`
capability before forwarding to the unchanged private gateway. The raw Atum
capability never enters GBrain config, argv, logs, files or a sandbox.

## Exact native paths

- Model is `openrouter:baai/bge-m3`; wire model is `baai/bge-m3`; width is
  1024; encoding is float. The pinned client may omit the two optional wire
  fields, so both adapter and gateway normalize to
  `{"dimensions":1024,"encoding_format":"float","input":[...],"model":"baai/bge-m3"}`
  before SHA-256.
- Indexing uses only `gbrain embed <slug>`. `ManagedBrain` supplies the trusted
  owner, live control revision, ingestion operation UUID, a SHA-256 source
  identity, an object/revision/content digest and the server-owned ceiling.
  One-page indexing may produce only one native provider batch in this slice.
- Current-query recall uses the existing native `search` operation. Search
  cache is disabled, expansion is absent, and the binding uses the retrieval
  request UUID plus the trusted agent principal. Native keyword search remains
  the truthful result when embedding is disabled, refused or unavailable.
- Exact retries of the same observed batch reuse its capability and the
  gateway's durable operation/result. A different body under the active work is
  refused. Migration 0262 continues to fence exactly one provider dispatch and
  one hold/settlement per logical operation.

## Acknowledgement and cancellation

For `index`, the runtime acknowledges only after the native command commits and
a separate database read verifies that every current chunk for the exact slug
has a non-null 1024-wide vector matching its current text hash. For `query`, the
runtime acknowledges only after the native search operation successfully
consumes the returned vector and produces its bounded result. If either process
dies first, the gateway result stays replayable; it is not regenerated or
charged again.

The caller's total recall deadline remains authoritative. Abort, Off and Forget
cancel the account process and adapter fetch; the capability is revoked and
0262 suppresses any late vector while retaining only body-free financial
evidence. A result calculated before the final durable privacy read is discarded.

## Activation boundary

Account embedding configuration is absent/off by default and contains only the
private gateway base and a server-owned per-operation ceiling. It contains no
OpenRouter key or Atum capability. Paid/customer activation remains blocked
until the parent retains an actual attributable provider receipt and a semantic
Vietnamese canary for this exact BGE-M3/1024 route. Deterministic vectors prove
transport, persistence and isolation only; they do not prove semantic quality.

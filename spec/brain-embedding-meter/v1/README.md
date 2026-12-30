# Atum brain embedding meter v1

Status: frozen provider/runtime boundary for migration 0262. Source ships dark.
Customer-funded activation requires both the parent’s native GBrain URL/auth proof
and an attributable OpenRouter receipt proving the selected embedding route’s
model, endpoint, token count, final cost and correlation. A configured key or a
public list price is not that proof.

## Purpose and non-purpose

This contract lets one already-authorized managed account brain call the private
gateway route `POST /atum/brain/v1/embeddings`. The existing GBrain OpenRouter
recipe points `OPENROUTER_BASE_URL` at a gateway base ending
`/atum/brain/v1` and receives a short-lived Atum capability in the recipe’s API
key slot. The real OpenRouter key remains only in the gateway.

This is not a user authentication token, chat grant, wallet, provider selector,
generic job framework, collector, corpus backfill, repair budget or UI. It cannot
name an account, payer, cost, price, provider URL, fallback, expansion, reranker
or chat endpoint. Only `/embeddings` exists under this base.

## Exact trusted caller wiring

The managed-runtime owner must perform these steps after its existing
MAS/controller authority has derived the human owner and after it has read an
`on` `brain_memory_control` revision:

1. Bind one logical native provider batch: `index` or `query`; a body-free source
   identity/revision; one stable operation key; and an account budget ceiling.
   Version 1 allows at most 32 inputs, 2,000 conservative input tokens per item,
   and 32,000 total. Backfill, expansion, reranking and maintenance are absent.
2. Construct the expected canonical request as UTF-8 JSON with sorted keys and no
   insignificant whitespace:
   `{"dimensions":1024,"encoding_format":"float","input":[...],"model":"baai/bge-m3"}`.
   A scalar native input normalizes to a one-item array. Compute SHA-256 over
   those exact bytes. This digest, never the input, crosses the control RPC.
3. Generate 32 cryptographically random bytes and encode them as unpadded
   base64url after `embcap_v1_`. Call the service-role-only
   `atum_private.brain_embedding_capability_bind` with the token SHA-256, expected
   payload digest and trusted binding. The raw capability is never stored.
4. For only that bound call, place the raw capability and private gateway base in
   the child process’s memory/environment. They are absent from durable GBrain
   config, argv, logs and user/sandbox state. Do not change a process-global token
   while another operation is active. Version 1 uses one capability per native
   provider batch; later parallel batches receive distinct bindings and keys.
5. After GBrain durably installs the returned vector(s), call
   `atum_private.brain_embedding_result_ack(owner, operationKey, payloadDigest)`.
   Acknowledgement deletes private vector replay material. A later ordinary retry
   cannot regenerate it or charge again; loss after acknowledgement is an
   explicitly operator-funded Atum repair. An index item claim remains permanent;
   a query acknowledgement releases its transient item claim so a later fresh
   query with a new operation identity remains separately paid work.

Missing control authority, absent/expired/revoked capability, absent OpenRouter
service key, absent activation flag, mismatched revision or missing control row
fails closed. The gateway does not fall back to MAS user auth, an operator token,
chat hooks, keyword-derived payer identity or another paid model.

## Server-pinned route and money

- Native request model: `baai/bge-m3`; width: 1024; float encoding.
- Gateway upstream: `https://openrouter.ai/api/v1/embeddings` with only
  DeepInfra, no fallback and data collection denied. The exact endpoint variant
  still needs the parent’s native/paid proof before activation.
- Immutable fixture tariff: USD 0.01 per million input tokens, version
  `openrouter-public-2026-10-20:deepinfra-bge-m3`.
- Conversion is the existing `Rates` policy: provider USD first rounds up once to
  micro-USD, then to integer micro-Protons using the operation’s pinned FX and
  markup. Verified cost zero is zero. Missing/invalid cost is never zero.
- A request holds a conservative input bound with the existing 20 percent safety
  margin. Insufficient available balance stops before provider dispatch.
- Actual verified cost settles at most the existing hold. An overrun is recorded
  as Atum-absorbed and suppresses the result; there is no debt or second hold.
- `atum_repair` is a typed payer class but v1 binding refuses it until a bounded
  operator-funded provider budget exists. It can never debit the customer.

The financial operation, attempt and item-claim tables contain only identity,
digests, pinned tariff/route metadata and cost evidence—never input text or
vectors. The private result table is the sole vector replay store. It is deleted
on acknowledgement and on Off/Forget.

## Durable states and recovery

`queued → reserved → dispatched → evidence-recorded → settled` is the success
path. `released`/`cancelled` and `reconciliation-pending` are terminal or held
alternates. The database persists `dispatched` before HTTP and grants exactly one
caller the dispatch fence. Concurrent/restarted duplicates read the durable state
or result and cannot POST or charge again. The same owner/operation key with a
changed canonical body conflicts. Account-local item claims prevent a different
request ID or reshaped batch from purchasing the same vector identity again.

A proved clean 400/401/403/404/422/429 releases once; version 1 does not
automatically retry it. Timeout, broken body, 5xx, invalid vector/model/width,
missing/malformed cost or unknown outcome becomes `reconciliation-pending`; the
hold remains for 15 minutes and provider dispatch is never retried. Matching
authoritative evidence may settle while held. After the deadline, only explicit
`brain_embedding_reconcile_release` releases it and records Atum-absorbed
uncertainty. Evidence found after release is retained body-free and charges zero.
Full hold is never called actual cost.

Migration 0262 excludes attached holds from both `ledger.settle_stale_usage_hold`
and `ledger.release_stale_holds` while preserving both functions’ behavior for
all other holds, including callers from older gateway builds.

Off/Forget uses 0259 first. Undispatched work releases; dispatched work is marked
for suppression. Attributable final usage may settle once, but no late vector is
published. A separate final publication read rechecks the 0259 revision after
settlement and immediately before new or replayed vector bytes leave the gateway.
Off followed by On cannot resurrect an earlier revision. Forget
deletes result material and retains the body-free financial/audit record. It does
not claim physical backup/WAL erasure.

## Activation and deferred work

`ATUM_BRAIN_EMBEDDINGS_ENABLED` defaults false. Do not enable it until the parent
retains the native request proof and attributable real cost receipt. Corpus
backfill, managed-runtime capability injection, collector scheduling, UI/status,
advanced operations, provider-route migration, repair funding and production
deployment are follow-up owners. Keyword recall remains the honest fallback when
this route is disabled, unfunded or unproved.

The pack is pinned by `PINNED-SHA256` and checked independently by
`spec/_tools/contract_pack.py` and `spec/_tools/contract_pack.mjs`.

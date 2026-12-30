# ADR-0001: Bot API placement and Matrix transport

Date: 2026-10-26

Status: accepted for v1

## v1.1 amendment (2026-10-26)

The placement decision stands, but v1.1 removes the speculative transport abstraction from the
runtime contract. V1 ships MAS client login plus `/sync` only, is DM-only, and records only the
per-app `legacy_turn|bot_api` mode read at admission. There is no `transport.state`, Application
Service enum, cutover epoch/cohort choreography, callback path, signed Atum binding, application-layer
payload sealing, native keyboard renderer, delivery-status UI, or group implementation.

Shell returns outbound success at durable reservation. The host publishes asynchronously with a
stable Matrix transaction id and read-back for uncertain sends. Shell—not the host—fetches and
validates remote `sendPhoto` URLs before reservation. Webhook heads stop blocking after two hours of
continuous retryable failure and become `terminal_not_received`.

These removals do not reject a future Application Service. They keep that decision in this ADR until
an encrypted-room spike proves it, without making current SQL, host adapters, public Updates, or app
integrations carry unused transport state.

## Context

Atum needs a Telegram-shaped application boundary without duplicating Matrix identities, exposing
device keys to serverless routes or coupling apps to Matrix ingestion. The existing bot host already
owns MAS client sessions, encrypted `/sync`, pinned devices, room scanning and publication. Shell
already owns authenticated API admission and private database RPC. A Matrix Application Service can
reduce invite latency, but encrypted sync-less operation requires a secured cross-host transaction
receiver plus still-experimental MSC3202/MSC2409 crypto transport on the pinned Synapse path.

## Decision

Place public Bot API/file/callback routes and validation in Shell. Place durable allocation, queues,
leases, fences, credentials, epochs and cutover authority in private database functions. Place Matrix
I/O, webhook delivery and media transport in the existing bot host.

V1 retains per-bot MAS client login plus `/sync`. The host fixes invite handling within that model.
Matrix ingestion is represented internally as `client_sync|appservice`, but source uniqueness,
admission, public Updates, queue semantics and consumers are transport-neutral. Only one ingress
authority may produce turns for a bot/epoch.

An Application Service is a later separately accepted upgrade after plain-room and encrypted-room
spikes prove exact existing-user masquerade, secure reachability, durable transaction intake,
MSC4190 device use, encrypted event/key delivery, restart recovery and no dual dispatch. It does not
change the public Bot API if those invariants hold.

## Alternatives rejected for v1

- A new always-on Bot API service: duplicates existing authority and expands operations before the
  text slice is proven.
- Shell-delivered webhooks or Matrix keys in Shell: serverless fire-and-forget is not durable, and
  private device keys must remain with the host.
- Immediate Application Service migration: adds experimental E2EE transport and two-host networking
  to a contract that can ship independently.
- A second Matrix bridge bot: breaks stable identity, room history, catalog pinning and trust.

## Consequences

The first slice can reuse production-shaped identities and mature `/sync` crypto. Invitation latency
must be fixed and accepted in H1. Shell routes remain thin and cannot wait for model inference.
Internal source refs may contain Matrix identifiers, but strict public schemas and leak conformance
prevent them from reaching apps. A future Application Service cutover requires an authority epoch,
freeze/drain/reconcile and explicit client-session revocation; it is not a silent configuration flip.

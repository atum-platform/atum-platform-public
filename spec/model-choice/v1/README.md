# atum.model-choice/1

Owner AI settings for the Mac, platform, controller and iPhone. This pack defines
the wire; it does not enable connections, cloud answering or spending.

## Storage and precedence

`model.choice` is owner-private room account data `io.atum.model`, never a room
state event. Legacy `{model}` means Atum with default effort. V2 is
`{v:2, source:atum|connection, model, connectionId?, effort?, agents?}`. A
connection requires its id; an Atum choice must omit it. `agents` maps agent
principal UUIDs to complete v2 entries. Partial entries and malformed keys fail.
`agent.default` is owner account data `io.atum.agent_model_default`, keyed by the
same principal. Resolution is room `agents[A]`, room choice, assistant default,
then Atum default, in that order. Missing effort means that model's default.

Installed 0.18.x readers continue reading `content.model` and ignoring added
keys. New readers accept the legacy shape but reject incomplete v2 content;
they must never reinterpret a malformed connection as an Atum choice.

## Offer and custody

`agent.models` has `kind: atum.agent-models/1`, Atum model descriptors,
connections and runtime descriptors. A model exposes its supported product
efforts (`low`, `medium`, `high`, `max`); an empty list hides the effort control.
`mac:<deviceServiceId>` runtimes carry optional `appVersion`. Missing versions
are representable for old Macs, but count as too old at the mixed-fleet gate.

Plan, local and custom connections are `thisMac` and advertise only Mac
runtimes. API keys can be `thisMac` or `account`; account keys use the fixed
OpenAI, Google, Anthropic or OpenRouter catalog. A connection is not necessarily
connected on another Mac. Offer availability is not permission to use it.

A connection choice is honored only when **every Mac that can answer for the
agent** advertises appVersion >= 0.18.4. Missing/older versions block the picker,
preserve its previous choice, and show "Update your other Mac first". Offline
Mac-only choices wait visibly. No silent fallback may charge Protons. Consumers
must apply the fleet gate; the shape checker cannot infer live lease eligibility.

`byo.grant` names only the connection and fixed provider/model/effort. Gateway-only
decryption is required; the sandbox never receives a provider key. Routes in
`contract.json` are declarations for future slices, default off. POST credential
ingress is a separate TLS encrypt-only API, not one of these sanitized messages.
The pack does not amend `agent-home/1.1` or `cloud-execution/1.1`.

## Privacy and source stamps

Every direction recursively forbids field names matching `*secret*`, `*token*`,
`*api_key*`, `*authorization*`, `*password*`, plus `baseUrl`, `endpoint` and `url`.
Wildcard matching is case-insensitive, including array elements and typed maps.
Model ids cannot contain a URL scheme. Fixtures use synthetic canaries only.

`answer.source` is the value of `io.atum.answered_with`: `{source:atum|own,
effort?}`. It has no connection/provider/plan label. The entire key is omitted
when any non-owner human is in the room. The owner resolves labels locally.
The existing `io.atum.turn` remains a UUID marker and is not extended.

## Effort vocabulary

`fixtures/effort-vocabulary.json` covers every gateway alias at this checkpoint,
including internal `default`, `hatch` and `google-protected`. The release lane's
gateway change now accepts low/medium/high for the OpenAI aliases and emits
OpenRouter's `reasoning.effort` itself. Those are the available product levels;
the Hatch and Google aliases advertise none. `max` maps to null everywhere: no live
provider vocabulary check or per-effort cap has been performed. A later additive
version may enable it only after both are recorded. Never forward client reasoning
objects, extra_body, credentials or endpoint overrides.

## Verification and versioning

Run `pnpm verify:model-choice-contract`: both independent standard-library
checkers, focused harness mutation tests and the Zod consumer conformance test.
The protocol mirror must accept every accepted fixture and reject every rejected
one. Field patterns and typed dictionary values are enforced by both checkers.
Vocabulary tests parse the gateway YAML as data, not source text.

After merge this pack is immutable. Additive optional fields/messages/enum values
require a new minor version with the base pin; changed meaning or narrowed accepted
shapes require a major version. Consumers vendor the pin and run these fixtures.

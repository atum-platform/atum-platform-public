# `atum.model-choice/1.1`: H-M managed-model authority

- **Base:** `atum.model-choice/1` at `spec/model-choice/v1`, pinned
  `275f382825eb1752d1046aca15dacabd8a22ff324c63c6c6e8aa726f388b1667`.
  Every v1 type, message and fixture is carried byte for byte. Version 1.1 adds
  the server provider snapshot, CAS/replay write, managed grant, closed errors,
  policy map and implementation-time OpenRouter evidence.
- **Profiles:** `atum.model-choice/1.1`, `atum.managed-model-policy/1` and
  `atum.model-grant/1`.
- **Consumers:** S-A cloud controller/runtime, S-B desktop and mobile.
- **Boundary:** source-only until coordinator assembly. This contract itself
  authorizes no migration apply, alias activation or provider call.

## H-M authority

The authenticated owner and route agent are server-derived. The PUT body cannot
name either. The server stores one choice per `(owner, agent)` with a monotonic
revision and accepted-request replay. A missing row resolves to the server-owned
default, OpenAI GPT-6 Luna at medium effort.

Owner-private Matrix account data remains the user's editing source. A desktop or
phone PUTs its resolved per-agent entry on change and once at startup. The server
copy can therefore lag an older/offline client; until the next PUT, cloud turns
use the last accepted server choice. The platform never reads room state or writes
`io.atum.model` / `io.atum.agent_model_default` itself.

Only `source: atum` is accepted by this provider. Local plans, subscriptions,
custom endpoints and BYO connections remain local or separately gated. No cloud
ChatGPT subscription token, OAuth relay, credential grant or compute-only billing
exception exists.

## Stable policy digest and per-alias budgets

`fixtures/policy-map.json` is canonical JSON with recursively sorted object keys,
UTF-8 and no whitespace. Its digest is
`53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03`.
S-A includes this map digest—not the selected alias or numeric budget—in the
conversation compatibility digest. A smaller-window switch uses legitimate
compression before the next call without reseeding; a later larger model does
not expand beyond its declared row. Any map change is a planned compatibility
revision, never a build-time lookup.

The exact IDs below were present in OpenRouter's public model catalogue on
2026-10-13. `openrouter-catalog-evidence.json` records canonical slugs, provider
bounds, efforts/tools and the full response checksum. Product budgets are smaller
than provider limits and their maximum holds fit the reviewed 20,000,000,000
micro-Proton ceiling at 12,000 bps safety and 40,500 Protons/USD.

| Alias | Exact model | Input / output budget | Efforts | Max hold |
| --- | --- | ---: | --- | ---: |
| `nguyet-thuc` | `openai/gpt-6-luna` | 1,000,000 / 16,384 | low, medium, high | 10,317,213,000 |
| `gemini` | `google/gemini-3.8-flash` | 450,000 / 16,384 | low, medium, high | 19,388,484,000 |
| `glm` | `z-ai/glm-5.3-flash` | 1,000,000 / 16,384 | low, high | 1,985,107,500 |
| `muse` | `meta/muse-spark-1.3` | 256,000 / 16,384 | low, medium, high | 18,936,139,500 |
| `sonnet` | `anthropic/claude-sonnet-5.5` | 120,000 / 16,384 | low, medium, high | 19,626,624,000 |

Every row supports text, image and function tools; the policy exposes the exact
additional file/audio/video modalities reported for that ID so consumers never
infer capability from a family name.

Luna uses the highest reported long-context price tier, not the lower headline
tier. `max`, `xhigh`, `minimal` and `none` are not product choices: accepting a
word does not prove a useful response fits today's output/hold cap.

## Provider API and rollback

GET `…/{agentPrincipal}/models` returns the complete `provider.snapshot`: policy,
saved/default choice, curated rows, current eligibility and exact grant resolution.
An unavailable model remains visible with a closed reason; it is never silently
substituted. PUT `…/{agentPrincipal}/model-choice` uses `requestId` replay,
`expectedRevision` CAS and `policyDigest` fencing. Costs are pinned USD/Mtoken
caps plus the maximum hold; settlement remains provider-reported actual cost.

The managed grant is one alias and effort plus policy digest, input budget,
output cap and maximum hold. An absent saved choice uses internal alias `default`,
byte-equivalent to `nguyet-thuc`; an explicit Luna choice uses `nguyet-thuc`.
The gateway rechecks every bound before upstream I/O. No endpoint, provider route,
credential, token or arbitrary reasoning object crosses the wire.

`revision_conflict` and `policy_changed` require GET then a new PUT.
`request_conflict` needs a new ID only for a new choice. Other closed denials are
not blindly retried; only `unavailable` is transient. Turning
`ATUM_MATRIX_MODEL_CHOICE_SYNC_ENABLED` off closes owner routes only. DA rollback
first restores `["default"]` and drains grants. The down migration refuses while
saved choices/replays exist, so preference is never silently discarded.

## Base v1 semantics carried unchanged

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
the base were declarations; 1.1 implements only the two per-agent provider routes,
still default off. POST credential ingress remains a separate TLS encrypt-only API.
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

`fixtures/effort-vocabulary-provider.json` covers every gateway alias at this checkpoint,
including internal `default`, `hatch`, `google-protected` and the five curated
models. Only explicitly capped efforts are advertised. `max` maps to null
everywhere and may be enabled only by another reviewed version. Never forward
client reasoning objects, extra_body, credentials or endpoint overrides.

## Verification and versioning

Run `pnpm verify:model-choice-contract`: both independent standard-library
checkers, focused harness mutation tests and the Zod consumer conformance test.
The protocol mirror must accept every accepted fixture and reject every rejected
one. Field patterns and typed dictionary values are enforced by both checkers.
Vocabulary tests parse the gateway YAML as data, not source text.

After merge this pack is immutable. Additive optional fields/messages/enum values
require a new minor version with the base pin; changed meaning or narrowed accepted
shapes require a major version. Consumers vendor the pin and run these fixtures.

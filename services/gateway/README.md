# Atum AI gateway

Stock LiteLLM proxy with a thin Atum layer (`atum_gateway/`) that makes every
managed AI call a principal's metered spend in the Proton ledger
(`spec/proton-ledger/v1`). Plan: `docs/plans/2026-09-26-commerce-build.md`, W2.

## Models

Atum serves GPT-6 Luna and GPT-6.1 Terra through OpenRouter. Sonnet 5.5 is the
third shortlist model when the managed catalog and dispatch policy admit it.
The current policy admits the first two rows. The remaining entries are routed
candidates, listed in the default **Show more** order after Sonnet.

| Alias | Name | State | Exact OpenRouter model | USD/Mtok cap in / out | Input / output budget |
|---|---|---|---|---|---|
| `nguyet-thuc` | GPT-6 Luna | default | `openai/gpt-6-luna` | 0.20 / 0.75 | 140,000 / 65,536 |
| `nhat-thuc` | GPT-6.1 Terra | published | `openai/gpt-6.1-terra` | 1.00 / 5.00 | 120,000 / 65,536 |
| `sonnet` | Sonnet 5.5 | pending admission | `anthropic/claude-sonnet-5.5` | 2.00 / 10.00 | 128,000 / 16,384 |
| `opus` | Opus 5.5 | pending admission | `anthropic/claude-opus-5.5` | 4.00 / 20.00 | 128,000 / 16,384 |
| `gemini-pro` | Gemini 3.1 Pro Preview | pending admission | `google/gemini-3.1-pro-preview` | 2.00 / 12.00 | 128,000 / 16,384 |
| `grok` | Grok 4.7 | pending admission | `x-ai/grok-4.7` | 2.00 / 6.00 | 128,000 / 16,384 |
| `kimi` | Kimi K3.1 Pro | pending admission | `moonshotai/kimi-k3.1-pro` | 2.00 / 10.00 | 128,000 / 16,384 |
| `qwen` | Qwen 3.8 2.4T A95B | pending admission | `qwen/qwen3.8-2.4t-a95b` | 2.00 / 6.00 | 128,000 / 16,384 |
| `deepseek` | DeepSeek V4.1 Flash | pending admission | `deepseek/deepseek-v4.1-flash-1017` | 0.006 / 0.50 | 128,000 / 16,384 |
| `glm-plus` | GLM 5.3 FlashX | pending admission | `z-ai/glm-5.3-flashx` | 0.37 / 1.25 | 128,000 / 16,384 |
| `gemini` | Gemini 3.8 Flash | pending admission | `google/gemini-3.8-flash` | 0.825 / 4.125 | 450,000 / 16,384 |
| `glm` | GLM 5.3 Flash | pending admission | `z-ai/glm-5.3-flash` | 0.0335 / 0.083 | 1,000,000 / 16,384 |

Sonnet requires zero data retention on the configured Bedrock or Vertex routes.
Its full cloud hold is 32,845.824 Protons at the worst cache-write rate, above
the current 21,757.248-Proton dispatch ceiling. Follow the
[staged admission runbook](../../docs/operations/openrouter-shelf-rollout.md)
for later activation.

The table shows cloud grant budgets. Terra's 1.00 / 5.00
pin is OpenRouter's standard Terra price through 272,000 prompt tokens; prompts
beyond that boundary list 2.00 / 7.50, outside the 120,000-token grant cap.

`default` and `binh-minh` are compatibility routes for GPT-6 Luna. The output caps leave room for
reasoning tokens, which count as output. A hold is the worst case, so a fully capped
Terra turn holds about 21,757 Protons and settles at its actual cost.

The picker excludes the inactive `muse` route and the service routes `hatch`
(subsidized pet drafts) and `google-protected`.

### Reasoning effort

A client may ask how hard the model should think with `reasoning_effort` or `reasoning.effort`
(`low`, `medium` or `high`). The gateway never forwards it as sent:

1. The metering hook reads the value and drops it, together with any raw provider field a
   client sends for the same thing (`reasoning`, which could carry a token budget).
2. It checks the value against the alias's `efforts:` list in `atum-models.yaml`.
   The managed cloud policy also pins the selected effort in its grant.
   `hatch` and `google-protected` list none.
3. If the alias lists it, the hook writes OpenRouter's own field itself:
   `reasoning: {"effort": "<value>"}`. LiteLLM sends it beside the alias's pinned
   `extra_body` (usage accounting, data collection denied). LiteLLM's own
   `reasoning_effort` mapping is not used: it drops the field for models its price list
   doesn't know, which includes the GPT-6 aliases.
4. Any explicit unsupported value (`xhigh`, `max`, `minimal`, a typo, a non-string
   or null) is refused with 400 `atum_invalid_effort`, before a hold or provider call.
   Omission uses the model's default. The scalar takes precedence over a nested effort.

Only `low`, `medium` and `high` can be listed (`settings.REASONING_EFFORTS`); the gateway
refuses to start if `atum-models.yaml` lists anything else. `xhigh`/`max` wait until an
alias has its own output cap and hold sized for them: reasoning tokens count against the
output cap, so a Max turn on today's 16,384-token cap could come back cut off or empty.
Each advertised level has a bounded `effort_caps` output ceiling. The selected cap
also sizes the hold; a smaller client limit lowers both. Ordinary caps initially
retain their existing ceiling. Configuration, reproduced pricing and real-proxy
proofs are recorded in [effort-caps.md](docs/effort-caps.md).

## The protected Google route

`google-protected` is where the desktop sends every model call of an assistant that may
hold Gmail, Calendar or Drive data, whatever model the call named (atum-app
`docs/contracts/2026-10-04-google-protected-route.md`, launch items G2-08·CM and G2-19).
The desktop offers Google only while the person's own `GET /v1/models` lists the alias,
and a latched assistant pauses rather than use another model when it isn't listed.

| Alias | Model | Route | USD per Mtok in / out | Output cap |
|---|---|---|---|---|
| `google-protected` | `google/gemini-2.5-flash` | OpenRouter's `google-vertex/global` endpoint only | 0.30 / 2.50 | 16,384 |

Google's Limited Use policy lets that data reach only the model named in Google's review
(Gemini 2.5 Flash on Vertex AI), with zero data retention and never for training. So the
alias is served, or refused, with all of this:
- **One exact Vertex endpoint.** `provider.only` and `provider.order` are both
  `[google-vertex/global]`; the base `google-vertex` slug would match every region, and
  OpenRouter's normal routing can pick Google AI Studio. `allow_fallbacks: false`.
- **Zero data retention and no training.** `zdr: true` and `data_collection: deny`.
  OpenRouter enforces ZDR itself: asked for this model only on AI Studio with `zdr: true`,
  it refused with "No endpoints found matching your data policy" before any inference
  (2026-10-04).
- **No cache in the gateway either.** `config.yaml` configures none (a test checks every
  key), and the route check refuses a call LiteLLM would cache. Two identical protected
  calls that ask for caching are two provider calls (end-to-end test).
- **No other model.** No model chain, no LiteLLM fallback (none is configured for any
  alias, and the entry carries nothing but the pinned keys), no retries. If the endpoint
  can't serve the call, the call fails.
- **Every requested parameter honoured** (`require_parameters: true`), and **never above
  the pinned price**. `max_price` equals the price in `atum-models.yaml`, so a price rise
  refuses the call until the price is reviewed. And no call settles above the pinned price:
  its tokens at that price (a completed call's usage, or an abandoned stream's final
  generation record), else the worst case its hold covered at that price (the hold less
  its 20% margin). If OpenRouter ever bills more, the gateway charges that and logs
  `atum_google_price_exceeded` (alert on it). This covers a completed call, a stream the
  client left, and a call that failed or was refused after output reached the client
  (settled then, not left for the stale sweep). Only a hold nobody closes (a crash or a
  restart) is still charged its full reservation by the sweep.
- **Human and desktop only.** H-M cloud grants can hold only their selected
  curated alias; `google-protected` is never in the curated policy, so it is
  refused before anything is held and Google tokens stay on the device.

**Two keys.** `config.yaml` carries the routing. `atum_gateway/google_route.py` holds the
same route as an allowlist. Just before every provider call (`async_pre_call_deployment_hook`)
the metering hook refuses, with 503 `atum_google_route_unavailable`, any provider call of a
protected request that isn't exactly it:
- **Which calls.** A request is protected when the metering hook took it under the alias.
  The check finds it by server-side state only: a per-request ContextVar (every LiteLLM
  retry and fallback task inherits it), the hold registry, and a mark in the call's metadata
  that clients can't set. Model-group names, which a client or a fallback path writes, are
  never trusted.
- **Only its first provider call.** Any second one is refused, even to the same route: a
  retry, a cooldown, or a fallback of any kind (`fallbacks`, `context_window_fallbacks`,
  `content_policy_fallbacks`, `default_fallbacks`, LiteLLM's order or weighted failover).
- **Exactly the pinned shape.** The model and the routing byte for byte, the managed
  `OPENROUTER_API_KEY`, the pinned 600/120-second waits, LiteLLM's switches off (no client object,
  cache, proxy or retries) and only function tools: a `tool_choice` that is `auto`,
  `required`, `none` or one of the call's own functions by name (never a provider-side tool
  such as web search or grounding), and `parallel_tool_calls` a yes or a no. Nothing outside
  the allowlist, which is the client fields the metering hook accepts plus LiteLLM's own
  bookkeeping (recorded on 1.102.1; 1.102.2 changed no provider-call code). An
  endpoint, credential, header, provider type, mock answer, retry count or fallback list is
  refused even when empty, and so is anything a LiteLLM upgrade starts to forward, until it
  is reviewed.
- **The endpoint.** The entry names none, so LiteLLM sends the call to
  `https://openrouter.ai/api/v1` unless `OPENROUTER_API_BASE` (or `litellm.api_base`) says
  otherwise. Only a staging gateway (`ATUM_GATEWAY_ENVIRONMENT=staging`, where the
  end-to-end tests point it at a stub) may; anywhere else the call is refused. The
  production env sets neither (`deploy/gateway/aws/host-deploy.sh`).
- **Nothing rewrites it afterwards.** LiteLLM runs these hooks in callback order, so the
  metering hook is the last callback in `config.yaml`, and the call is refused if anything
  after the check could still change it. That fails closed: every later callback counts
  unless it is a plain LiteLLM logger whose hook is the base no-op (a subclass override, a
  hook set on the instance, a function or a name all count).
- **The hold.** The check releases a refused call's hold itself, so the refund never
  depends on LiteLLM running the failure hook. If output already reached the client, it is
  charged instead, at no more than the pinned price.

The metering hook already drops every client field that could steer the call (`provider`,
`models`, `route`, `plugins`, `extra_body`, LiteLLM's body fields and `x-litellm-*` headers
…); the second key refuses them too if they ever get through.

**Changing it.** A new model or endpoint is a new review against Google's submission, then
both keys and the price together (the tests fail if they disagree). Verify with one
synthetic call: the generation record (`GET /api/v1/generation?id=…`) must show
`provider_name` `Google`, one entry in `provider_responses`, and the model.

## Group relevance routing

`POST /v1/systemone` is a narrow wrapper for OpenRouter System One, pinned to
`jev-1.13`. It is not a LiteLLM chat completion. The route authenticates the
same MAS bearer as managed chat, keeps the managed `OPENROUTER_API_KEY` on the
gateway, and refuses cloud, Store, staging-operator, Google-fence, browser and
other `X-Atum-*` request paths.

The body is closed: a Matrix room and event id, sorted candidate ids, version
`1`, bounded structured state, and one `noul` question per candidate. It accepts
no caller model, provider, headers, tools, or transport settings. Only the
typed `{answers}` result reaches the caller and is persisted; the pinned model
and usage remain server-side. The state and questions are never logged or stored
by this gateway.

The gateway first calls `atum.matrix_group_route_claim`. A completed decision
is replayed without another model call or charge; another live claimant gets
`202` with `Retry-After: 1`. The claimant reserves a bounded Jev input cost
(USD 0.042/M input, output free), sends exactly one upstream request, settles
reported positive usage when available and otherwise its safe pinned estimate,
then calls `atum.matrix_group_route_resolve`. That database function closes the
usage hold and stores the canonical result in one transaction. Replaying a lost
acknowledgement returns the completed result without charging twice. A 429 is
retried up to three bounded attempts; another clear upstream 4xx releases the
reservation. A timeout, malformed response, or other ambiguous result settles
the full reservation and marks the canonical decision failed. The response is
never made visible before both accounting and replay state have committed.

## Managed brain embeddings (source-dark)

`POST /atum/brain/v1/embeddings` is a private OpenAI-compatible embedding route
for the managed account brain. It is not a LiteLLM/chat endpoint and does not use
ordinary MAS, staging-operator, Store or cloud-controller authentication. The
caller supplies only an opaque `embcap_v1_…` bearer previously bound by trusted
managed-runtime authority in migration 0262. The database derives the owner,
privacy revision, purpose, operation and payer from that binding.

The route accepts only `baai/bge-m3`, float encoding, native width 1024 and at
most 32 bounded text inputs. It pins the OpenRouter embeddings URL and DeepInfra
route; no client payer, cost, provider, provider URL, chat body or fallback field
is accepted. It reserves the existing principal ledger atomically, fences one
provider POST, validates exact cardinality/indices/model/width/finite vectors and
requires an attributable nonnegative cost (zero is valid). A durable private
result is replayed after restart until the managed runtime acknowledges install.

Ambiguous outcomes remain held for explicit bounded reconciliation and are never
blindly retried or charged as the full hold. 0262 excludes these holds from both
generic stale sweep paths. Off/Forget suppresses late publication and deletes
vector replay material while retaining body-free financial evidence.

`ATUM_BRAIN_EMBEDDINGS_ENABLED` is exact-`true` and defaults off. Do not enable it
until the native GBrain request/response proof and matching actual-cost receipt
required by `docs/operations/managed-brain-embedding-meter.md` are retained.
Missing trusted capability wiring or service authority fails closed; there is no
user-auth fallback. Atum repair is also closed until it has a separate bounded
operator-funded budget, so it cannot debit a customer.

The native request/response and durable-install half is retained under
`docs/evidence/2026-10-20-native-managed-brain-embedding` and frozen precisely in
`spec/brain-embedding-meter/v2`. GBrain talks only to its account runtime's
loopback adapter; the adapter binds the exact observed body and forwards the
short-lived capability here. This does not satisfy the still-missing attributable
real OpenRouter cost receipt or semantic canary, so the production flag stays off.

## How a call is metered

1. **Sign-in check** (`auth.py`, LiteLLM `custom_auth`). The bearer token is the
   desktop's MAS domain token. The platform's `GET /api/matrix/v1/me` turns it into a
   principal, cached for 60 seconds by token hash. On staging only,
   `ATUM_OPERATOR_TOKEN` plus an `x-atum-principal` header acts as a given principal for
   acceptance tests. Leave it unset everywhere else.
2. **Before the call** (`hooks.py`, `async_pre_call_hook`). Chat completions only, and
   only for aliases with a pinned price in `atum-models.yaml`. The hook:
   - caps `max_tokens` at the model's output cap;
   - prepends the protected instructions, if configured;
   - holds the worst case in the ledger (estimated prompt plus the full output cap,
     plus 20 percent). Each hold attempt, connection included, is bounded at 10 seconds.
   - A ledger refusal becomes 402 `insufficient_protons` or 403 `atum_no_account`.
   - If the client has already disconnected when its hold completes (for instance its
     own deadline passed while this call waited on a slow box), the hold is released and
     the call ends with 499 `atum_client_gone` before anything reaches the provider. This
     is one checkpoint: a client that leaves after it is settled like any abandoned call.
   - If both hold attempts fail (503 `atum_ledger_unavailable`), or the 499 release above
     fails, a background task replays the hold's key after 5, 30 and 120 seconds and
     releases it, retrying through transient ledger failures, so a call that never reached
     the provider is not charged by the stale sweep. (A failed call that did reach the
     provider keeps today's path: released if nothing streamed, else swept.)
3. **After success** (`async_log_success_event`). Settles the actual cost:
   - OpenRouter's reported cost when present, which is what Atum is billed;
   - else token usage at the pinned prices (never LiteLLM's own price list, which may
     not know the model behind an alias and then says 0);
   - else the full hold. A call is never free.

   The charge never exceeds the hold, and the rest returns to the buckets it came from.
4. **After failure** (`async_post_call_failure_hook`). Releases the hold only when no
   output reached the client. Otherwise the hold stays for the stale sweep.
5. **Stale sweep, every 5 minutes.** `ledger.settle_stale_usage_hold` charges usage
   holds older than 15 minutes their full reservation. It covers crashes, restarts and
   settlements that kept failing. Purchase holds are never touched. Migration 0262
   excludes brain-embedding holds because their operation state owns bounded
   evidence reconciliation; every other existing usage hold keeps this behavior.

**Guards.**
- **Bounded ledger.** Pooled connections use `connect_timeout=5` and TCP keepalives
  (30 s idle, 10 s interval, 3 probes), and every hold, settlement and release attempt is
  bounded at 10 seconds, so a dead database fails in seconds.
- **Bounded upstream.** `timeout` is 600 seconds and `stream_timeout` 120 per model, and
  `request_timeout` 600 by default (reliability plan §6.1 A, LA8: at least Hermes's own
  waits, stream 120 s and non-stream 600–1,800 s). They bound each wait for bytes, not
  the whole answer: a hung provider fails in about ten minutes, a long healthy stream is
  never cut. Hatch keeps its shared 120 s draft/repair budget, and the protected Google
  route pins the same 600/120 in `google_route.py` (a protected call whose waits differ
  is refused). LiteLLM retries are off (`num_retries: 0`): a retry after a timeout would
  ask the provider twice for one held call.
- **Input estimate.** The hold covers everything billed as input: messages, tools,
  schemas, images at 6,000 tokens each (at most 8 per call), and the encoded bytes of an
  inline `file` part at the same three-bytes-per-token bound. `file` intentionally covers
  any MIME type: the catalogue's modality is `file`, priced by size, and plain Hermes
  restricts no type either. Inline payloads are bounded
  before any hold: the total file tokens (`bytes // 3`) must fit the selected alias's
  `context_tokens`, and the total encoded bytes stay under `MAX_INLINE_FILE_BYTES`
  (32 MiB, `hooks.py`) whatever the budget — a memory guard, because the shared 2 GiB
  gateway buffers each request body. The line-up's catalogue
  rows list `file`, `image` and `text`; a file the gateway cannot size (a URL, a provider
  file id, anything not an inline base64 data URL) is refused before any hold, like an
  image that is neither https nor inline. Audio and video wait for a model whose
  catalogue row advertises them.
- **Allowed fields.** Only standard OpenAI chat fields are accepted from clients.
  `extra_body` and reasoning or provider overrides are dropped, and so are LiteLLM's own
  parameters, whether they come in the body, a query parameter or a request header
  (`x-litellm-*`, `anthropic-*`, `Cache-Control`). A `reasoning_effort` the alias lists
  is re-sent in OpenRouter's own field by the gateway ("Reasoning effort", above).
- **Hold ownership.** Only holds this process opened can be closed. They are tracked
  in a server-side registry. Client `atum_*` metadata is discarded, and so are the
  router's own model-group names (`model_group`, `original_model_group`).
- **Retries.** Settlement retries with the same idempotency key.
- **Overage.** A cost above the hold is logged as `atum_cost_exceeds_hold`.

**Pricing** matches the existing managed inference: the USD cost rounds up once to
micro-USD, then × 27,000 VND per USD × 15,000 basis points of markup, which is 40,500
Protons per USD (`pricing.py`, no floats).

## Build, test, run

- **Image.** `Dockerfile` pins LiteLLM by digest; update deliberately, never to a
  floating tag. The image (Wolfi, LiteLLM 1.102.2) ships `psycopg` 3.3 but no pip. The
  build bootstraps pip only to add `psycopg-pool`, then removes it.
- **LiteLLM upgrades.** The protected Google route's allowlist (`google_route.py`) refuses
  any provider-call key LiteLLM starts to pass, so an upgrade that adds one fails the
  protected-route end-to-end tests. Review what the key does before allowing it.
  - **Pin the release's index digest, verified.** Resolve it without pulling, then check
    BerriAI's signature with the key at the commit their release notes name (the index is
    signed; its platform manifests are not, and the index digest covers them):
    ```sh
    docker buildx imagetools inspect ghcr.io/berriai/litellm:v<version>   # the index Digest; it must list linux/arm64 (production) and linux/amd64
    cosign verify --key https://raw.githubusercontent.com/BerriAI/litellm/0112e53046018d726492c814b3644b7d376029d0/cosign.pub \
      ghcr.io/berriai/litellm@sha256:<index digest>
    ```
  - **Prefer the smallest patched release.** On 2026-10-05, 1.102.1 → 1.102.2 for the
    CRITICAL GHSA-7hp6-4w63-5g45 (an internal user forges a proxy-admin session token):
    five commits, all in LiteLLM's session-token sealing. 1.104.0 was about 640 changes,
    including router fallback, OpenRouter pass-through and hook changes, each of which
    would need review against the allowlist (`docs/session-logs/2026-10-05-litellm-security.md`).
  - **Our exposure to that advisory was already closed twice:** `custom_auth` answers every
    route before LiteLLM's session-token check is reached (LiteLLM returns its result
    directly), and the public tunnel serves only chat, models and liveness, never
    `/key/*` (`deploy/gateway/aws/deploy.sh --apply` checks `/key/generate` is 404). That is why `EXPERIMENTAL_UI_LOGIN=false` (the advisory's workaround) is not
    set: we run no UI or SSO login, and the path it disables is unreachable here.
- **Tests.** `docker build --target test .` runs `tests/` inside the real image. Without
  Docker: a virtualenv with `litellm[proxy]==1.102.2` and its proxy dependencies, then from this
  directory `PYTHONPATH=. ATUM_MODELS_FILE=$PWD/atum-models.yaml LITELLM_LOCAL_MODEL_COST_MAP=True python -m pytest -q -p no:cacheprovider tests`.
- **Staging.** From the repo root:
  1. `infra/aws/staging/ssm-run.sh <build script> services/gateway gateway`
  2. `infra/aws/staging/ssm-run.sh infra/aws/staging/deploy-gateway.sh infra/aws/staging staging`

  The deploy writes a root-only env file from SSM Parameter Store and serves on
  127.0.0.1:4000.

Environment: `ATUM_LEDGER_DSN` (the `ledger_service` role through the Supabase pooler),
`OPENROUTER_API_KEY`, `LITELLM_MASTER_KEY`, `ATUM_USD_VND_RATE`, `ATUM_AI_MARKUP_BPS`,
and optionally `ATUM_PLATFORM_ME_URL` and `ATUM_PROTECTED_INSTRUCTIONS_FILE`.
`ATUM_OPERATOR_TOKEN`, which can act as any principal, is refused unless
`ATUM_GATEWAY_ENVIRONMENT=staging`.

## Matrix Mac daily cap

An ordinary Matrix Mac call may carry exactly one `X-Atum-Agent: <canonical UUID>` header.
The gateway resolves the bearer to a Matrix human principal and never treats the header's
agent as the owner: SQL verifies `atum.matrix_agents.owner = <resolved principal>` before
holding. Cloud grants, the pet hatch (`hatch`) and the staging operator ignore the header.
A malformed, duplicated, cookie/Origin-bearing, or foreign claim is refused; it never falls
back to a plain unattributed hold. A request with no header keeps the old, uncapped behavior
so a desktop built before this release still works.

The ordinary hold goes through `atum.matrix_model_hold` (ownership, per-agent/day cap,
`ledger.hold` and the attribution row in one transaction). At the cap the gateway returns,
before any provider call and without retry. LiteLLM 1.102.2 serializes the gateway's
`HTTPException(403, detail=...)` into the OpenAI-style body; the exact checked-in fixture is
`services/gateway/tests/fixtures/mac_daily_cap_litellm_403.json`:

```
HTTP/1.1 403
{"error":{"message":"atum_daily_cap_exhausted","type":"permission_error","param":null,
  "code":"403","provider_specific_fields":{"error":"atum_daily_cap_exhausted",
  "retryable":false,"details":{"reason":"daily_cap_exhausted",
    "cap":{"dailyProtons":200000,"timeZone":"Asia/Ho_Chi_Minh",
           "warningPercent":80,"counts":"atum_billed_only"},
    "spend":{"day":"2026-10-21","usedProtons":200123}}}}}
```

Hermes reads the closed code from `error.message` (it also accepts `code`/`type`/`detail`
or an error string) and gates on its own profile-declared loopback `base_url`; the provider
is the generic `custom`, not `atum-gateway`. The facts under `provider_specific_fields` are
diagnostics only; the app must not render `cap`/`spend` as a meter or balance. The gateway
raises the string detail `atum_daily_cap_exhausted` and attaches the facts separately, so
LiteLLM's exception log line (`str(exc)`) carries the code but never these numbers. A malformed database DETAIL
still serializes the closed message and `details.reason`. A foreign or malformed claim is a
403 string detail (`{"error":{"message":"atum_agent_denied",...}}`); a same-key
conflict is `409 {"error":{"message":"atum_agent_conflict",...}}`. All three are terminal for
that call.

## Logs

Each call ends with one line and no request content (`docker compose logs gateway`):

- A success, or a stream settled later:
  `settle hold=… held=… charged=… source=… stream=… streamed=… disconnected=… wait_ms=… hold_ms=… provider_ms=… generation=…`
- A failure: `failed hold=… error=<type> streamed=… wait_ms=… hold_ms=… provider_ms=-`.
  Only the error's type is logged, since its message can carry the provider's text.
- A protected Google call refused before it was sent (alert on it):
  `google_route_refused reason=<model|routing|credential|endpoint|timeout|switches|fields|tools|tool_choice|parallel_tool_calls|retry|rewritten> fields=<keys outside the allowlist>`,
  then `release hold=… held=… reason=google_route_refused`. Only key names are logged, never
  content.
- A protected Google call that would have settled above the pinned price (alert on it):
  `atum_google_price_exceeded hold=… cost=… pinned=… basis=<tokens|worst_case>`; its
  `settle` line says `source=pinned_price`. `basis=worst_case` means the tokens were never
  known (an abandoned stream with no final generation record).

The fields:
- **`wait_ms`:** from the sign-in check until the first chunk is handed on toward the
  client, before the socket write. For a call that does not stream it runs to the whole
  answer; for a failure, to the failure.
- **`hold_ms`:** the time the ledger hold took.
- **`provider_ms`:** from LiteLLM's request to the provider until the provider's first
  chunk, or its whole answer when the call does not stream. This covers the network,
  OpenRouter and the model.
- **The gateway's own share** of the wait is `wait_ms` minus `provider_ms`. On
  2026-09-27 a first call waited 64 s, and nearly all of it was the host paging the
  gateway back in from swap.
- **`generation`:** the provider's id for the answer, which for models served through Atum is
  OpenRouter's generation id. `GET https://openrouter.ai/api/v1/generation?id=<id>`,
  with the managed key, shows OpenRouter's own latency and each provider attempt.

An abandoned stream is settled later from OpenRouter's final bill. Its line carries the
timings as they were when the client left, not the 15–120 s the reconciliation took.

## Known gaps

- **Abandoned streams are reconciled.** OpenRouter cannot cancel Google, so it bills
  the whole answer after a client leaves. LiteLLM's disconnect billing would charge
  only the chunks already streamed.
  - **How.** The gateway keeps the hold open and reads OpenRouter's final bill for
    that generation after 15, 45 and 120 seconds, then settles exactly that. If
    OpenRouter doesn't answer, it charges the full reservation.
  - **Evidence on staging.** An abandoned stream reconciled at 30.50 of a
    36.86-Proton hold; partial billing would have charged 7.13.
  - **Anything else that reaches the sweep** (a crash, or a settlement that kept
    failing) is charged the full reservation, one hold per call.
- **Protected instructions.** The content still has to come from the platform's
  protected-instruction source.
- **OpenRouter key.** Staging currently uses the production managed OpenRouter key.
  Replace it with a staging key that has a spend limit.


## Company-wallet grants (0399)

`atum.company-ai/1` and `atum.company-private-cos/1` are separate checked
envelopes with company owner/payer/scope. They do not represent personal Store
assistants. `matrix_store_cloud_model_binding` returns the exact SQL-issued
`{"kind":"company_wallet"}` marker only after live grant validation; the gateway
then uses no paid Store prefix. The subsequent live grant check and bounded
model reserve/charge remain mandatory. Request metadata cannot select this path.
The checked grant's `reservationId` names the attached cloud admission; dispatch
budgets/receipts retain their company funding ID. Private funding checks enforce
the same current authority and hold revocation as shared channels.

For the real active-grant/ledger-role proof, run from the repository root:
`GATEWAY_TEST_PYTHON=<python-with-gateway-test-dependencies> bash scripts/test-company-ai-gateway-native.sh`.
It uses disposable loopback PostgreSQL 17 without production-held migrations,
real gateway Python hooks and SQL reserve/charge/settle; it never calls a provider.
The deployment order and production evidence are in
`docs/session-logs/2026-11-03-cos-gateway-store.md`. Deploy via the AWS image-record
lane in `deploy/gateway/README.md`, then apply 0399; no Store/credential changes.

## Curated OpenRouter shelf (1.7, source built-not-live)

0431 inserts ten candidate rows inactive and outside the live dispatch allowlist.
The gateway also refuses all ten on non-cloud calls, even with a valid Mac agent
claim. Existing snapshots list only active models; 1.7 separately carries the
candidate metadata. S3 must explicitly open the gateway gate during activation.
The two live branded model rows, 0366 policy/digest, dispatch ceiling, funding and
grants remain untouched. Actual deployed-controller source compatibility and an
exact rollback/reapply are exercised by the native shelf harness. S2/S3 and a
separate activation migration must ship before new choices become selectable.

GPT-6 Luna and its compatibility routes retain 0.20/0.75 USD/M long-tier pins.
GPT-6.1 Terra is pinned at 1.00/5.00, with the same provider-policy
routing (no new Azure-only pin) and the existing 65,536-token grant.
The claim input gate applies only to new aliases, never the live Mac names.
Sonnet/Opus candidate holds use the public worst cache-write rate (USD 4/8 per M
input); ordinary token fallback and usage.cost settlement are unchanged.

No-training remains mandatory everywhere. New candidates use constrained ZDR
provider routes; Gemini alone explicitly permits provider abuse-monitoring Safety
Retention. Live models retain their current provider policy rather than being
falsely described as newly pinned strict ZDR. Protected-Google routing is unchanged.
No managed supplier key reaches a client. Public evidence and re-pin tooling remain
under evidence/openrouter/2026-11-09 and scripts/repin-openrouter-catalog.py.

See docs/session-logs/2026-11-09-openrouter-picker-round3.md and
docs/operations/openrouter-shelf-rollout.md for exact reservations, privacy,
in-flight checks, rollback and the later activation gate.

### Test boundaries

CI builds this service from a gateway-only Git archive. The tests in this directory
must run with only that context; they cannot read root spec/evidence files or Git
history. Repository/catalog conformance lives in tests/gateway at the platform
root and runs in the portable model-choice job using stdlib unittest and PyYAML.
Together the service and repository checks retain runtime and cross-contract
coverage without expanding the production image. See the round-5 session log.

## Cloud input-bound refusal

After the read-only live grant check, an input estimate above `contextBudget`
returns HTTP **400**, including when other local grant predicates also fail:
`{"error":{"message":"Maximum context length exceeded.","type":"invalid_request_error","param":null,"code":"context_length_exceeded"}}`.
This applies before streaming or upstream inference, with no model reservation,
charge, or release. Hermes uses the descriptive message in its HTTP-400 classifier
to compress and retry the current inference. It matches the controller broker's
managed-text preflight, while retaining the gateway's authoritative estimate
(including schemas and multimodal input). Compression reduces both input and its
cost estimate; every predicate is checked again on the retry. With input within
bounds, output/price/alias/effort violations keep `403 atum_cloud_budget_denied`,
even after compression. SQL funding/admission refusals keep their established
statuses/codes.

`cloud_model_refused` logs closed `predicates`, reservation/request identifiers,
and (for local bounds) estimates and limits, never request bodies or upstream
text. Multiple failed bounds appear together. SQL predicates use the existing
admission classification, with legacy reason fallback and `unknown` for unreviewed
facts. An input refusal identifies local grant bounds only; it does not claim
that a subsequent SQL reserve would have had sufficient funding.

Roll out through the AWS image-record lane in `deploy/gateway/README.md` after
coordinator review. This backward-compatible gateway change can precede the
controller preflight (recommended to cover its boundary/multimodal gap); neither
requires the other to deploy first. No migration or configuration change.


### Input estimate safety margin

`hooks.input_tokens` intentionally takes the maximum of LiteLLM's message token
count and serialized UTF-8 bytes / 3 (including tools, response schemas and
message-envelope overhead), then adds fixed image/file allowances. This is a
reservation upper estimate, not a provider prompt-token measurement. The
three-byte floor dates to `2f6192c47c` to prevent tool-heavy calls from exceeding
their funded hold. Typical four-byte text alone gives roughly 33% headroom;
JSON envelopes and longer bytes-per-token ratios can make it larger. Tools are
included once in the size branch, not added twice to the tokenizer count. Cached
tokens are not subtracted: the input bound covers the whole prompt.

The 2026-11-12 incident estimate of 144,553 versus approximately 94,500 provider
prompt tokens is about 53% above billed tokens. The intentional safety margin is
preserved in this round by instruction. `tests/test_input_estimate.py` provides
an offline Hermes-shaped characterization (system instructions, tools, tool calls
and long history); it cannot establish the exact ratio for the private production
request. Changing this financial reservation policy needs a separate decision.

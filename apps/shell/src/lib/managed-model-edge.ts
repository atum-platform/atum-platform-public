export const managedAccessAlias = "binh-minh";
export const managedAccessAliases = ["binh-minh", "nguyet-thuc", "nhat-thuc"] as const;
export type ManagedAccessAlias = (typeof managedAccessAliases)[number];
export type ManagedProvider = "deepseek" | "moonshot" | "openrouter";
export const managedRequestByteLimit = 400_000;

// Reasoning depth the managed edge advertises. DeepSeek documents low | high |
// max and maps medium/xhigh onto high itself, so exposing a level the provider
// silently collapses would be a dial that does nothing. Callers clamp to this
// set; anything else is rejected rather than quietly downgraded.
export const managedReasoningEfforts = ["low", "high", "max"] as const;
export type ManagedReasoningEffort = (typeof managedReasoningEfforts)[number];

const managedProviderEndpoints: Record<ManagedProvider, string> = {
  deepseek: "https://api.deepseek.com/v1/chat/completions",
  moonshot: "https://api.moonshot.ai/v1/chat/completions",
  openrouter: "https://openrouter.ai/api/v1/chat/completions",
};

export function isManagedAccessAlias(value: unknown): value is ManagedAccessAlias {
  return typeof value === "string" && managedAccessAliases.includes(value as ManagedAccessAlias);
}

export function isManagedProvider(value: unknown): value is ManagedProvider {
  return value === "deepseek" || value === "moonshot" || value === "openrouter";
}

export function isManagedReasoningEffort(value: unknown): value is ManagedReasoningEffort {
  return typeof value === "string" && managedReasoningEfforts.includes(value as ManagedReasoningEffort);
}

/**
 * Provider-shaped thinking controls for one dispatch.
 *
 * Both upstreams take a top-level `reasoning_effort` plus a `thinking` toggle,
 * but they accept different depth vocabularies: DeepSeek low | high | max,
 * Moonshot low | medium | high. The edge owns that translation because it also
 * owns which concrete model answers, and it emits the fields explicitly rather
 * than forwarding the client's copy, so an upstream only ever sees a shape this
 * function chose.
 */
export function managedThinkingBody(
  provider: ManagedProvider,
  effort: unknown,
  thinking: unknown,
): JsonRecord {
  const disabled = record(thinking) && thinking.type === "disabled";

  // Same reasoning envelope used by Hermes' OpenRouterProfile. Atum owns the
  // translation here because the local runtime uses the managed provider.
  if (provider === "openrouter") {
    if (disabled) return { reasoning: { enabled: false } };
    if (isManagedReasoningEffort(effort)) return { reasoning: { enabled: true, effort } };
    return record(thinking) && thinking.type === "enabled" ? { reasoning: { enabled: true } } : {};
  }
  if (disabled) return { thinking: { type: "disabled" } };
  if (!isManagedReasoningEffort(effort)) return {};

  const mapped = provider === "moonshot" && effort === "max" ? "high" : effort;

  return { reasoning_effort: mapped, thinking: { type: "enabled" } };
}

export function managedChatEndpoint(provider: ManagedProvider) {
  return managedProviderEndpoints[provider];
}

type JsonRecord = Record<string, unknown>;

function record(value: unknown): value is JsonRecord {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function exactKeys(value: JsonRecord, allowed: readonly string[]) {
  const set = new Set(allowed);
  return Object.keys(value).every((key) => set.has(key));
}

const toolName = /^[A-Za-z0-9_-]{1,64}$/;

function validProviderToolCall(value: unknown) {
  if (!record(value) || !exactKeys(value, ["id", "type", "function"]) || value.type !== "function") return false;
  if (typeof value.id !== "string" || value.id.length < 1 || value.id.length > 200) return false;
  return record(value.function) && exactKeys(value.function, ["name", "arguments"])
    && typeof value.function.name === "string" && toolName.test(value.function.name)
    && typeof value.function.arguments === "string" && value.function.arguments.length <= 200_000;
}

function validTool(value: unknown) {
  if (!record(value) || !exactKeys(value, ["type", "function"]) || value.type !== "function") return false;
  if (!record(value.function) || !exactKeys(value.function, ["name", "description", "parameters", "strict"])) return false;
  return typeof value.function.name === "string" && toolName.test(value.function.name)
    && (value.function.description === undefined || typeof value.function.description === "string")
    && record(value.function.parameters)
    && (value.function.strict === undefined || typeof value.function.strict === "boolean");
}

function validToolChoice(value: unknown) {
  if (value === undefined || value === "none" || value === "auto" || value === "required") return true;
  return record(value) && exactKeys(value, ["type", "function"]) && value.type === "function"
    && record(value.function) && exactKeys(value.function, ["name"])
    && typeof value.function.name === "string" && toolName.test(value.function.name);
}

export function parseManagedChatRequest(value: unknown): JsonRecord | null {
  if (!record(value) || !exactKeys(value, [
    "model", "messages", "tools", "tool_choice", "temperature", "top_p", "max_tokens", "stop", "stream",
    "reasoning_effort", "thinking",
  ])) return null;
  if (value.reasoning_effort !== undefined && !isManagedReasoningEffort(value.reasoning_effort)) return null;
  if (value.thinking !== undefined && !(record(value.thinking) && exactKeys(value.thinking, ["type"])
      && (value.thinking.type === "enabled" || value.thinking.type === "disabled"))) return null;
  if (!isManagedAccessAlias(value.model) || (value.stream !== undefined && value.stream !== false)) return null;
  if (!Array.isArray(value.messages) || value.messages.length < 1 || value.messages.length > 64) return null;
  for (const message of value.messages) {
    if (!record(message) || !exactKeys(message, ["role", "content", "name", "tool_calls", "tool_call_id", "reasoning_details"])) return null;
    const role = String(message.role);
    if (!new Set(["system", "user", "assistant", "tool"]).has(role)) return null;
    if (message.name !== undefined && (typeof message.name !== "string" || !toolName.test(message.name))) return null;
    if (message.reasoning_details !== undefined && (role !== "assistant"
        || !Array.isArray(message.reasoning_details) || message.reasoning_details.length > 64
        || !message.reasoning_details.every((item) => record(item)
          && typeof item.type === "string"
          && ["reasoning.text", "reasoning.summary", "reasoning.encrypted"].includes(item.type)))) return null;
    if (role === "assistant") {
      if (!(typeof message.content === "string" || message.content === null)) return null;
      if (message.tool_call_id !== undefined) return null;
      if (message.tool_calls !== undefined && (!Array.isArray(message.tool_calls)
          || message.tool_calls.length < 1 || message.tool_calls.length > 64
          || !message.tool_calls.every(validProviderToolCall))) return null;
    } else if (role === "tool") {
      if (typeof message.content !== "string" || typeof message.tool_call_id !== "string"
          || message.tool_call_id.length < 1 || message.tool_call_id.length > 200
          || message.tool_calls !== undefined) return null;
    } else if (typeof message.content !== "string" || message.tool_calls !== undefined || message.tool_call_id !== undefined) return null;
    if (message.content && message.content.length > 200_000) return null;
  }
  if (value.tools !== undefined && (!Array.isArray(value.tools) || value.tools.length > 64 || !value.tools.every(validTool))) return null;
  if (!validToolChoice(value.tool_choice)) return null;
  if (value.stop !== undefined && !(typeof value.stop === "string"
      || (Array.isArray(value.stop) && value.stop.length <= 4 && value.stop.every((item) => typeof item === "string")))) return null;
  if (value.max_tokens !== undefined && (!Number.isSafeInteger(value.max_tokens) || Number(value.max_tokens) < 1 || Number(value.max_tokens) > 8192)) return null;
  if (value.temperature !== undefined && (typeof value.temperature !== "number"
      || !Number.isFinite(value.temperature) || value.temperature < 0 || value.temperature > 2)) return null;
  if (value.top_p !== undefined && (typeof value.top_p !== "number"
      || !Number.isFinite(value.top_p) || value.top_p < 0 || value.top_p > 1)) return null;
  return value;
}

function counter(value: unknown) {
  return Number.isSafeInteger(value) && Number(value) >= 0 ? Number(value) : null;
}

export function providerUsageEvidence(value: unknown, concreteModel: string, provider: ManagedProvider = "deepseek") {
  if (!record(value) || !record(value.usage)) return null;
  const usage = value.usage;
  const prompt = counter(usage.prompt_tokens);
  const gateway = provider === "openrouter";
  const promptDetails = record(usage.prompt_tokens_details) ? usage.prompt_tokens_details : {};
  const cachedUnknown = gateway && promptDetails.cached_tokens === undefined;
  const hit = cachedUnknown ? null : counter(gateway ? promptDetails.cached_tokens
    : provider === "moonshot" ? usage.cached_tokens : usage.prompt_cache_hit_tokens);
  const explicitMiss = provider === "moonshot" ? null : counter(usage.prompt_cache_miss_tokens);
  const miss = cachedUnknown ? null : (provider === "moonshot" || gateway) && prompt !== null && hit !== null ? prompt - hit : explicitMiss;
  const output = counter(usage.completion_tokens);
  const total = counter(usage.total_tokens);
  const details = record(usage.completion_tokens_details) ? usage.completion_tokens_details : {};
  const reasoning = counter(details.reasoning_tokens ?? 0);
  if ([prompt, output, total, reasoning].some((item) => item === null || item! < 0)) return null;
  if (!cachedUnknown && (hit === null || miss === null || hit < 0 || miss < 0 || prompt !== hit + miss)) return null;
  if (total !== prompt! + output! || reasoning! > output!) return null;
  if (gateway && (typeof usage.cost !== "number" || !Number.isFinite(usage.cost)
      || usage.cost < 0 || usage.cost > 10_000)) return null;
  if (typeof value.id !== "string" || value.id.length < 1 || value.id.length > 200) return null;
  // The catalog's dated response identity is allowed only for the two
  // explicitly approved DeepSeek v4 models, never an arbitrary prefix match.
  const datedModel = ({
    "deepseek/deepseek-v4-flash": "deepseek/deepseek-v4-flash-20260423",
    "deepseek/deepseek-v4-pro": "deepseek/deepseek-v4-pro-20260423",
    "deepseek/deepseek-v4-flash-0731": "deepseek/deepseek-v4-flash-20260731",
    "deepseek/deepseek-v4-pro-0813": "deepseek/deepseek-v4-pro-20260813",
  } as Record<string, string>)[concreteModel];
  if (value.model !== concreteModel && !(gateway && datedModel && value.model === datedModel)) return null;
  return {
    provider_request_id: value.id,
    provider_model: concreteModel,
    prompt_tokens: prompt,
    prompt_cache_hit_tokens: hit,
    prompt_cache_miss_tokens: miss,
    completion_tokens: output,
    reasoning_tokens: reasoning,
    total_tokens: total,
    ...(gateway ? { provider_cost_usd: String(usage.cost) } : {}),
  };
}

export function completesManagedRun(value: unknown) {
  if (!record(value) || !Array.isArray(value.choices) || value.choices.length < 1) return false;
  return value.choices.every((choice) => record(choice) && choice.finish_reason !== "tool_calls");
}

/** A billed gateway failure is evidence to reconcile, never a chat response. */
export function hasManagedProviderError(value: unknown) {
  return !record(value) || value.error != null || !Array.isArray(value.choices)
    || value.choices.length === 0 || value.choices.some((choice) => !record(choice)
      || !record(choice.message) || choice.error != null || choice.finish_reason === "error");
}

/**
 * The only managed route that may receive Workspace-restricted source data.
 *
 * Both values are copied from the server-owned reservation, rather than from
 * a desktop request. Pinning the exact endpoint matters: a base `google-vertex`
 * route can match more than one region, while OpenRouter's normal routing can
 * fail over to Google AI Studio. This route is the global Vertex endpoint that
 * OpenRouter currently exposes as ZDR for Gemini 2.5 Flash.
 */
export const workspaceRestrictedOpenRouterRoute = "google-vertex/global";
export const workspaceRestrictedOpenRouterModel = "google/gemini-2.5-flash";

/**
 * A reservation is the immutable source of truth for a dispatched turn. This
 * deliberately does not key off the mutable `binh-minh` alias: after a catalog
 * rollback or owner edit, new reservations lose this privilege rather than
 * sending Workspace source data to the replacement model.
 */
export function isWorkspaceRestrictedOpenRouterAttempt(attempt: Record<string, unknown>) {
  return attempt.provider === "openrouter"
    && attempt.provider_route === workspaceRestrictedOpenRouterRoute
    && attempt.provider_model === workspaceRestrictedOpenRouterModel;
}

/** Only server-owned, reservation-pinned routing may reach OpenRouter. */
export function managedOpenRouterRouting(attempt: Record<string, unknown>): JsonRecord | null {
  const route = attempt.provider_route;
  const input = counter(attempt.rate_cache_miss_100_picodollars);
  const output = counter(attempt.rate_output_100_picodollars);
  if (typeof route !== "string" || !/^[a-z0-9][a-z0-9_/-]{1,100}$/.test(route)
      || input === null || output === null || input < 1 || output < 1) return null;
  return { provider: {
    only: [route],
    allow_fallbacks: false,
    require_parameters: true,
    data_collection: "deny",
    ...(isWorkspaceRestrictedOpenRouterAttempt(attempt) ? { zdr: true } : {}),
    max_price: { prompt: input / 10_000, completion: output / 10_000, request: 0 }
  } };
}

/** Gemini 2.5 uses a reasoning-token budget rather than OpenRouter effort levels. */
export function managedWorkspaceRestrictedThinkingBody(thinking: unknown): JsonRecord {
  const disabled = record(thinking) && thinking.type === "disabled";
  // Workspace reads are quick retrieval turns. A small, explicit budget keeps
  // the default cheap while remaining useful for tool planning.
  return { reasoning: { max_tokens: disabled ? 0 : 1024 } };
}

/** Preserve the existing desktop/Hermes reasoning field across the gateway. */
export function projectManagedResponse(value: unknown, alias: string, provider: ManagedProvider) {
  const response = value as JsonRecord;
  if (provider !== "openrouter") return { ...response, model: alias };
  const pick = (source: unknown, keys: string[]) => record(source)
    ? Object.fromEntries(keys.filter(key => source[key] !== undefined).map(key => [key, source[key]])) : {};
  return { ...pick(response, ["id", "object", "created"]), model: alias,
    usage: { ...pick(response.usage, ["prompt_tokens", "completion_tokens", "total_tokens"]),
      prompt_tokens_details: pick(record(response.usage) ? response.usage.prompt_tokens_details : null, ["cached_tokens", "cache_write_tokens"]),
      completion_tokens_details: pick(record(response.usage) ? response.usage.completion_tokens_details : null, ["reasoning_tokens"]),
    }, choices: (Array.isArray(response.choices) ? response.choices : []).map((choice: unknown) => {
    if (!record(choice) || !record(choice.message)) return {};
    const message = choice.message;
    return { ...pick(choice, ["index", "finish_reason"]), message: {
      ...pick(message, ["role", "content", "refusal", "reasoning_content", "reasoning_details"]),
      ...(Array.isArray(message.tool_calls) ? { tool_calls: message.tool_calls.map(call => ({
        ...pick(call, ["id", "type"]), function: pick(record(call) ? call.function : null, ["name", "arguments"]),
      })) } : {}),
      ...(typeof message.reasoning === "string" ? { reasoning_content: message.reasoning } : {}) } };
  }) };
}

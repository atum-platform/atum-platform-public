import assert from "node:assert/strict";
import test from "node:test";

import {
  completesManagedRun, managedAccessAliases, managedChatEndpoint, managedReasoningEfforts, managedThinkingBody,
  isWorkspaceRestrictedOpenRouterAttempt, managedWorkspaceRestrictedThinkingBody, parseManagedChatRequest,
  providerUsageEvidence, managedOpenRouterRouting, projectManagedResponse,
} from "./managed-model-edge.ts";

test("managed edge pins origin, alias, non-streaming, and bounded request shape", () => {
  assert.equal(managedChatEndpoint("deepseek"), "https://api.deepseek.com/v1/chat/completions");
  assert.equal(managedChatEndpoint("moonshot"), "https://api.moonshot.ai/v1/chat/completions");
  for (const model of managedAccessAliases) {
    assert.ok(parseManagedChatRequest({ model, messages: [{ role: "user", content: "hello" }], stream: false }));
  }
  assert.equal(parseManagedChatRequest({ model: "deepseek-v4-flash", messages: [{ role: "user", content: "hello" }] }), null);
  assert.equal(parseManagedChatRequest({ model: "pet", messages: [{ role: "user", content: "hello" }] }), null);
  assert.equal(parseManagedChatRequest({ model: "binh-minh", messages: [{ role: "user", content: "hello" }], stream: true }), null);
  assert.equal(parseManagedChatRequest({ model: "binh-minh", messages: [{ role: "user", content: "hello", authority: "owner" }] }), null);
  assert.equal(parseManagedChatRequest({ model: "binh-minh", messages: [{ role: "user", content: "hello" }], temperature: 2.1 }), null);
  assert.equal(parseManagedChatRequest({ model: "binh-minh", messages: [{ role: "user", content: "hello" }], top_p: 1.1 }), null);
  assert.equal(parseManagedChatRequest({ model: "binh-minh", messages: [{ role: "assistant", content: null, tool_calls: [{}] }] }), null);
});

test("provider evidence requires complete internally consistent usage", () => {
  const response = {
    id: "provider-1", model: "deepseek-v4-flash", choices: [{ finish_reason: "stop" }],
    usage: { prompt_tokens: 12, prompt_cache_hit_tokens: 8, prompt_cache_miss_tokens: 4,
      completion_tokens: 3, completion_tokens_details: { reasoning_tokens: 2 }, total_tokens: 15 },
  };
  assert.deepEqual(providerUsageEvidence(response, "deepseek-v4-flash"), {
    provider_request_id: "provider-1", provider_model: "deepseek-v4-flash", prompt_tokens: 12,
    prompt_cache_hit_tokens: 8, prompt_cache_miss_tokens: 4, completion_tokens: 3, reasoning_tokens: 2, total_tokens: 15,
  });
  assert.equal(providerUsageEvidence({ ...response, usage: { ...response.usage, total_tokens: 16 } }, "deepseek-v4-flash"), null);
  assert.equal(completesManagedRun(response), true);
  assert.equal(completesManagedRun({ ...response, choices: [{ finish_reason: "tool_calls" }] }), false);

  const moonshot = {
    id: "provider-2", model: "kimi-k3", choices: [{ finish_reason: "stop" }],
    usage: { prompt_tokens: 12, cached_tokens: 8, completion_tokens: 3, total_tokens: 15 },
  };
  assert.deepEqual(providerUsageEvidence(moonshot, "kimi-k3", "moonshot"), {
    provider_request_id: "provider-2", provider_model: "kimi-k3", prompt_tokens: 12,
    prompt_cache_hit_tokens: 8, prompt_cache_miss_tokens: 4, completion_tokens: 3, reasoning_tokens: 0, total_tokens: 15,
  });
  assert.equal(providerUsageEvidence({ ...moonshot, usage: { ...moonshot.usage, cached_tokens: 13 } }, "kimi-k3", "moonshot"), null);
});

test("managed requests carry only advertised reasoning depths", () => {
  const base = { model: "binh-minh", messages: [{ role: "user", content: "hello" }] };

  for (const effort of managedReasoningEfforts) {
    assert.ok(parseManagedChatRequest({ ...base, reasoning_effort: effort }), effort);
  }
  assert.ok(parseManagedChatRequest({ ...base, thinking: { type: "enabled" } }));
  assert.ok(parseManagedChatRequest({ ...base, thinking: { type: "disabled" } }));

  // Depths DeepSeek collapses onto another level must not look supported.
  assert.equal(parseManagedChatRequest({ ...base, reasoning_effort: "medium" }), null);
  assert.equal(parseManagedChatRequest({ ...base, reasoning_effort: "xhigh" }), null);
  assert.equal(parseManagedChatRequest({ ...base, reasoning_effort: "ultra" }), null);
  assert.equal(parseManagedChatRequest({ ...base, reasoning_effort: "" }), null);
  assert.equal(parseManagedChatRequest({ ...base, thinking: { type: "on" } }), null);
  assert.equal(parseManagedChatRequest({ ...base, thinking: { type: "enabled", budget: 1 } }), null);
  assert.equal(parseManagedChatRequest({ ...base, thinking: true }), null);
});

test("thinking params are re-emitted in each provider's own vocabulary", () => {
  assert.deepEqual(managedThinkingBody("deepseek", "max", undefined), {
    reasoning_effort: "max",
    thinking: { type: "enabled" },
  });
  assert.deepEqual(managedThinkingBody("deepseek", "low", { type: "enabled" }), {
    reasoning_effort: "low",
    thinking: { type: "enabled" },
  });

  // Moonshot tops out at high, so max must land there rather than be sent verbatim.
  assert.deepEqual(managedThinkingBody("moonshot", "max", undefined), {
    reasoning_effort: "high",
    thinking: { type: "enabled" },
  });
  assert.deepEqual(managedThinkingBody("moonshot", "low", undefined), {
    reasoning_effort: "low",
    thinking: { type: "enabled" },
  });

  // Thinking off wins over any depth, and an absent depth sends nothing at all.
  assert.deepEqual(managedThinkingBody("deepseek", "max", { type: "disabled" }), {
    thinking: { type: "disabled" },
  });
  assert.deepEqual(managedThinkingBody("deepseek", undefined, undefined), {});
  assert.deepEqual(managedThinkingBody("deepseek", "medium", undefined), {});
});

function gatewayResponse() {
  return { id: "gen-openrouter-1", model: "deepseek/deepseek-v4-flash", choices: [
    { finish_reason: "tool_calls", message: { role: "assistant", content: null, reasoning: "Plan the tool call",
      tool_calls: [{ id: "call-1", type: "function", function: { name: "terminal", arguments: "{}" } }] } }],
    usage: { prompt_tokens: 12, completion_tokens: 3, total_tokens: 15, cost: 0.00000517,
      prompt_tokens_details: { cached_tokens: 8 }, completion_tokens_details: { reasoning_tokens: 2 } } };
}

test("OpenRouter records charged cost independently from cache statistics", () => {
  const value = gatewayResponse();
  const evidence = providerUsageEvidence(value, value.model, "openrouter");
  assert.equal(evidence?.provider_cost_usd, "0.00000517");
  assert.equal(evidence?.prompt_cache_hit_tokens, 8);
  assert.equal(evidence?.prompt_cache_miss_tokens, 4);
  const missingCache = { ...value, usage: { ...value.usage, prompt_tokens_details: {} } };
  const unknown = providerUsageEvidence(missingCache, value.model, "openrouter");
  assert.equal(unknown?.provider_cost_usd, evidence?.provider_cost_usd);
  assert.equal(unknown?.prompt_cache_hit_tokens, null);
  assert.equal(unknown?.prompt_cache_miss_tokens, null);
  for (const cost of [undefined, null, "0.01", -1, Infinity, NaN, 10001]) {
    assert.equal(providerUsageEvidence({ ...value, usage: { ...value.usage, cost } }, value.model, "openrouter"), null);
  }
  assert.equal(providerUsageEvidence({ ...value, usage: { ...value.usage, cost: 0 } }, value.model, "openrouter")?.provider_cost_usd, "0");
  assert.equal(providerUsageEvidence({ ...value, model: `${value.model}-untrusted` }, value.model, "openrouter"), null);
  assert.ok(providerUsageEvidence({ ...value, model: `${value.model}-20260423` }, value.model, "openrouter"));
  assert.equal(providerUsageEvidence({ ...value, usage: { ...value.usage, prompt_tokens_details: { cached_tokens: 13 } } }, value.model, "openrouter"), null);
});

test("OpenRouter routing pins server prices and forbids client-controlled routing", () => {
  const pin = { provider_route: "nextbit/fp8", rate_cache_miss_100_picodollars: 1500, rate_output_100_picodollars: 3500 };
  assert.deepEqual(managedOpenRouterRouting(pin), { provider: { only: ["nextbit/fp8"], allow_fallbacks: false,
    require_parameters: true, data_collection: "deny", max_price: { prompt: 0.15, completion: 0.35, request: 0 } } });
  assert.deepEqual(managedOpenRouterRouting({
    provider: "openrouter", provider_route: "google-vertex/global", provider_model: "google/gemini-2.5-flash",
    rate_cache_miss_100_picodollars: 3000, rate_output_100_picodollars: 25000
  }), { provider: { only: ["google-vertex/global"], allow_fallbacks: false, require_parameters: true,
    data_collection: "deny", zdr: true, max_price: { prompt: 0.3, completion: 2.5, request: 0 } } });
  assert.deepEqual(managedOpenRouterRouting({
    provider: "openrouter", provider_route: "google-vertex/global", provider_model: "google/gemini-2.5-flash-other",
    rate_cache_miss_100_picodollars: 3000, rate_output_100_picodollars: 25000
  }), { provider: { only: ["google-vertex/global"], allow_fallbacks: false, require_parameters: true,
    data_collection: "deny", max_price: { prompt: 0.3, completion: 2.5, request: 0 } } });
  assert.equal(managedOpenRouterRouting({ ...pin, provider_route: null }), null);
  assert.equal(managedOpenRouterRouting({ ...pin, rate_output_100_picodollars: -1 }), null);
  for (const key of ["provider", "models", "plugins", "transforms", "usage", "reasoning"]) {
    assert.equal(parseManagedChatRequest({ model: "binh-minh", messages: [{ role: "user", content: "hi" }], [key]: {} }), null);
  }
});

test("OpenRouter reasoning and tool responses preserve the installed Hermes seam", () => {
  assert.deepEqual(managedThinkingBody("openrouter", "max", undefined), { reasoning: { enabled: true, effort: "max" } });
  assert.deepEqual(managedThinkingBody("openrouter", "high", { type: "disabled" }), { reasoning: { enabled: false } });
  const original = gatewayResponse();
  const projected = projectManagedResponse(original, "binh-minh", "openrouter") as any;
  assert.equal(projected.model, "binh-minh");
  assert.equal(projected.choices[0].message.reasoning_content, "Plan the tool call");
  assert.deepEqual(projected.choices[0].message.tool_calls, original.choices[0]!.message.tool_calls);
  assert.equal(completesManagedRun(projected), false);
  assert.equal(original.model, "deepseek/deepseek-v4-flash");
  const clean = projectManagedResponse({ ...original, provider: "private provider", diagnostic: "private",
    usage: { ...original.usage, cost_details: { upstream_inference_cost: 1 }, is_byok: false } }, "binh-minh", "openrouter") as any;
  assert.equal(clean.provider, undefined);
  assert.equal(clean.diagnostic, undefined);
  assert.equal(clean.usage.cost, undefined);
  assert.equal(clean.usage.cost_details, undefined);
  assert.equal(clean.usage.is_byok, undefined);
  assert.deepEqual(clean.usage.prompt_tokens_details, { cached_tokens: 8 });
  for (const [model, returned] of [["deepseek/deepseek-v4-flash-0731", "deepseek/deepseek-v4-flash-20260731"],
    ["deepseek/deepseek-v4-pro-0813", "deepseek/deepseek-v4-pro-20260813"]]) {
    assert.ok(providerUsageEvidence({ ...original, model: returned }, model!, "openrouter"));
    assert.equal(providerUsageEvidence({ ...original, model: `${returned}-other` }, model!, "openrouter"), null);
  }
});

test("Workspace Gemini uses a bounded reasoning-token budget", () => {
  assert.deepEqual(managedWorkspaceRestrictedThinkingBody(undefined), { reasoning: { max_tokens: 1024 } });
  assert.deepEqual(managedWorkspaceRestrictedThinkingBody({ type: "disabled" }), { reasoning: { max_tokens: 0 } });
});

test("Workspace source eligibility requires every pinned reservation field", () => {
  const protectedAttempt = {
    provider: "openrouter", provider_route: "google-vertex/global", provider_model: "google/gemini-2.5-flash",
  };
  assert.equal(isWorkspaceRestrictedOpenRouterAttempt(protectedAttempt), true);
  assert.equal(isWorkspaceRestrictedOpenRouterAttempt({ ...protectedAttempt, provider: "deepseek" }), false);
  assert.equal(isWorkspaceRestrictedOpenRouterAttempt({ ...protectedAttempt, provider_route: "google-vertex" }), false);
  assert.equal(isWorkspaceRestrictedOpenRouterAttempt({ ...protectedAttempt, provider_model: "google/gemini-2.5-flash-preview" }), false);
});


test("assistant reasoning details can round-trip without granting routing authority", () => {
  const details = [{ type: "reasoning.text", text: "fixture", format: "unknown", index: 0 }];
  const body = { model: "binh-minh", messages: [{ role: "assistant", content: "hello", reasoning_details: details }] };
  assert.deepEqual(parseManagedChatRequest(body), body);
  assert.equal(parseManagedChatRequest({ ...body, messages: [{ ...body.messages[0], role: "user" }] }), null);
  assert.equal(parseManagedChatRequest({ ...body, messages: [{ ...body.messages[0], reasoning_details: [{}] }] }), null);
});

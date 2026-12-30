#!/usr/bin/env node
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const load = (path) => JSON.parse(readFileSync(resolve(root, path), 'utf8'));
const yaml = (path) => JSON.parse(execFileSync('python3', ['-c',
  'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))', resolve(root, path)], { encoding: 'utf8' }));
const canonical = (value) => Array.isArray(value) ? `[${value.map(canonical).join(',')}]`
  : value !== null && typeof value === 'object'
    ? `{${Object.entries(value).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0)
      .map(([key, child]) => `${JSON.stringify(key)}:${canonical(child)}`).join(',')}}`
    : JSON.stringify(value);
const decimal = (value) => {
  const [whole, fraction = ''] = String(value).split('.');
  assert.match(whole, /^(?:0|[1-9][0-9]*)$/u);
  assert.match(fraction, /^[0-9]{0,8}$/u);
  return BigInt(whole) * 100_000_000n + BigInt((fraction + '00000000').slice(0, 8));
};
const ceilDiv = (value, divisor) => (value + divisor - 1n) / divisor;
const shelfMigration = readFileSync(resolve(root, 'supabase/migrations/0431_openrouter_picker_catalog.sql'), 'utf8');
const terraMigration = readFileSync(resolve(root, 'supabase/migrations/0436_nhat_thuc_terra.sql'), 'utf8');
const dispatchCeiling = 21_757_248_000n;

const policy = load('spec/model-choice/v1.8/fixtures/shelf-policy.json');
const catalog = load('spec/model-choice/v1.8/fixtures/shelf-catalog.json');
const livePolicy = load('spec/model-choice/v1.8/fixtures/live-policy.json');
const reserves = load('spec/model-choice/v1.8/fixtures/shelf-reservation-input-prices.json');
const routes = load('spec/model-choice/v1.8/fixtures/shelf-routes.json');
const capture = load('evidence/openrouter/2026-11-09/snapshot.json');
for (const request of capture.requests) {
  assert.equal(createHash('sha256').update(readFileSync(resolve(root, 'evidence/openrouter/2026-11-09', request.file))).digest('hex'), request.sha256);
}
const evidence = { models: load('evidence/openrouter/2026-11-09/models.json').data.map(row => ({
  id: row.id, canonical: row.canonical_slug, providerContextBudget: row.context_length,
  providerOutputLimit: row.top_provider.max_completion_tokens, inputModalities: row.architecture.input_modalities,
  efforts: row.reasoning?.supported_efforts ?? [], supportsTools: row.supported_parameters.includes('tools'),
})) };
const prices = yaml('services/gateway/atum-models.yaml');
const config = yaml('services/gateway/config.yaml');
const served = new Map(config.model_list.map((row) => [row.model_name, row.litellm_params]));
const digest = createHash('sha256').update(canonical({policy,reservationInputUsdPerMtok:reserves,routes}), 'utf8').digest('hex');

assert.equal(digest, catalog.shelfPolicyDigest);
assert.equal(createHash("sha256").update(canonical(livePolicy)).digest("hex"), catalog.policyDigest);
assert.equal(policy.models.length, catalog.models.length);
assert.equal(new Set(policy.models.map((model) => model.alias)).size, policy.models.length);
assert.ok(policy.models.some((model) => model.alias === policy.defaultModel));
assert.ok(served.has(policy.defaultModel), 'default model: missing gateway route');
assert.equal(served.get('default')?.model, served.get(policy.defaultModel).model,
  'default: bounded alias must serve the default model route');
assert.deepEqual(prices['default'], prices[policy.defaultModel],
  'default: bounded alias must price exactly like the default model');

for (const model of policy.models) {
  assert.doesNotMatch(model.providerModel, /(?:^~|latest|:batch)/u, `${model.alias}: moving/batch provider id`);
  const captured = evidence.models.find((row) => row.id === model.providerModel);
  assert.ok(captured, `${model.alias}: missing catalogue evidence`);
  assert.equal(captured.canonical, model.providerCanonical, `${model.alias}: canonical slug`);
  assert.equal(captured.providerContextBudget, model.providerContextBudget, `${model.alias}: provider context`);
  assert.equal(captured.providerOutputLimit, model.providerOutputLimit, `${model.alias}: provider output`);
  assert.ok(model.inputModalities.every(value => captured.inputModalities.includes(value)), `${model.alias}: input modalities`);
  assert.ok(model.contextBudget + model.outputBudget <= model.providerContextBudget, `${model.alias}: context budget`);
  assert.ok(model.outputBudget <= model.providerOutputLimit, `${model.alias}: output budget`);
  assert.ok(model.efforts.every((effort) => captured.efforts.includes(effort)), `${model.alias}: efforts`);
  assert.equal(captured.supportsTools, true, `${model.alias}: tools`);

  const price = prices[model.alias];
  assert.ok(price, `${model.alias}: missing gateway price`);
  assert.equal(Number(price.context_tokens), model.alias === "nguyet-thuc" ? 1_000_000 : model.contextBudget, `${model.alias}: gateway context`);
  assert.equal(Number(price.max_output_tokens), model.outputBudget, `${model.alias}: gateway output`);
  assert.deepEqual(price.efforts, model.efforts, `${model.alias}: gateway efforts`);
  assert.equal(price.default_effort, model.defaultEffort, `${model.alias}: gateway default effort`);
  assert.equal(String(price.input_usd_per_mtok), model.inputUsdPerMtok, `${model.alias}: input price`);
  assert.equal(String(price.output_usd_per_mtok), model.outputUsdPerMtok, `${model.alias}: output price`);

  const route = served.get(model.alias);
  assert.ok(route, `${model.alias}: missing gateway route`);
  assert.equal(route.model, `openrouter/${model.providerModel}`, `${model.alias}: exact route model`);
  // The reliability plan §6.1 A (LA8) raises upstream waits to at least Hermes's own:
  // 600-1,800 s for a non-streamed answer, exactly 120 s between streamed chunks
  // (the plan's value; this slice pins the floor of the range).
  assert.ok(route.timeout >= 600 && route.timeout <= 1800, `${model.alias}: non-streamed wait`);
  assert.equal(route.stream_timeout, 120, `${model.alias}: streamed wait`);
  assert.equal(route.extra_body?.usage?.include, true);
  const provider = route.extra_body?.provider;
  assert.equal(provider?.data_collection, 'deny');
  assert.equal(provider?.zdr, undefined);
  if (!['nguyet-thuc','nhat-thuc'].includes(model.alias)) {
    assert.deepEqual(provider?.only, routes.find(row => row.alias === model.alias).providerOnly);
  } else {
    assert.equal(provider?.only, undefined);
  }
  assert.equal(provider?.allow_fallbacks, false);
  assert.equal(provider?.require_parameters, true);
  assert.equal(decimal(provider?.max_price?.prompt), decimal(model.inputUsdPerMtok));
  assert.equal(decimal(provider?.max_price?.completion), decimal(model.outputUsdPerMtok));
  assert.equal(Number(provider?.max_price?.request), 0);

  // USD/Mtoken × tokens is micro-USD. Round after the 20% safety factor,
  // then multiply by the pinned 40,500 Protons/USD exactly as the gateway does.
  const raw = BigInt(model.contextBudget) * decimal(reserves[model.alias])
    + BigInt(model.outputBudget) * decimal(model.outputUsdPerMtok);
  const microUsd = ceilDiv(raw * 12_000n, 100_000_000n * 10_000n);
  const ceiling = microUsd * 40_500n;
  assert.equal(ceiling, BigInt(model.maxTurnMicroProtons), `${model.alias}: maximum hold`);
  if (["nguyet-thuc","nhat-thuc"].includes(model.alias)) assert.ok(ceiling <= dispatchCeiling, `${model.alias}: live dispatch ceiling`);
}

for (const value of ["alias='nhat-thuc'", "provider_model='openai/gpt-6.1-sol'", '43514496000'])
  assert.ok(shelfMigration.includes(value), `0431 immutable Sol predecessor missing ${value}`);
for (const value of ['Nhật Thực 1.2', 'openai/gpt-6.1-terra', 'openai/gpt-6.1-terra-20261026',
  '21757248000']) assert.ok(terraMigration.includes(value), `0436 missing ${value}`);

assert.equal(served.get('google-protected')?.extra_body?.provider?.data_collection, 'deny');
assert.equal(served.get('google-protected')?.extra_body?.provider?.zdr, true);
assert.equal(capture.requests[0].sourceSha256, catalog.catalogSha256);
console.log(`MODEL_POLICY_OK aliases=${policy.models.length} digest=${digest}`);

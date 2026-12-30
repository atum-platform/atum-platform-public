#!/usr/bin/env node
// Execute the actual controller source and its actual vendored validators from
// the exact Platform client subtree against the post-0431 PostgreSQL JSON projection.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import ts from 'typescript';

const [stateFile, platformRepo = fileURLToPath(new URL('../', import.meta.url)), platformRef = 'HEAD'] = process.argv.slice(2);
assert.ok(stateFile, 'usage: node scripts/test-openrouter-controller-pins.mjs post-0431.json [platform-repo] [ref]');
const state = JSON.parse(readFileSync(stateFile, 'utf8'));
const show = path => execFileSync('git', ['-C', platformRepo, 'show', `${platformRef}:client/${path}`], {encoding:'utf8'});
const revision = execFileSync('git', ['-C', platformRepo, 'rev-parse', platformRef], {encoding:'utf8'}).trim();
const runtime = mkdtempSync(join(tmpdir(), 'atum-controller-pins-'));
try {
  const sourcePath = 'packages/cloud-controller/src/agent/managed-model.ts';
  const controllerSource = show(sourcePath);
  const modules = new Map([[sourcePath, controllerSource],
    ['packages/device-protocol/schema.ts', show('packages/device-protocol/schema.ts')],
    ['packages/device-protocol/contract-packs.ts', show('packages/device-protocol/contract-packs.ts')]]);
  for (const [path, source] of modules) {
    const target = join(runtime, path.replace(/\.ts$/u, '.js'));
    mkdirSync(dirname(target), {recursive:true});
    writeFileSync(target, ts.transpileModule(source, {compilerOptions:{
      module:ts.ModuleKind.CommonJS, target:ts.ScriptTarget.ES2022, esModuleInterop:true,
    }}).outputText);
    for (const match of source.matchAll(/from\s+["'](\.\/[^"']+\.json)["']/gu)) {
      const jsonPath = join(dirname(path), match[1]);
      const destination = join(runtime, jsonPath);
      mkdirSync(dirname(destination), {recursive:true});
      writeFileSync(destination, show(jsonPath));
    }
  }
  const require = createRequire(join(runtime, 'entry.cjs'));
  const { managedPins } = require(join(runtime, sourcePath.replace(/\.ts$/u, '.js')));
  const fixture = JSON.parse(show('packages/device-protocol/fixtures/cloud-execution-v1.14/fixtures/managed-lineup-default.response.json'));
  assert.equal(state.policy.policy_digest, '08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c');
  assert.deepEqual(state.dispatch.aliases, ['default','nguyet-thuc','nhat-thuc']);
  for (const alias of state.dispatch.aliases) {
    const model = state.models.find(row => row.alias === (alias === 'default' ? 'nguyet-thuc' : alias));
    assert.ok(model?.active);
    const dispatch = structuredClone(fixture);
    Object.assign(dispatch.grants.model, {alias, aliases:[alias], model:model.alias,
      policyDigest:state.policy.policy_digest, contextBudget:model.context_tokens,
      outputBudget:model.max_output_tokens, maxTurnMicroProtons:model.max_turn_micro_protons,
      ceilingMicroProtons:state.dispatch.model_ceiling_micro_protons});
    dispatch.budget.ceilingMicroProtons = state.dispatch.model_ceiling_micro_protons;
    assert.deepEqual(managedPins(dispatch, dispatch.invocationId), {
      alias, effort:'medium', contextLength:model.context_tokens, outputBudget:65536,
    }, `${alias}: deployed managedPins rejected post-0431 state`);
    for (const mutate of [d => { d.grants.model.policyDigest='a'.repeat(64); },
      d => { d.grants.model.contextBudget+=1; }, d => { d.grants.model.maxTurnMicroProtons+=1; },
      d => { d.grants.model.alias='opus'; d.grants.model.aliases=['opus']; d.grants.model.model='opus'; }]) {
      const invalid=structuredClone(dispatch); mutate(invalid);
      assert.equal(managedPins(invalid, invalid.invocationId), undefined, `${alias}: drift accepted`);
    }
  }
  console.log(`DEPLOYED_MANAGED_PINS_OK aliases=3 negative=12 platform_ref=${platformRef} platform_sha=${revision} source_sha256=${createHash('sha256').update(controllerSource).digest('hex')}`);
} finally { rmSync(runtime, {recursive:true,force:true}); }

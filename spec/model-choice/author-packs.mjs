#!/usr/bin/env node
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '../..')
const check = process.argv.includes('--check')
const BASE_DIR = 'spec/model-choice/v1.1'
const V12_DIR = 'spec/model-choice/v1.2'
const V13_DIR = 'spec/model-choice/v1.3'
const BASE_PIN = 'e43a2ff807eba0b5d60fe2a5718b94f5234189c211915275126b01f37569036e'
const CATALOG_SHA256 = '572b1c16944f5296346e9da58d4c82b0743e8768714d61eaeb6e7238edbcc08d'
const AGENT = '11111111-1111-4111-8111-111111111111'
const REQUEST = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'

const json = value => `${JSON.stringify(value, null, 2)}\n`
const clone = value => structuredClone(value)
const readJson = (root, path) => JSON.parse(root.files.get(path).toString('utf8'))

function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`
  if (value !== null && typeof value === 'object') {
    return `{${Object.entries(value).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0)
      .map(([key, child]) => `${JSON.stringify(key)}:${canonical(child)}`).join(',')}}`
  }
  return JSON.stringify(value)
}

function sha256(value) {
  return createHash('sha256').update(value).digest('hex')
}

function packDigest(files, names) {
  const digest = createHash('sha256')
  for (const name of names) {
    const encoded = Buffer.from(name)
    const body = files.get(name)
    const pathLength = Buffer.alloc(4)
    const bodyLength = Buffer.alloc(8)
    pathLength.writeUInt32BE(encoded.length)
    bodyLength.writeBigUInt64BE(BigInt(body.length))
    digest.update(pathLength).update(encoded).update(bodyLength).update(body)
  }
  return digest.digest('hex')
}

function diskPack(dir) {
  const root = join(repo, dir)
  const contract = JSON.parse(readFileSync(join(root, 'contract.json'), 'utf8'))
  const files = new Map(contract.pack_files.map(name => [name, readFileSync(join(root, name))]))
  const digest = packDigest(files, contract.pack_files)
  const pin = readFileSync(join(root, 'PINNED-SHA256'), 'utf8').trim()
  if (digest !== pin) throw new Error(`${dir}: computed ${digest}, pinned ${pin}`)
  return { dir, contract, files, digest }
}

function modelPolicy() {
  return {
    profile: 'atum.managed-model-policy/1',
    policyVersion: '2026-10-17.1',
    defaultModel: 'nguyet-thuc',
    models: [
      {
        alias: 'nguyet-thuc', displayName: 'Nguyệt Thực 1.3',
        providerModel: 'openai/gpt-6-luna', providerCanonical: 'openai/gpt-6-luna-20260922',
        providerContextBudget: 1_050_000, providerOutputLimit: 128_000,
        contextBudget: 1_000_000, outputBudget: 16_384,
        efforts: ['low', 'medium', 'high'], defaultEffort: 'medium',
        inputUsdPerMtok: '0.20', outputUsdPerMtok: '0.75',
        maxTurnMicroProtons: 10_317_213_000, supportsTools: true,
        inputModalities: ['file', 'image', 'text']
      },
      {
        alias: 'nhat-thuc', displayName: 'Nhật Thực 1.1',
        providerModel: 'openai/gpt-6.1-sol', providerCanonical: 'openai/gpt-6.1-sol-20260929',
        providerContextBudget: 1_050_000, providerOutputLimit: 128_000,
        contextBudget: 120_000, outputBudget: 16_384,
        efforts: ['low', 'medium', 'high'], defaultEffort: 'medium',
        inputUsdPerMtok: '2.00', outputUsdPerMtok: '10.00',
        maxTurnMicroProtons: 19_626_624_000, supportsTools: true,
        inputModalities: ['file', 'image', 'text']
      }
    ]
  }
}

function catalogEvidence() {
  return {
    profile: 'atum.openrouter-catalog-evidence/1',
    capturedAt: '2026-10-18',
    source: 'openrouter-models-api',
    fullCatalogSha256: CATALOG_SHA256,
    models: [
      {
        id: 'openai/gpt-6-luna', canonical: 'openai/gpt-6-luna-20260922',
        providerContextBudget: 1_050_000, providerOutputLimit: 128_000,
        inputUsdPerMtok: '0.20', outputUsdPerMtok: '0.75',
        efforts: ['low', 'medium', 'high', 'xhigh', 'max', 'none'],
        supportsTools: true, inputModalities: ['file', 'image', 'text']
      },
      {
        id: 'openai/gpt-6.1-sol', canonical: 'openai/gpt-6.1-sol-20260929',
        providerContextBudget: 1_050_000, providerOutputLimit: 128_000,
        inputUsdPerMtok: '2.00', outputUsdPerMtok: '10.00',
        efforts: ['low', 'medium', 'high', 'xhigh', 'max'],
        supportsTools: true, inputModalities: ['file', 'image', 'text']
      }
    ]
  }
}

function offer(row, eligibility = { state: 'ready' }) {
  return {
    alias: row.alias,
    displayName: row.displayName,
    providerModel: row.providerModel,
    contextBudget: row.contextBudget,
    outputBudget: row.outputBudget,
    efforts: row.efforts,
    defaultEffort: row.defaultEffort,
    cost: {
      currency: 'USD', inputPerMtok: row.inputUsdPerMtok,
      outputPerMtok: row.outputUsdPerMtok, maxTurnMicroProtons: row.maxTurnMicroProtons
    },
    eligibility,
    inputModalities: row.inputModalities,
    supportsTools: true
  }
}

function activeGrant(row, alias, digest, effort = row.defaultEffort) {
  return {
    profile: 'atum.model-grant/1', state: 'active', alias, model: row.alias,
    effort, policyDigest: digest, contextBudget: row.contextBudget,
    outputBudget: row.outputBudget, maxTurnMicroProtons: row.maxTurnMicroProtons
  }
}

function unavailableGrant(digest, reason = 'model_not_allowed') {
  return { profile: 'atum.model-grant/1', state: 'unavailable', reason, policyDigest: digest }
}

function snapshot(policy, digest, { saved = false, unavailable = false } = {}) {
  const [luna, sol] = policy.models
  const chosen = saved ? sol : luna
  const models = policy.models.map(row => offer(
    row,
    unavailable && row.alias === chosen.alias
      ? { state: 'unavailable', reason: 'model_not_allowed' }
      : { state: 'ready' }
  ))
  return {
    profile: 'atum.model-choice/1.1', agentPrincipal: AGENT,
    revision: saved ? 1 : 0, source: saved ? 'saved' : 'default',
    policyVersion: policy.policyVersion, policyDigest: digest,
    choice: { v: 2, source: 'atum', model: chosen.alias, effort: chosen.defaultEffort },
    models, runtimes: [{ runtime: 'cloud' }],
    grant: unavailable
      ? unavailableGrant(digest)
      : activeGrant(chosen, saved ? chosen.alias : 'default', digest)
  }
}

function build12(base) {
  if (base.digest !== BASE_PIN) throw new Error(`${BASE_DIR}: expected ${BASE_PIN}, found ${base.digest}`)
  const contract = clone(base.contract)
  const files = new Map(base.files)
  const policy = modelPolicy()
  const digest = sha256(canonical(policy))

  contract.version = '1.2'
  contract.base = {
    contract: 'atum.model-choice/1.1', path: BASE_DIR, sha256: base.digest,
    rule: 'policy revision: the atum.model-choice/1.1 wire stays unchanged; the frozen managed policy becomes the two-row LU-R1 line-up'
  }
  contract.row = 'Reliability-first §16.4 contract 2 / LU-R1 (2026-10-18)'
  contract.amendments = [
    { id: 'LU-R1', change: 'policy 2026-10-17.1 contains Nguyệt Thực 1.3 on GPT-6 Luna and Nhật Thực 1.1 on GPT-6.1 Sol; Thái Cực has no server alias and remains a client-only disabled row' },
    { id: 'MONEY', change: 'Nguyệt Thực keeps its existing pin and budgets; Nhật Thực uses 120000 input and 16384 output so its worst hold stays below the unchanged 20000-Proton turn ceiling' },
    { id: 'ALIAS-RETIREMENT', change: 'when this policy activates, a saved choice whose alias is absent from the two-row map is atomically rewritten to the server recommendation at a higher revision and produces a visible policy-change notice; the server never emits an invalid snapshot or silently preserves a retired provider route' },
    { id: 'WIRE', change: 'the provider wire profile remains atum.model-choice/1.1; no route, flag, migration, dispatch alias or production value changes in this contract pack' }
  ]

  files.set('fixtures/policy-map.json', Buffer.from(json(policy)))
  files.set('fixtures/openrouter-catalog-evidence.json', Buffer.from(json(catalogEvidence())))
  files.set('fixtures/provider-default.response.json', Buffer.from(json(snapshot(policy, digest))))
  files.set('fixtures/provider-saved.response.json', Buffer.from(json(snapshot(policy, digest, { saved: true }))))
  files.set('fixtures/provider-unavailable.response.json', Buffer.from(json(snapshot(policy, digest, { saved: true, unavailable: true }))))
  files.set('fixtures/grant-default.response.json', Buffer.from(json(activeGrant(policy.models[0], 'default', digest))))
  files.set('fixtures/grant-saved.response.json', Buffer.from(json(activeGrant(policy.models[1], 'nhat-thuc', digest))))
  files.set('fixtures/grant-unavailable.response.json', Buffer.from(json(unavailableGrant(digest))))
  files.set('fixtures/choice-write.request.json', Buffer.from(json({
    profile: 'atum.model-choice/1.1', requestId: REQUEST, expectedRevision: 0,
    policyDigest: digest,
    choice: { v: 2, source: 'atum', model: 'nhat-thuc', effort: 'medium' }
  })))
  files.set('fixtures/choice-write-secret.request.json', Buffer.from(json({
    profile: 'atum.model-choice/1.1', requestId: REQUEST, expectedRevision: 0,
    policyDigest: digest,
    choice: { v: 2, source: 'atum', model: 'nhat-thuc', effort: 'medium', accessToken: 'synthetic-only' }
  })))
  files.set('fixtures/error-policy-changed.response.json', Buffer.from(json({
    error: 'matrix_409', details: { reason: 'policy_changed' }, policyDigest: digest
  })))
  files.set('README.md', Buffer.from(readme12(base.digest, digest)))
  return finalize(V12_DIR, contract, files)
}

function build13(base) {
  const contract = clone(base.contract)
  const files = new Map(base.files)
  const privateFields = ['*secret*', '*token*', '*api_key*', '*authorization*', '*password*', 'baseUrl', 'endpoint', 'url']
  const spendVariant = (state, notice) => ({ type: 'object', required: {
    day: { type: 'string', min: 10, max: 10, pattern: '[0-9]{4}-[0-9]{2}-[0-9]{2}' },
    usedProtons: { type: 'integer', min: 0, max: 9_007_199_254_740_991 },
    state: { const: state }, notice: { const: notice }
  } })

  contract.version = '1.3'
  contract.base = {
    contract: 'atum.model-choice/1.2', path: V12_DIR, sha256: base.digest,
    rule: 'additive: every 1.2 type, message and fixture is carried byte for byte; 1.3 adds destination/source choice and daily-cap records'
  }
  contract.row = 'Reliability-first §16.4 contract 2: per-destination/source choice and daily cap (2026-10-18)'
  contract.amendments = [
    ...(contract.amendments ?? []),
    { id: 'DESTINATION-SOURCE', change: 'the server stores at most one choice per destination; cloud accepts only Atum, while ChatGPT-plan and own-key choices remain Mac-local and secret-free' },
    { id: 'CAP-STATE', change: 'daily spend state is derived from the configured cap: cap 0 is always normal, otherwise below 80 percent is normal, 80 percent through below 100 percent is warning, and at or above 100 percent is exhausted after the completed call' }
  ]
  contract.parameters = {
    ...(contract.parameters ?? {}),
    default_daily_protons: 200_000,
    unlimited_daily_protons: 0,
    warning_percent: 80,
    day_boundary_timezone: 'Asia/Ho_Chi_Minh',
    counted_spend: 'atum_billed_only'
  }
  contract.types = {
    ...contract.types,
    managed_effort: { enum: ['low', 'medium', 'high'] },
    destination_id: { anyOf: [
      { const: 'cloud' },
      { type: 'string', min: 5, max: 132, pattern: 'mac:[A-Za-z0-9_-]+' }
    ] },
    own_key_source: { type: 'string', min: 9, max: 80, pattern: 'own_key:[a-z0-9][a-z0-9_-]*' },
    destination_choice: { anyOf: [
      { type: 'object', required: {
        destination: { const: 'cloud' }, source: { const: 'atum' },
        model: { ref: 'policyAlias' }, effort: { ref: 'managed_effort' }
      } },
      { type: 'object', required: {
        destination: { type: 'string', min: 5, max: 132, pattern: 'mac:[A-Za-z0-9_-]+' },
        source: { const: 'atum' }, model: { ref: 'policyAlias' }, effort: { ref: 'managed_effort' }
      } },
      { type: 'object', required: {
        destination: { type: 'string', min: 5, max: 132, pattern: 'mac:[A-Za-z0-9_-]+' },
        source: { const: 'chatgpt_plan' }, model: { ref: 'modelRef' }, effort: { ref: 'effort' }
      } },
      { type: 'object', required: {
        destination: { type: 'string', min: 5, max: 132, pattern: 'mac:[A-Za-z0-9_-]+' },
        source: { ref: 'own_key_source' }, model: { ref: 'modelRef' }, effort: { ref: 'effort' }
      } }
    ] },
    recommended_choice: { type: 'object', required: {
      source: { const: 'atum' }, model: { ref: 'policyAlias' }, effort: { ref: 'managed_effort' }
    } },
    daily_cap: { type: 'object', required: {
      dailyProtons: { type: 'integer', min: 0, max: 9_007_199_254_740_991 },
      timeZone: { const: 'Asia/Ho_Chi_Minh' }, warningPercent: { const: 80 },
      counts: { const: 'atum_billed_only' }
    } },
    daily_spend: { anyOf: [
      spendVariant('normal', 'none'),
      spendVariant('warning', 'eighty_percent'),
      spendVariant('exhausted', 'exhausted')
    ] }
  }
  contract.directions = {
    ...contract.directions,
    destination_owner_to_provider: {
      description: 'The authenticated owner changes one agent destination choice or daily cap; owner and agent identities are server-derived.',
      forbidden_fields: privateFields
    },
    destination_provider_to_owner: {
      description: 'Sanitized per-destination choices, recommendation, cap and spend state for the authenticated owner.',
      forbidden_fields: privateFields
    }
  }
  contract.messages = {
    ...contract.messages,
    'destination.choice.write': {
      direction: 'destination_owner_to_provider',
      schema: { type: 'object', required: {
        profile: { const: 'atum.model-choice/1.3' }, requestId: { ref: 'agentPrincipal' },
        expectedRevision: { type: 'integer', min: 0, max: 9_007_199_254_740_991 },
        policyDigest: { ref: 'sha256' }, choice: { ref: 'destination_choice' }
      } }
    },
    'daily-cap.write': {
      direction: 'destination_owner_to_provider',
      schema: { type: 'object', required: {
        profile: { const: 'atum.model-choice/1.3' }, requestId: { ref: 'agentPrincipal' },
        expectedRevision: { type: 'integer', min: 0, max: 9_007_199_254_740_991 },
        dailyProtons: { type: 'integer', min: 0, max: 9_007_199_254_740_991 }
      } }
    },
    'destination.snapshot': {
      direction: 'destination_provider_to_owner',
      schema: { type: 'object', required: {
        profile: { const: 'atum.model-choice/1.3' }, agentPrincipal: { ref: 'agentPrincipal' },
        revision: { type: 'integer', min: 0, max: 9_007_199_254_740_991 },
        policyDigest: { ref: 'sha256' }, recommended: { ref: 'recommended_choice' },
        choices: { type: 'array', items: { ref: 'destination_choice' }, min: 0, max: 65, unique: true },
        dailyCap: { ref: 'daily_cap' }, spend: { ref: 'daily_spend' }
      } }
    }
  }
  contract.routes = {
    ...contract.routes,
    'GET /api/matrix/v1/agents/{agentId}/model-destinations': {
      response: 'destination.snapshot', auth: 'owner', status: 'contract_first'
    },
    'PUT /api/matrix/v1/agents/{agentId}/model-destinations': {
      request: 'destination.choice.write', response: 'destination.snapshot', auth: 'owner', status: 'contract_first'
    },
    'PUT /api/matrix/v1/agents/{agentId}/model-daily-cap': {
      request: 'daily-cap.write', response: 'destination.snapshot', auth: 'owner', status: 'contract_first'
    }
  }
  contract.invariants = [
    ...(contract.invariants ?? []),
    {
      id: 'exhausted-spend-reaches-cap', message: 'destination.snapshot',
      when: { path: 'spend.state', equals: 'exhausted' },
      op: 'le', left: 'dailyCap.dailyProtons', right: ['spend.usedProtons'], required: true
    }
  ]
  contract.state_machines = {
    ...(contract.state_machines ?? {}),
    daily_cap: {
      states: ['available', 'warned', 'exhausted'], initial: ['available'], terminal: [],
      transitions: [
        ['available', 'available', 'day_reset'],
        ['available', 'warned', 'cross_80_percent'],
        ['available', 'exhausted', 'call_finishes_past_100_percent'],
        ['warned', 'exhausted', 'call_finishes_past_100_percent'],
        ['warned', 'available', 'day_reset'],
        ['exhausted', 'available', 'day_reset']
      ]
    }
  }

  const add = (name, message, value, expect = 'accept', violation) => {
    const file = `fixtures/${name}`
    files.set(file, Buffer.from(json(value)))
    contract.fixtures.push({ file, message, expect, ...(violation ? { violation } : {}) })
  }
  const machine = (name, value, expect = 'accept', violation) => {
    const file = `fixtures/${name}`
    files.set(file, Buffer.from(json(value)))
    contract.fixtures.push({ file, machine: 'daily_cap', expect, ...(violation ? { violation } : {}) })
  }
  const cloud = { destination: 'cloud', source: 'atum', model: 'nguyet-thuc', effort: 'medium' }
  const macAtum = { destination: 'mac:mini-b', source: 'atum', model: 'nhat-thuc', effort: 'medium' }
  const macPlan = { destination: 'mac:mini-a', source: 'chatgpt_plan', model: 'gpt-6-luna', effort: 'medium' }
  const macKey = { destination: 'mac:book-a', source: 'own_key:openrouter', model: 'openai/gpt-6.1-sol', effort: 'high' }
  add('destination-cloud-atum.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 0,
    policyDigest: sha256(canonical(modelPolicy())), choice: cloud
  })
  add('destination-cloud-chatgpt.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 0,
    policyDigest: sha256(canonical(modelPolicy())),
    choice: { destination: 'cloud', source: 'chatgpt_plan', model: 'gpt-6-luna', effort: 'medium' }
  }, 'reject', 'variant')
  add('destination-cloud-own-key.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 0,
    policyDigest: sha256(canonical(modelPolicy())),
    choice: { destination: 'cloud', source: 'own_key:openrouter', model: 'openai/gpt-6.1-sol', effort: 'medium' }
  }, 'reject', 'variant')
  add('destination-mac-atum.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2,
    policyDigest: sha256(canonical(modelPolicy())), choice: macAtum
  })
  add('destination-mac-atum-max.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2,
    policyDigest: sha256(canonical(modelPolicy())),
    choice: { ...macAtum, effort: 'max' }
  }, 'reject', 'variant')
  add('destination-mac-atum-provider-model.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2,
    policyDigest: sha256(canonical(modelPolicy())),
    choice: { ...macAtum, model: 'openai/gpt-6.1-sol' }
  }, 'reject', 'variant')
  add('destination-mac-chatgpt.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2,
    policyDigest: sha256(canonical(modelPolicy())), choice: macPlan
  })
  add('destination-mac-own-key.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2,
    policyDigest: sha256(canonical(modelPolicy())), choice: macKey
  })
  add('destination-secret.request.json', 'destination.choice.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2,
    policyDigest: sha256(canonical(modelPolicy())), choice: macKey, accessToken: 'synthetic-only'
  }, 'reject', 'forbidden_field')
  add('daily-cap-default.request.json', 'daily-cap.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2, dailyProtons: 200_000
  })
  add('daily-cap-unlimited.request.json', 'daily-cap.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2, dailyProtons: 0
  })
  add('daily-cap-negative.request.json', 'daily-cap.write', {
    profile: 'atum.model-choice/1.3', requestId: REQUEST, expectedRevision: 2, dailyProtons: -1
  }, 'reject', 'bound')
  const destinationSnapshot = {
    profile: 'atum.model-choice/1.3', agentPrincipal: AGENT, revision: 3,
    policyDigest: sha256(canonical(modelPolicy())),
    recommended: { source: 'atum', model: 'nguyet-thuc', effort: 'medium' },
    choices: [cloud, macAtum, macPlan, macKey],
    dailyCap: { dailyProtons: 200_000, timeZone: 'Asia/Ho_Chi_Minh', warningPercent: 80, counts: 'atum_billed_only' },
    spend: { day: '2026-10-18', usedProtons: 42_000, state: 'normal', notice: 'none' }
  }
  add('destination.snapshot.json', 'destination.snapshot', destinationSnapshot)
  add('destination-warning.snapshot.json', 'destination.snapshot', {
    ...destinationSnapshot,
    spend: { day: '2026-10-18', usedProtons: 160_000, state: 'warning', notice: 'eighty_percent' }
  })
  add('destination-exhausted.snapshot.json', 'destination.snapshot', {
    ...destinationSnapshot,
    spend: { day: '2026-10-18', usedProtons: 200_000, state: 'exhausted', notice: 'exhausted' }
  })
  add('destination-uncapped.snapshot.json', 'destination.snapshot', {
    ...destinationSnapshot,
    dailyCap: { ...destinationSnapshot.dailyCap, dailyProtons: 0 },
    spend: { day: '2026-10-18', usedProtons: 250_000, state: 'normal', notice: 'none' }
  })
  add('destination-exhausted-below-cap.snapshot.json', 'destination.snapshot', {
    ...destinationSnapshot,
    spend: { day: '2026-10-18', usedProtons: 199_999, state: 'exhausted', notice: 'exhausted' }
  }, 'reject', 'invariant')
  add('destination-spend-mismatch.snapshot.json', 'destination.snapshot', {
    ...destinationSnapshot,
    spend: { day: '2026-10-18', usedProtons: 200_000, state: 'exhausted', notice: 'none' }
  }, 'reject', 'variant')
  add('destination-duplicate.snapshot.json', 'destination.snapshot', {
    ...destinationSnapshot, choices: [cloud, cloud]
  }, 'reject', 'unique')
  machine('daily-cap.sequence.json', { steps: [
    { from: 'available', to: 'available', event: 'day_reset' },
    { from: 'available', to: 'warned', event: 'cross_80_percent' },
    { from: 'warned', to: 'exhausted', event: 'call_finishes_past_100_percent' },
    { from: 'exhausted', to: 'available', event: 'day_reset' }
  ] })
  machine('daily-cap-refuse-extra-turn.sequence.json', { steps: [
    { from: 'available', to: 'exhausted', event: 'call_finishes_past_100_percent' },
    { from: 'exhausted', to: 'exhausted', event: 'start_new_turn' }
  ] }, 'reject', 'transition')

  files.set('README.md', Buffer.from(readme13(base.digest)))
  return finalize(V13_DIR, contract, files)
}

function readme12(basePin, digest) {
  return `# \`atum.model-choice/1.2\`: LU-R1 managed-model policy revision

- **Base:** \`atum.model-choice/1.1\`, pinned \`${basePin}\`.
- **Wire:** unchanged \`atum.model-choice/1.1\`; this is the immutable policy/fixture revision.
- **Policy:** \`2026-10-17.1\`, digest \`${digest}\`.
- **Status:** contract-first only. No gateway route, migration, dispatch alias, Shell flag or production value changes here.

## Line-up

| Alias | Display | Provider | Input / output | Effort | Worst hold |
| --- | --- | --- | ---: | --- | ---: |
| \`nguyet-thuc\` | Nguyệt Thực 1.3 | \`openai/gpt-6-luna\` | 1,000,000 / 16,384 | medium | 10,317,213,000 micro-Protons |
| \`nhat-thuc\` | Nhật Thực 1.1 | \`openai/gpt-6.1-sol\` | 120,000 / 16,384 | medium | 19,626,624,000 micro-Protons |

\`default\` remains the internal unsaved alias for Nguyệt Thực. Thái Cực has no server alias or catalogue row and stays a disabled client-only row. The other curated aliases leave this policy; their gateway routes are not changed by this pack. When the policy is activated, an existing saved choice for a retired alias is atomically rewritten to the server recommendation at a higher revision and accompanied by a visible policy-change notice. It is never returned as an invalid snapshot or silently kept on its old provider route.

The public OpenRouter models response was captured once on 2026-10-18 and hashed as \`${CATALOG_SHA256}\`. The selected evidence records the canonical slugs, 1,050,000 / 128,000 provider bounds, file/image/text input, tools, and supported effort vocabularies. Luna keeps its conservative above-272k price pin. Sol uses 2.00 / 10.00 below 272,000 prompt tokens; the 120,000 grant cap cannot reach the higher tier. Its 19,626.624-Proton maximum hold uses 98.13% of the unchanged 20,000-Proton turn ceiling, so any later price or budget change must re-derive the hold rather than copy it.

Every existing 1.1 route, server-derived identity rule, replay/CAS fence, secret prohibition and provider profile remains. LA4 implements and deploys the gateway/policy migration later, with the owner's explicit production go.
`
}

function readme13(basePin) {
  return `# \`atum.model-choice/1.3\`: destination/source choice and daily cap

- **Base:** \`atum.model-choice/1.2\`, pinned \`${basePin}\`; every 1.2 fixture is carried byte for byte.
- **Scope:** contract-first records only. Desktop, phone, Shell, admission and gateway consumers land separately.

## Destination choice

The server stores one choice per agent and destination. A destination is \`cloud\` or \`mac:<device-service-id>\`. Cloud accepts only \`source: atum\`; ChatGPT-plan and own-key sources are local to a Mac and no credential crosses this contract. The owner and agent are derived from authentication and route binding. The same revision-fenced server record is read and written by desktop and phone, so startup never overwrites another device's choice.

Sources are \`atum\`, \`chatgpt_plan\`, or \`own_key:<provider>\`. Secrets stay in the Mac's existing custody. If a choice is absent or unavailable, the consumer uses the server recommendation and says so; it never silently changes the billing source.

The normative rule is one choice per destination, even when two entries differ in source or model. The generic pack check's \`unique\` keyword catches only byte-identical entries; protocol consumers must also enforce uniqueness by the \`destination\` field, as the TypeScript mirror and reject fixture do.

## Daily cap

The default is 200,000 Protons per agent per day; 0 means uncapped and always reports \`normal\`. Only Atum-billed spend counts. The day resets at 00:00 \`Asia/Ho_Chi_Minh\`. For a non-zero cap, spend below 80% is \`normal\`, spend from 80% through below 100% is \`warning\`, and spend at or above 100% is \`exhausted\` after the in-flight call finishes. The agent posts one quiet notice at 80%; on exhaustion the turn ends gracefully with what it has, later turns refuse plainly, and routines skip with a recorded reason. None of these states is \`couldnt_confirm\`.

The \`daily_cap\` state machine records the one-time warning, exhaustion after a call, and reset. Execution refusal reasons belong to the later \`cloud-execution/1.10\` contract.
`
}

function finalize(dir, contract, sourceFiles) {
  const files = new Map()
  for (const [name, body] of sourceFiles) {
    if (name === 'PINNED-SHA256') continue
    files.set(name, Buffer.isBuffer(body) ? body : Buffer.from(body))
  }
  const names = [...files.keys()].filter(name => name !== 'contract.json')
  names.push('contract.json')
  names.sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))
  contract.pack_files = names
  files.set('contract.json', Buffer.from(json(contract)))
  const digest = packDigest(files, names)
  files.set('PINNED-SHA256', Buffer.from(`${digest}\n`))
  return { dir, contract, files, digest }
}

function listFiles(dir, base = dir) {
  if (!existsSync(dir)) return []
  const out = []
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name)
    if (entry.isDirectory()) out.push(...listFiles(full, base))
    else out.push(full.slice(base.length + 1))
  }
  return out
}

function materialize(pack) {
  const target = join(repo, pack.dir)
  if (check) {
    let failed = false
    for (const [name, body] of pack.files) {
      const file = join(target, name)
      if (!existsSync(file) || !readFileSync(file).equals(body)) {
        console.error(`DRIFT ${pack.dir}/${name}`)
        failed = true
      }
    }
    for (const name of listFiles(target)) {
      if (!pack.files.has(name)) {
        console.error(`EXTRA ${pack.dir}/${name}`)
        failed = true
      }
    }
    if (failed) process.exitCode = 1
    else console.log(`OK ${pack.dir} files=${pack.files.size} sha256=${pack.digest}`)
    return
  }
  if (existsSync(target)) rmSync(target, { recursive: true })
  for (const [name, body] of pack.files) {
    const file = join(target, name)
    mkdirSync(dirname(file), { recursive: true })
    writeFileSync(file, body)
  }
  console.log(`WROTE ${pack.dir} files=${pack.files.size} sha256=${pack.digest}`)
}

const base = diskPack(BASE_DIR)
const v12 = build12(base)
const v13 = build13(v12)
materialize(v12)
materialize(v13)

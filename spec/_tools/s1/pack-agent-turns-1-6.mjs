import { readFileSync } from 'node:fs'
import { bool, constant, enumOf, int, obj, ref, str } from './lib.mjs'
import { buildAgentTurns15 } from './pack-agent-turns-1-5.mjs'

const BASE_DIR = 'spec/agent-turns/v1.5'
export function buildAgentTurns16({ base }) {
  const previous = buildAgentTurns15({ base })
  const contract = structuredClone(previous.contract)
  contract.version = '1.6'
  contract.base = { contract: 'atum.agent-turns/1.5', path: BASE_DIR, sha256: base(BASE_DIR).digest,
    rule: 'Add company presentation only; all personal schemas and fixtures remain unchanged.' }
  contract.row = 'Owner 2026-11-11: company chats show progress and real interim narration (D1a/D1b contract only)'
  const identity = {
    companyId: ref('uuid'), agentPrincipal: ref('uuid'),
    audience: { anyOf: [obj({ kind: constant('channel'), channelId: ref('uuid') }),
      obj({ kind: constant('private'), memberPrincipal: ref('uuid'), membershipIncarnation: ref('uuid') })] },
    roomId: str(2, 1024, '![!-~]+'), threadRootEventId: ref('event_id'), taskId: ref('uuid'), invocationId: ref('uuid')
  }
  const common = { profile: constant('atum.agent-turns/1.6'), scope: constant('company'), ...identity, revision: int(0, 48) }
  contract.types.company_identity = obj(identity)
  contract.types.company_message_marker = obj(common)
  contract.types.company_progress_marker = obj({ ...common, phase: ref('progress_phase'),
    kind: enumOf(['todo', 'heartbeat', 'device', 'touch_id', 'settled']) }, { device: str(1, 80), heartbeat: bool })
  contract.types.company_thread = obj({ rel_type: constant('m.thread'), event_id: ref('event_id'),
    is_falling_back: constant(false), 'm.in_reply_to': obj({ event_id: ref('event_id') }) })
  const progress = { msgtype: constant('m.notice'), body: str(1, 1000), 'io.atum.progress': ref('company_progress_marker') }
  const interim = { msgtype: constant('m.text'), body: str(1, 1000), 'io.atum.interim': constant(true), 'io.atum.company': ref('company_message_marker') }
  const optional = { 'io.atum.presentation': ref('presentation_descriptor') }
  contract.types.company_progress = obj({ ...progress, 'm.relates_to': ref('company_thread') }, optional)
  contract.types.company_interim = obj({ ...interim, 'm.relates_to': ref('company_thread') })
  contract.directions.company_presentation_to_room = { description: 'Admitted public identity only. Recheck authority on every send/edit/redact; exact m.thread root, never room timeline fallback.' }
  const fixtures = { ...previous.fixtures }
  const add = (name, message, value, expect = 'accept', violation) => {
    fixtures[`fixtures/company-${name}.json`] = { message, value, expect, ...(violation ? { violation } : {}) }
  }
  for (const [kind, fields, marker, optionalFields] of [
    ['progress', progress, 'io.atum.progress', optional], ['interim', interim, 'io.atum.company', undefined]
  ]) {
    const message = `company.${kind}`
    const edit = `${message}_edit`
    contract.messages[message] = { direction: 'company_presentation_to_room', schema: ref(`company_${kind}`) }
    contract.messages[edit] = { direction: 'company_presentation_to_room', schema: obj({ ...fields, body: str(1, 1002),
      'm.new_content': ref(`company_${kind}`), 'm.relates_to': ref('replace_relation') }, optionalFields) }
    contract.invariants.push(
      { id: `company_${kind}_root`, message, op: 'same', left: [marker, 'threadRootEventId'], right: ['m.relates_to', 'event_id'], required: true },
      { id: `company_${kind}_edit_root`, message: edit, op: 'same', left: ['m.new_content', marker, 'threadRootEventId'], right: ['m.new_content', 'm.relates_to', 'event_id'], required: true },
      { id: `company_${kind}_edit_marker`, message: edit, op: 'same', left: [marker], right: ['m.new_content', marker], required: true })
  }
  const states = ['recheck', 'send_allowed', 'edit_allowed', 'terminal', 'redact_allowed', 'cleaned']
  const transitions = [
    ['recheck', 'send_allowed', 'send_authority_current'], ['recheck', 'edit_allowed', 'edit_authority_current'],
    ['send_allowed', 'recheck', 'send'], ['edit_allowed', 'recheck', 'edit'],
    ['terminal', 'redact_allowed', 'cleanup_authority_current'], ['redact_allowed', 'cleaned', 'redact'],
    ['recheck', 'recheck', 'authority_denied'], ['terminal', 'terminal', 'authority_denied'],
    ['redact_allowed', 'terminal', 'redact_failed']
  ]
  for (const state of ['recheck', 'send_allowed', 'edit_allowed', 'terminal', 'redact_allowed']) transitions.push([state, 'terminal', 'terminal'])
  for (const state of ['send_allowed', 'edit_allowed']) transitions.push([state, 'recheck', 'authority_invalidated'])
  transitions.push(['redact_allowed', 'terminal', 'authority_invalidated'])
  contract.state_machines.company_publication = { states, initial: ['recheck', 'terminal'], terminal: ['cleaned'],
    events: [...new Set(transitions.map(t => t[2]))], transitions }
  const sequence = (name, steps, expect = 'accept') => {
    fixtures[`fixtures/company-lifecycle-${name}.json`] = { machine: 'company_publication', value: {
      steps: steps.map(([from, to, event]) => ({ from, to, event })) }, expect,
      ...(expect === 'reject' ? { violation: 'transition' } : {}) }
  }
  sequence('send-edit-stop-cleanup', [['recheck', 'send_allowed', 'send_authority_current'],
    ['send_allowed', 'recheck', 'send'], ['recheck', 'edit_allowed', 'edit_authority_current'],
    ['edit_allowed', 'recheck', 'edit'], ['recheck', 'terminal', 'terminal'],
    ['terminal', 'terminal', 'authority_denied'], ['terminal', 'redact_allowed', 'cleanup_authority_current'],
    ['redact_allowed', 'terminal', 'redact_failed'], ['terminal', 'redact_allowed', 'cleanup_authority_current'],
    ['redact_allowed', 'cleaned', 'redact']])
  sequence('send-without-recheck', [['recheck', 'recheck', 'send']], 'reject')
  sequence('edit-without-recheck', [['recheck', 'recheck', 'edit']], 'reject')
  sequence('cleanup-without-recheck', [['terminal', 'cleaned', 'redact']], 'reject')
  sequence('late-edit', [['terminal', 'edit_allowed', 'edit_authority_current']], 'reject')
  sequence('stale-authority', [['recheck', 'send_allowed', 'send_authority_current'],
    ['send_allowed', 'recheck', 'authority_invalidated'], ['recheck', 'recheck', 'send']], 'reject')
  const id = n => `00000000-0000-4000-8000-a${String(n).padStart(11, '0')}`
  const admitted = { companyId: id(1), agentPrincipal: id(2), audience: { kind: 'channel', channelId: id(3) },
    roomId: '!company:example.test', threadRootEventId: '$root', taskId: id(4), invocationId: id(5) }
  for (const audience of ['channel', 'private']) {
    const identityValue = { ...admitted, ...(audience === 'private' ? { audience: { kind: 'private', memberPrincipal: id(6), membershipIncarnation: id(7) } } : {}) }
    for (const kind of ['progress', 'interim']) {
      const key = kind === 'progress' ? 'io.atum.progress' : 'io.atum.company'
      const marker = { profile: 'atum.agent-turns/1.6', scope: 'company', ...identityValue, revision: 0,
        ...(kind === 'progress' ? { phase: 'working', kind: 'todo' } : {}) }
      const value = { msgtype: kind === 'progress' ? 'm.notice' : 'm.text', body: 'Checking the next step.',
        [key]: marker, ...(kind === 'interim' ? { 'io.atum.interim': true } : {}),
        'm.relates_to': { rel_type: 'm.thread', event_id: '$root', is_falling_back: false, 'm.in_reply_to': { event_id: '$trigger' } } }
      const message = `company.${kind}`
      const prefix = `${audience}-${kind}`
      add(prefix, message, value)
      const changed = structuredClone(value); changed[key].revision = 1
      const edit = { ...changed, body: '* Checking the next step.', 'm.new_content': structuredClone(changed), 'm.relates_to': { rel_type: 'm.replace', event_id: '$original' } }
      add(`${prefix}-edit`, `${message}_edit`, edit)
      const mutate = (suffix, fn, violation = 'unknown_field') => { const v = structuredClone(value); fn(v); add(`${prefix}-${suffix}`, message, v, 'reject', violation) }
      mutate('wrong-root', v => { v['m.relates_to'].event_id = '$other' }, 'invariant')
      mutate('missing-thread', v => { delete v['m.relates_to'] }, 'missing')
      mutate('timeline-fallback', v => { v['m.relates_to'].is_falling_back = true }, 'const')
      mutate('personal', v => { v[key].profile = 'atum.agent-turns/1.3'; v[key].scope = 'owner_private' }, 'const')
      mutate('mixed-audience', v => { v[key].audience[audience === 'channel' ? 'memberPrincipal' : 'channelId'] = id(9) }, 'variant')
      mutate('missing-task', v => { delete v[key].taskId }, 'missing')
      for (const field of ['leaseToken', 'modelToken', 'homeId', 'grant', 'toolArguments', 'toolResult', 'reasoning']) {
        mutate(`leak-${field}`, v => { v[field] = 'not-public' })
        mutate(`marker-leak-${field}`, v => { v[key][field] = 'not-public' })
      }
      const badEdit = structuredClone(edit); badEdit[key].taskId = id(9)
      add(`${prefix}-edit-identity`, `${message}_edit`, badEdit, 'reject', 'invariant')
      const badRoot = structuredClone(edit); badRoot['m.new_content']['m.relates_to'].event_id = '$other'
      add(`${prefix}-edit-root`, `${message}_edit`, badRoot, 'reject', 'invariant')
    }
  }
  return { dir: 'spec/agent-turns/v1.6', carriesBase: BASE_DIR, contract, fixtures,
    readme: readFileSync(new URL('../../agent-turns/readme-1.6.md', import.meta.url), 'utf8').replace('{{BASE_PIN}}', contract.base.sha256) }
}

import { readFileSync } from 'node:fs'
import { constant, enumOf, int, obj, ref, str } from './lib.mjs'
import { buildAgentTurns16 } from './pack-agent-turns-1-6.mjs'

// Agent turns 1.7: the served marker (which Mac answered). Additive over 1.6; every personal and company schema and fixture stays byte for byte.
const BASE_DIR = 'spec/agent-turns/v1.6'
export function buildAgentTurns17({ base }) {
  const previous = buildAgentTurns16({ base })
  const contract = structuredClone(previous.contract)
  contract.version = '1.7'
  contract.base = { contract: 'atum.agent-turns/1.6', path: BASE_DIR, sha256: base(BASE_DIR).digest,
    rule: 'Add the personal served marker only; all earlier schemas and fixtures remain unchanged.' }
  contract.row = 'Owner 2026-12-03: the agent icon shows the Mac that served the turn (io.atum.served, personal scope)'
  contract.types.served_marker_mac = obj({ version: constant(1), place: constant('mac'), deviceServiceId: ref('uuid') })
  contract.types.served_marker_cloud = obj({ version: constant(1), place: constant('cloud') })
  contract.types.served_marker = { anyOf: [ref('served_marker_mac'), ref('served_marker_cloud')] }
  const optionalPresentation = { 'io.atum.presentation': ref('presentation_descriptor') }
  contract.messages['served.answer'] = { direction: 'answer_to_room', schema: { type: 'object', additional: true,
    required: { msgtype: constant('m.text'), body: str(1, 65536), 'm.relates_to': ref('reply_relation'), 'io.atum.served': ref('served_marker') } } }
  contract.messages['served.fallback_notice'] = { direction: 'result_status_to_room', schema: { type: 'object', additional: true,
    required: { msgtype: constant('m.notice'), body: str(1, 1000), 'io.atum.served': ref('served_marker_cloud') },
    optional: { 'm.relates_to': ref('reply_relation'), 'io.atum.result': ref('result_status_marker'), 'io.atum.result_details': ref('result_details') } } }
  contract.messages['served.progress_notice'] = { direction: 'progress_to_owner_room', schema: { type: 'object', additional: true,
    required: { msgtype: constant('m.notice'), body: str(1, 1000), 'm.relates_to': ref('reply_relation'), 'io.atum.progress': ref('progress_marker') },
    optional: { ...optionalPresentation, 'io.atum.served': ref('served_marker') } } }
  const fixtures = { ...previous.fixtures }
  const add = (name, message, value, expect = 'accept', violation) => {
    fixtures[`fixtures/served-${name}.json`] = { message, value, expect, ...(violation ? { violation } : {}) }
  }
  const mac = { version: 1, place: 'mac', deviceServiceId: '00000000-0000-4000-8000-0000000000d1' }
  const cloud = { version: 1, place: 'cloud' }
  const reply = { 'm.in_reply_to': { event_id: '$owner-question' } }
  const answer = served => ({ msgtype: 'm.text', body: 'The report is ready.', 'm.relates_to': reply, 'io.atum.served': served })
  const fallback = served => ({ msgtype: 'm.notice', body: 'MacBook Pro is asleep, so I answered from the cloud.', 'm.relates_to': reply,
    'io.atum.result': { status: 'couldnt_verify_mac' }, 'io.atum.served': served })
  const progress = served => ({ msgtype: 'm.notice', body: 'Working on it.', 'm.relates_to': reply,
    'io.atum.progress': { profile: 'atum.agent-turns/1.3', scope: 'owner_private', phase: 'working', kind: 'interim', revision: 0 }, 'io.atum.served': served })
  add('answer-mac', 'served.answer', answer(mac))
  add('answer-cloud', 'served.answer', answer(cloud))
  add('fallback-notice-cloud', 'served.fallback_notice', fallback(cloud))
  add('progress-mac', 'served.progress_notice', progress(mac))
  add('progress-without-marker', 'served.progress_notice', (({ 'io.atum.served': _, ...rest }) => rest)(progress(mac)))
  add('answer-missing-marker', 'served.answer', (({ 'io.atum.served': _, ...rest }) => rest)(answer(mac)), 'reject', 'missing')
  add('answer-mac-without-device', 'served.answer', answer({ version: 1, place: 'mac' }), 'reject', 'variant')
  add('answer-cloud-with-device', 'served.answer', answer({ ...cloud, deviceServiceId: mac.deviceServiceId }), 'reject', 'variant')
  add('answer-device-name', 'served.answer', answer({ ...mac, deviceName: 'MacBook Pro' }), 'reject', 'variant')
  add('answer-bad-device-id', 'served.answer', answer({ ...mac, deviceServiceId: 'macbook-pro' }), 'reject', 'variant')
  add('answer-version-2', 'served.answer', answer({ ...mac, version: 2 }), 'reject', 'variant')
  add('answer-unknown-place', 'served.answer', answer({ version: 1, place: 'phone' }), 'reject', 'variant')
  add('fallback-notice-mac', 'served.fallback_notice', fallback(mac), 'reject', 'const')
  add('progress-credential', 'served.progress_notice', progress({ ...mac, credential: 'x' }), 'reject', 'variant')
  return { dir: 'spec/agent-turns/v1.7', carriesBase: BASE_DIR, contract, fixtures,
    readme: readFileSync(new URL('../../agent-turns/readme-1.7.md', import.meta.url), 'utf8').replace('{{BASE_PIN}}', contract.base.sha256) }
}

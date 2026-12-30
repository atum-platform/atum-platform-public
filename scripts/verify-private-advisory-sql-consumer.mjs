#!/usr/bin/env node
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { resolve } from 'node:path'

import { parseTurnAdvisoryRequest } from '@atum/protocol'

const root = resolve(import.meta.dirname, '..')
const migrationPath = resolve(root, 'supabase/migrations/0096_private_advisory_conversations.sql')
const sourceTestPath = resolve(root, 'supabase/tests/0096_private_advisory_conversations.test.sql')
const fixturePath = resolve(root, 'spec/private-advisory/v1/sql-0096-capture.json')
const databaseUrl =
  process.env.CI_DATABASE_URL ??
  process.env.ATUM_PRIVATE_ADVISORY_SQL_DATABASE_URL ??
  'postgresql://postgres:postgres@127.0.0.1:55322/postgres'

function digest(path) {
  return createHash('sha256').update(readFileSync(path)).digest('hex')
}

function captureSql(source) {
  const anchor = "select is(atum.desktop_private_advisory_owner_context(pg_temp.pa_user(1),pg_temp.pa_room(),'94000000-0000-4000-8000-000000000012'),null::jsonb,\n  'owner context refuses an assistant not retained in the active advisory roster');\n"
  if (source.split(anchor).length !== 2) throw new Error('private_advisory_capture_anchor_missing')

  const initial = `${anchor}create temporary table pa_sql_capture_initial as select
  atum.preflight_private_advisory_turn_job((select id from pa_second),(select lease_token from pa_second)) as preflight,
  atum.desktop_private_advisory_owner_context(pg_temp.pa_user(1),pg_temp.pa_room(),'94000000-0000-4000-8000-000000000011') as owner_context;
`
  const specialistAnchor = "create temporary table pa_moon_job as select * from atum.claim_private_advisory_specialist_jobs(1,30,pg_temp.pa_user(1),(select (result->>'conversation_id')::uuid from pa_moon));\n"
  const specialist = `${specialistAnchor}create temporary table pa_sql_capture_specialist as select
  atum.preflight_private_advisory_turn_job((select id from pa_moon_job),(select lease_token from pa_moon_job)) as preflight;
`
  const outputAnchor = "select is(pg_temp.pa_provider_context()->'watermark',jsonb_build_object('sequence',2,'message_id','94000000-0000-4000-8000-000000000067'),\n  'provider refresh watermark strictly identifies the final bounded message');\n"
  const output = `${outputAnchor}\\echo __ATUM_ADVISORY_CAPTURE_BEGIN__
select jsonb_build_object(
  'preflight',(select preflight from pa_sql_capture_initial),
  'owner_context',(select owner_context from pa_sql_capture_initial),
  'specialist_preflight',(select preflight from pa_sql_capture_specialist),
  'specialist_context',pg_temp.pa_provider_context()
)::text;
\\echo __ATUM_ADVISORY_CAPTURE_END__
`
  if (source.split(specialistAnchor).length !== 2 || source.split(outputAnchor).length !== 2) {
    throw new Error('private_advisory_capture_specialist_anchor_missing')
  }
  return source.replace(anchor, initial).replace(specialistAnchor, specialist).replace(outputAnchor, output)
}

function capture() {
  const result = spawnSync('psql', [databaseUrl, '-v', 'ON_ERROR_STOP=1', '-A', '-t'], {
    input: captureSql(readFileSync(sourceTestPath, 'utf8')),
    encoding: 'utf8'
  })
  if (result.status !== 0) throw new Error(`private_advisory_sql_capture_failed:${result.stderr.trim()}`)
  if (/^not ok /m.test(result.stdout)) throw new Error('private_advisory_sql_capture_source_test_failed')
  const match = result.stdout.match(/__ATUM_ADVISORY_CAPTURE_BEGIN__\s*(\{.*\})\s*__ATUM_ADVISORY_CAPTURE_END__/s)
  if (!match) throw new Error('private_advisory_sql_capture_missing')
  const raw = JSON.parse(match[1])
  if (!raw.preflight || !raw.owner_context) throw new Error('private_advisory_sql_capture_empty')

  return raw
}

function canonicalizeCapture(raw) {
  const assistant = raw.preflight
  const specialist = raw.specialist_preflight
  if (
    assistant.turn_id !== assistant.job_id ||
    assistant.request?.message_id !== assistant.source_message_id ||
    assistant.context?.conversation_id !== assistant.conversation_id ||
    raw.owner_context?.conversation_id !== assistant.conversation_id ||
    specialist.turn_id !== specialist.job_id ||
    specialist.context?.conversation_id !== specialist.conversation_id ||
    raw.specialist_context?.conversation_id !== specialist.conversation_id
  ) throw new Error('private_advisory_sql_capture_identity_mismatch')

  const canonicalIds = new Map([
    [assistant.conversation_id, '94000000-0000-4000-8000-000000000101'],
    [assistant.source_message_id, '94000000-0000-4000-8000-000000000102'],
    [assistant.round?.id, '94000000-0000-4000-8000-000000000103'],
    [assistant.job_id, '94000000-0000-4000-8000-000000000104'],
    [specialist.conversation_id, '94000000-0000-4000-8000-000000000105'],
    [specialist.round?.id, '94000000-0000-4000-8000-000000000106'],
    [specialist.job_id, '94000000-0000-4000-8000-000000000107']
  ])
  if (canonicalIds.has(undefined) || canonicalIds.size !== 7) {
    throw new Error('private_advisory_sql_capture_identity_missing')
  }
  return JSON.parse(JSON.stringify(raw, (_key, value) =>
    typeof value === 'string' && canonicalIds.has(value) ? canonicalIds.get(value) : value
  ))
}

function parseProtocol(raw) {
  const assistant = raw.preflight
  const assistantContext = assistant.context
  const assistantTarget = assistant.target
  const specialist = raw.specialist_preflight
  const specialistContext = raw.specialist_context
  const specialistTarget = specialist.target
  const assistantRequest = parseTurnAdvisoryRequest({
    // Dispatch supplies this fixed envelope around the actual SQL projection.
    profile: 'atum.turn-advisory/1', turn_id: assistant.turn_id, conversation_id: assistant.conversation_id,
    subject: { installation_id: '94000000-0000-4000-8000-000000000063', subject_id: 'ps_AdvisorySubject0001', locale: 'en', display_name: 'PA Owner', link_epoch: 1 },
    request: assistant.request, round: assistant.round,
    context: { channel: 'atum', client: 'desktop', mode: 'private_advisory', audience_revision: assistant.audience_revision,
      advisor: assistantContext.advisor, context_revision: assistantContext.context_revision, invalidations: assistantContext.invalidations,
      messages: assistantContext.messages, watermark: assistantContext.watermark, capabilities: { version: 1, enabled: [] } }
  })
  const specialistRequest = parseTurnAdvisoryRequest({
    profile: 'atum.turn-advisory/1', turn_id: specialist.turn_id, conversation_id: specialist.conversation_id,
    subject: specialist.subject, request: specialist.request, round: specialist.round,
    context: { channel: 'atum', client: 'desktop', mode: 'private_advisory', audience_revision: specialist.audience_revision,
      advisor: specialistContext.advisor, context_revision: specialistContext.context_revision, invalidations: specialistContext.invalidations,
      messages: specialistContext.messages, watermark: specialistContext.watermark, capabilities: { version: 1, enabled: [] } }
  })
  const boundedReply = specialistRequest.context.messages.find(message => message.speaker.kind === 'specialist')
  if (
    assistantRequest.context.advisor.kind !== 'assistant' || assistantRequest.context.advisor.id !== assistantTarget.id ||
    raw.owner_context.advisor?.kind !== 'assistant' || raw.owner_context.advisor?.id !== assistantTarget.id ||
    raw.owner_context.conversation_id !== assistant.conversation_id ||
    specialistRequest.context.advisor.kind !== 'specialist' || specialistRequest.context.advisor.id !== specialistTarget.id ||
    !boundedReply || Array.from(boundedReply.text).length !== 20_000 || !boundedReply.text.endsWith('\n[truncated]')
  ) throw new Error('private_advisory_sql_capture_projection_mismatch')
}

if (!existsSync(migrationPath) || !existsSync(sourceTestPath)) {
  throw new Error('private_advisory_sql_sources_unavailable')
}

const raw = canonicalizeCapture(capture())
parseProtocol(raw)
const provenance = {
  capture_contract: 'atum.private-advisory-sql-consumer/1',
  database: 'local disposable transaction; copied pgTAP source rolls back',
  volatile_identifiers: 'canonicalized after relational identity checks',
  migration: 'supabase/migrations/0096_private_advisory_conversations.sql',
  migration_sha256: digest(migrationPath),
  source_test: 'supabase/tests/0096_private_advisory_conversations.test.sql',
  source_test_sha256: digest(sourceTestPath),
  capture_point: 'owned second preflight before round mutation plus linked specialist preflight/provider context before unlink'
}

if (process.argv.includes('--write')) {
  writeFileSync(fixturePath, `${JSON.stringify({ fixture_version: 1, provenance, ...raw }, null, 2)}\n`)
  process.stdout.write(`wrote ${fixturePath}\n`)
} else {
  const fixture = JSON.parse(readFileSync(fixturePath, 'utf8'))
  if (
    fixture.provenance?.migration_sha256 !== provenance.migration_sha256 ||
    fixture.provenance?.source_test_sha256 !== provenance.source_test_sha256
  ) {
    throw new Error('private_advisory_sql_fixture_digest_stale: rerun with --write')
  }
  process.stdout.write('PRIVATE_ADVISORY_SQL_CONSUMER_OK source=current protocol=parsed\n')
}

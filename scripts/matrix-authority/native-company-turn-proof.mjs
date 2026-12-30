// Disposable integration dependencies for the real Shell handler. Dendrite
// supplies transport and current membership. Synapse historical proof facts
// are synthetic, as in the 0525 pgTAP fixture.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { companyHostRoute } from '../../apps/shell/src/lib/company-host.ts'

const sqlText = value => "'" + String(value).replaceAll("'", "''") + "'"
const json = value => sqlText(JSON.stringify(value)) + '::jsonb'
const seed = new URL('../../supabase/tests/fixtures/0467_company_host.seed.sql', import.meta.url)

export async function nativeCompanyPlatform(matrix) {
  const port = process.env.TEAMSPACE_NATIVE_PG_PORT
  assert.match(port, /^[0-9]+$/)
  const psql = process.env.TEAMSPACE_NATIVE_PSQL
  const query = sql => execFileSync(psql, ['-Xqat', '-h', '127.0.0.1', '-p', port, '-U', 'postgres', '-d', 'postgres',
    '-v', 'ON_ERROR_STOP=1'], { input: sql, encoding: 'utf8' }).trim().split('\n').at(-1)
  assert.match(query('show data_directory;'), /atum-generic-pgtap\.[^/]+\/data$/)
  const secret = 'd0-host-secret'
  const digest = createHash('sha256').update(secret).digest('hex')
  const data = JSON.parse(query(
    readFileSync(seed, 'utf8')
      .replaceAll("'@d0member:company-host.invalid'", sqlText(matrix.member))
      .replaceAll("'@d0cos:company-host.invalid'", sqlText(matrix.cos))
      .replace("'!d0-'||replace(room.channel::text,'-','')||':company-host.invalid'",
        "case when room.channel=current_setting('d0.channel')::uuid then " + sqlText(matrix.room) +
        " else '!d0-'||replace(room.channel::text,'-','')||':company-host.invalid' end") + `
    select ledger._topup(company,100,'fixture native turn','0527-assembled',
      atum_private.company_ledger_accounts(company))
    from atum_private.company_channels where id=current_setting('d0.channel')::uuid;
    insert into atum_private.s2_company_turn_tariffs values(current_setting('d0.agent')::uuid,
      ${sqlText(matrix.room)},0);
    insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
    values(repeat('c',64),current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,
      'company',current_setting('d0.company')::uuid,'{"settled":0,"raw_highwater":"0"}');
    select jsonb_build_object('binding',current_setting('d0.binding')::jsonb,
      'channel',c.id,'member',a.member,'admissionGeneration',a.generation,
      'channelGeneration',c.generation,'memberRef',atum_private.company_member_ref(c.company,a.member),
      'start',atum.host_bridge_start(r.computer,r.incarnation,${sqlText(digest)},r.owner,r.agent,
        'company',r.generation,${sqlText(randomUUID())}))
    from atum_private.company_channels c
    join atum_private.company_channel_admissions a on a.company=c.company and a.channel=c.id
    join atum_private.agent_runtime r on r.agent=current_setting('d0.agent')::uuid
    where c.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.member')::uuid;`))
  assert.equal(data.start.binding.audience, 'company')
  const { binding } = data
  const source = { room: matrix.room, event: matrix.event, channelId: data.channel, memberPrincipal: data.member,
    admissionGeneration: data.admissionGeneration, channelGeneration: data.channelGeneration,
    threadRootEventId: matrix.threadRootEventId }
  const deps = {
    enrollments: async () => [{ computer: binding.computer, incarnation: binding.incarnation,
      owners: [binding.owner], digest }],
    async rpc(name, args) {
      const credential = sqlText(args.p_credential)
      const command = {
        company_host_binding: () => credential,
        company_host_execute: () => [credential, json(args.p_request), json(args.p_verified)].join(','),
        s2_company_turn: () => [credential, sqlText(args.p_room), sqlText(args.p_event),
          json(args.p_source), sqlText(args.p_phase)].join(','),
      }[name]
      assert.ok(command)
      return JSON.parse(query(`select atum.${name}(${command()});`))
    },
    async verifySource(input) {
      assert.equal(input.room, source.room)
      assert.equal(input.event, source.event)
      return { ...source, originServerTs: await matrix.sourceTimestamp() }
    },
    async verifyEvidence(input) {
      const { originServerTs } = await this.verifySource(input.source)
      return { ...Object.fromEntries(['channelId', 'memberPrincipal', 'admissionGeneration',
        'channelGeneration', 'threadRootEventId'].map(k => [k, source[k]])),
        acceptanceKind: 'explicit_self', agentPrincipal: binding.agent, authorityGeneration: binding.authorityGeneration,
        companyId: binding.companyId, eventId: source.event, at: new Date(originServerTs).toISOString(),
        factsStreamPosition: 1, observedStreamPosition: 1, memberRef: data.memberRef,
        revisionEventId: null, scopeDigest: 'd'.repeat(64) }
    },
  }
  return { binding, secret, credential: data.start.credential, handler: mode => companyHostRoute(deps, mode),
    check(cardId) {
      const evidence = JSON.parse(query(`select jsonb_build_object(
        'charges',(select count(*) from ledger.operations o
          join atum_private.s2_company_turn_receipts t on t.hold::text=o.reference
          where t.event=${sqlText(matrix.event)} and o.kind='settle_usage'),
        'settlement',(select t.completed_at from atum_private.s2_company_turn_receipts t
          where t.event=${sqlText(matrix.event)}),
        'sourceAttributed',exists(select 1 from atum_private.company_board_events e
          where e.card=${sqlText(cardId)}::uuid and e.origin='cos' and e.actor=${sqlText(binding.agent)}::uuid
            and e.initiating_human_event->>'eventId'=${sqlText(matrix.event)}),
        'available',ledger._balances(${sqlText(binding.companyId)}::uuid)->>'available',
        'card',atum_private.company_board_card_document(${sqlText(data.member)}::uuid,
          ${sqlText(binding.companyId)}::uuid,${sqlText(cardId)}::uuid));`))
      assert.equal(evidence.charges, 0)
      assert.equal(evidence.sourceAttributed, true)
      assert.ok(evidence.settlement)
      assert.equal(evidence.available, '100')
      assert.equal(evidence.card.status, 'to_do')
      assert.equal(evidence.card.primaryOwner, data.memberRef)
      return evidence
    } }
}

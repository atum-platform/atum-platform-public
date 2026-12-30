// Disposable local/hosted-CI PostgreSQL proof. Executes the real historical app
// identity chain, not a reimplementation of its constraints or triggers.
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { spawn, spawnSync } from 'node:child_process'
import { readFileSync, readdirSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { appConnectionProof } from './app-connection-proof.mjs'
import { appProxyProof } from './app-proxy-proof.mjs'
import { startGroupsPostgres } from '../groups-native-postgres.mjs'
import { proposeManifest } from '../../ops/scripts/handle-allocation-manifest.mjs'

const root = fileURLToPath(new URL('../../', import.meta.url))
const context = process.env.ATUM_MATRIX_PROOF_DOCKER_CONTEXT ?? 'colima-atum-matrix-proof'
const container = process.env.ATUM_MATRIX_PROOF_CONTAINER ?? 'atum-matrix-proof-postgres-1'
// Native mode owns its whole loopback cluster; never accepts a remote DB URL.
const native = process.env.ATUM_MATRIX_PROOF_NATIVE === '1'
  ? await startGroupsPostgres({platform:root,pgBin:process.env.POSTGRES17_BIN,maximum:1}) : null
const pgBin = process.env.POSTGRES17_BIN ?? '/opt/homebrew/opt/postgresql@17/bin'
const user = native ? 'postgres' : process.env.ATUM_MATRIX_PROOF_DB_USER ?? 'mas'
const dockerExec = [...(context ? ['--context',context] : []),'exec','-i',container]
const database = `matrix_app_probe_${randomUUID().replaceAll('-', '')}`
const command = args => native
  ? [`${pgBin}/${args[0]}`,['-h','127.0.0.1','-p',String(native.port),...args.slice(1)]]
  : ['docker',[...dockerExec,...args]]
const run = (args, input) => {
  const [executable,argv] = command(args)
  const result = spawnSync(executable, argv, {
    input, encoding: 'utf8', timeout: 60_000,
  })
  assert.equal(result.status, 0, `${result.stderr}\n${result.stdout}`)
  return result.stdout
}
const sql = input => run(['psql', '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1', '-U', user, '-d', database], input)
const apply = async file => {
  // Host-global PostgREST role settings have no meaning in this SQL-only proof.
  if (file === '0017_expose_atum_data_api.sql') return
  const source = readFileSync(`${root}/supabase/migrations/${file}`, 'utf8')
  // The stock PostgreSQL fixture has no Supabase pg_net/pg_cron. Only omit
  // 0013's trailing hosted scheduler; all queue/identity DDL is executed.
  const executable = file === '0013_specialist_turn_dispatch.sql'
    ? source.split('-- The queue is durable even when the request that created it disappears.')[0] : source
  if (file === '0424_principal_default_aliases.sql') {
    await applyFixtureManifest(executable)
    return
  }
  // 0142 installs the vendored pgledger sources unchanged under `ledger` with
  // SET LOCAL search_path. Supabase applies every migration in a transaction;
  // preserve that setup for this standalone psql fixture so uuid_to_ulid() and
  // format_ulid() are created in the real ledger schema.
  sql(file === '0142_proton_ledger_core.sql' ? `begin; ${executable}; commit;` : executable)
}
const applyFixtureManifest = async executable => {
  // This database was created above, and every human is synthetic fixture data.
  // Reuse the operator's candidate planner and the unchanged production allocator;
  // no production/test bypass, profile guess, or relaxed reviewed flag is needed.
  const snapshot=JSON.parse(sql(`select jsonb_build_object(
    'principals',coalesce((select jsonb_agg(jsonb_build_object(
      'principal',p.id,'kind',p.kind,'usable',true,
      'databaseName','Upgrade fixture '||replace(p.id::text,'-',''),
      'matrixUser',(select matrix_user from atum_private.human_matrix_users where principal=p.id),
      'existing',(select handle from atum_private.aliases where principal=p.id and state='assigned')
    ) order by p.id) from atum.principals p where p.kind='human' and p.state='active'),'[]'),
    'aliases',coalesce((select jsonb_agg(jsonb_build_object('handle',handle,'state',state)) from atum_private.aliases),'[]'),
    'roots',(select jsonb_agg(jsonb_build_object('root',root,'variants',variants))
      from atum_private.alias_reserved_roots where policy_version=atum_private.alias_policy_version()))`))
  const proposed=await proposeManifest(snapshot,async()=>null)
  assert.ok(proposed.length>0,'populated upgrade must exercise the manifest gate')
  const transaction=manifest=>`begin; select set_config('atum.handle_manifest',
    '${JSON.stringify(manifest).replaceAll("'","''")}',true); ${executable}; commit;`
  assert.throws(()=>sql(transaction([])),/alias_manifest_required/,
    'production allocator must reject missing populated-human manifest')
  assert.throws(()=>sql(transaction(proposed)),/alias_manifest_review_required/,
    'production allocator must reject unreviewed manifest')
  // Review is encoded here for these known synthetic names only, never in SQL.
  const reviewed=proposed.map(row=>({...row,reviewed:true}))
  assert.throws(()=>sql(transaction(reviewed.map(row=>({...row,proposedHandle:row.proposedHandle+'_wrong'})))),
    /alias_manifest_allocation_changed/,'reviewed proposals must match actual canonical allocation')
  assert.equal(sql("select to_regprocedure('atum_private.ensure_principal_alias(uuid)') is null").trim(),'t',
    'refused manifest replay must roll back all migration DDL')
  sql(transaction(reviewed))
  for(const row of reviewed) assert.equal(sql(`select atum.alias_of('${row.principal}')->>'handle'`).trim(),row.proposedHandle)
  console.log(`POPULATED_FIXTURE_MANIFEST_OK humans=${reviewed.length} missing=refused unreviewed=refused drift=refused rollback=verified canonical=verified`)
}
const tap = (file, prelude = '') => {
  const out = sql(readFileSync(`${root}/supabase/tests/${file}`, 'utf8').replace('begin;', `begin; ${prelude}`))
  console.log(out.trim())
  assert.doesNotMatch(out, /^not ok|Looks like you (failed|planned)/m)
  assert.match(out, /(?:^|\n)1\.\.[1-9][0-9]*(?:\n|$)/)
}
const queryAsync = input => new Promise(resolve => {
  const [executable,argv] = command(['psql','-X','-q','-t','-A','-v','ON_ERROR_STOP=1','-U',user,'-d',database])
  const child = spawn(executable, argv, {timeout:30_000})
  let stdout=''; let stderr=''
  child.stdout.on('data',chunk => { stdout+=chunk })
  child.stderr.on('data',chunk => { stderr+=chunk })
  child.on('error',error => resolve({code:-1,stdout,stderr:String(error)}))
  child.on('close',code => resolve({code,stdout,stderr}))
  child.stdin.on('error',() => {})
  child.stdin.end(`set statement_timeout='10s'; ${input}`)
})
async function concurrentCreation() {
  const app=randomUUID(); const version=randomUUID()
  sql(`insert into atum.apps(id,slug,display_name,verification_tier)
    values('${app}','probe-${app}','Race probe','unverified');
    insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,
      status,conformance_status,conformance_evidence_digest)
    values('${version}','${app}','1.0.0','internal',2,repeat('a',64),'approved','passed',repeat('b',64));
    update atum.apps set active_version_id='${version}',status='active' where id='${app}';`)
  for(let index=0;index<3;index++) {
    const owner=JSON.parse(sql(`select atum.matrix_resolve_principal('https://race.invalid','${randomUUID()}')`)).principal
    const statement=`begin; set local role service_role;
      select row_to_json(r) from atum.matrix_app_installation('${owner}','${app}') r;
      select pg_sleep(0.2); commit;`
    const results=await Promise.all([queryAsync(statement),queryAsync(statement)])
    for(const result of results) assert.equal(result.code,0,result.stderr)
    assert.deepEqual(JSON.parse(results[0].stdout.trim()),JSON.parse(results[1].stdout.trim()),
      'overlapping requests must return the same subject and installation')
    assert.equal(sql(`select count(*) from atum.app_installations where principal='${owner}' and app_id='${app}'`).trim(),'1')
  }
  assert.equal(sql(`select count(*) from atum.app_identity_events where app_id='${app}'`).trim(),'6',
    'three concurrent pairs emit only one pair of creation receipts each')
  console.log('Concurrent app identity creation: 3 overlapping request pairs PASS')
}

async function concurrentAgentDefinitionCas() {
  const owner=JSON.parse(sql(`select atum.matrix_resolve_principal('https://agent-race.invalid','${randomUUID()}')`)).principal
  const agent=sql(`set local role service_role;
    select atum.matrix_assign_agent('${owner}','https://agent-race.invalid','agent-${randomUUID()}','@agent-race:invalid')`).trim()
  const assistant=sql(`select id from atum.assistants where owner_principal='${owner}' and principal='${agent}'`).trim()
  assert.match(assistant,/^[0-9a-f-]{36}$/)
  const statement = soul => {
    const soulLiteral=`'${soul.replaceAll("'","''")}'`
    return `begin; set local role service_role;
    do $race$ begin
      perform atum.matrix_write_agent_definition('${owner}','${assistant}',0,1,'Race helper','🤖',
        jsonb_build_object('schema_version',1,'soul',${soulLiteral},'model_alias','binh-minh','reasoning',null,'skills','[]'::jsonb));
      raise notice 'CAS_WINNER';
    exception when sqlstate 'PT409' then
      raise notice 'CAS_CONFLICT';
    end $race$;
    select pg_sleep(0.25); commit;`
  }
  const outcomes=await Promise.all([queryAsync(statement('# race A')),queryAsync(statement('# race B'))])
  for (const outcome of outcomes) assert.equal(outcome.code,0,outcome.stderr)
  const winners=outcomes.filter(outcome => /CAS_WINNER/.test(outcome.stderr))
  const conflicts=outcomes.filter(outcome => /CAS_CONFLICT/.test(outcome.stderr))
  assert.equal(winners.length,1,`expected one CAS winner:\n${outcomes.map(result=>result.stderr).join('\n')}`)
  assert.equal(conflicts.length,1,`expected one CAS conflict:\n${outcomes.map(result=>result.stderr).join('\n')}`)
  assert.equal(sql(`select definition_revision from atum.assistants where id='${assistant}'`).trim(),'1')
  console.log('Concurrent Matrix definition CAS: one winner + one PT409 conflict PASS')
}

let databaseCreated=false
try {
  run(['createdb', '-U', user, '--template=template0', database])
  databaseCreated=true
  // Supabase-hosted plumbing is represented by minimal prerequisites. No
  // product authority function is replaced. This suite does not
  // claim GoTrue/Storage HTTP coverage and never reads local credentials.
  sql(`create schema auth; create schema extensions; create schema realtime;
    create schema storage; create schema cron;
    create table storage.buckets (id text primary key, name text, public boolean,
      file_size_limit bigint, allowed_mime_types text[]);
    create table storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text,
      name text, owner uuid, created_at timestamptz default now(), updated_at timestamptz,
      last_accessed_at timestamptz, metadata jsonb);
    create function cron.schedule(text,text,text) returns bigint language sql as $$ select 1::bigint $$;
    create extension pgcrypto with schema extensions;
    grant usage on schema extensions to anon,authenticated,service_role;
    create table realtime.messages (extension text,event text,payload jsonb,topic text);
    create function realtime.send(jsonb,text,text,boolean) returns void language sql as $$ select $$;
    create function realtime.topic() returns text language sql stable as $$ select null::text $$;
    create function auth.uid() returns uuid language sql stable as $$
      select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
    create table auth.users (id uuid primary key, instance_id uuid, aud text, role text,
      email text, encrypted_password text, email_confirmed_at timestamptz,
      raw_app_meta_data jsonb, raw_user_meta_data jsonb, created_at timestamptz,
      updated_at timestamptz, phone text, phone_confirmed_at timestamptz,
      banned_until timestamptz, is_anonymous boolean default false);
    alter database ${database} set search_path=public,extensions;`)
  const files = readdirSync(`${root}/supabase/migrations`).filter(name => /^\d{4}_.*\.sql$/.test(name)).sort()
  for (const file of files.filter(name => Number(name.slice(0, 4)) <= 133)) {
    console.log(`Applying ${file}`)
    await apply(file)
  }
  if (process.argv.includes('--baseline')) {
    console.log(sql(`select conname,pg_get_constraintdef(oid) from pg_constraint
      where conrelid in ('atum.app_subjects'::regclass,'atum.app_installations'::regclass,
        'atum.app_claims'::regclass)
      and contype='c' order by conname;`))
  } else {
    // Include a populated upgrade: a real pre-0134 legacy identity must survive
    // the changed constraints with its exact original IDs and token.
    const legacy=randomUUID()
    const legacyApp=sql(`select id from atum.apps where status='active' limit 1`).trim()
    sql(`insert into auth.users(id,email) values('${legacy}','upgrade-${legacy}@example.test')`)
    const legacyResolve=`select row_to_json(r) from atum.resolve_or_create_app_installation('${legacyApp}','${legacy}') r`
    const before=sql(legacyResolve).trim()
    await apply('0134_matrix_app_principal_ownership.sql')
    await apply('0135_matrix_app_connection_cycle.sql')
    await apply('0136_matrix_app_native_consent.sql')
    // Exercise a populated 0136 -> 0137 transition, not just an empty table.
    const issuedPrincipal=randomUUID(); const boundPrincipal=randomUUID()
    const oldIssued=randomUUID(); const oldBound=randomUUID(); const oldLegacy=randomUUID()
    sql(`insert into atum.principals(id,kind) values('${issuedPrincipal}','human'),('${boundPrincipal}','human');
      insert into atum.app_link_initiations(id,principal,app_id,origin,state,ticket_hash,issued_at,ticket_expires_at,binding_ttl_seconds)
        values('${oldIssued}','${issuedPrincipal}','${legacyApp}','desktop','issued',repeat('f',64),now(),now()+interval '120 seconds',1800);
      insert into atum.app_link_initiations(id,principal,app_id,origin,state,issued_at,ticket_expires_at,bound_at,binding_expires_at,binding_ttl_seconds)
        values('${oldBound}','${boundPrincipal}','${legacyApp}','desktop','bound',now(),now()+interval '120 seconds',now(),now()+interval '1800 seconds',1800);
      insert into atum.app_link_initiations(id,user_id,app_id,origin,state,ticket_hash,issued_at,ticket_expires_at,binding_ttl_seconds)
        values('${oldLegacy}','${legacy}','${legacyApp}','desktop','issued',repeat('e',64),now(),now()+interval '120 seconds',1800);`)
    await apply('0137_matrix_app_consent_binding.sql')
    await apply('0138_matrix_app_workspace_launch.sql')
    const hermesOwner=JSON.parse(sql(`select atum.matrix_resolve_principal('https://upgrade.example','hermes-owner')`)).principal
    sql(`select atum.matrix_assign_agent('${hermesOwner}','https://upgrade.example','hermes-agent','@upgrade:example')`)
    const hermesExecutor=randomUUID()
    const hermesBegin=JSON.parse(sql(`select atum.matrix_executor_begin('${hermesOwner}','${hermesExecutor}','enroll')`))
    sql(`select atum.matrix_executor_finish('${hermesOwner}','${hermesExecutor}','${hermesBegin.operationId}',
      'UpgradeSession',clock_timestamp()+interval '1 hour')`)
    const hermesInput=JSON.stringify({operation:'claim',roomId:'!upgrade:example',eventId:'$upgrade',
      requestHash:'c'.repeat(64),senderDevice:'UPGRADE',executorId:hermesExecutor})
    const hermesClaim=JSON.parse(sql(`select atum.matrix_invocation('${hermesOwner}','${hermesInput}')`))
    const hermesRecovery=`select atum.matrix_invocation_result('${hermesOwner}','!upgrade:example','$upgrade',repeat('c',64))`
    const beforeHermes=sql(hermesRecovery).trim()
    await apply('0139_matrix_app_proxy_authority.sql')
    await apply('0140_matrix_app_provider_dispatch.sql')
    await apply('0141_matrix_agent_continuity.sql')
    // The app-provider proof runs the current domain handler. Apply the
    // remaining canonical migrations before it so current binding/status RPCs
    // and the historical security tests see the same authority as the full suite.
    for (const file of files.filter(name => Number(name.slice(0, 4)) > 141)) await apply(file)
    assert.equal(sql(`select count(*) from atum.assistants
      where owner_principal='${hermesOwner}'`).trim(),'1',
      'the populated pre-0141 Matrix owner receives exactly one canonical assistant')
    assert.equal(sql(`select count(*) from atum.assistants a join atum.matrix_agents m
      on m.owner=a.owner_principal and m.principal=a.principal
      where m.owner='${hermesOwner}'`).trim(),'1',
      'the backfilled assistant retains the original Matrix owner and agent binding')
    assert.deepEqual(JSON.parse(sql(`select atum.matrix_invocation('${hermesOwner}','${hermesInput}')`)),hermesClaim)
    assert.equal(sql(hermesRecovery).trim(),beforeHermes)
    console.log('Populated 0138 -> 0139: live Hermes principal, executor, claim and recovery unchanged PASS')
    // Negative control changes only this disposable database: the forced
    // clock-reversal regression must fail against the prior status ordering.
    if (process.argv.includes('--probe-clock-ordered-status')) {
      const previous=readFileSync(`${root}/supabase/migrations/0136_matrix_app_native_consent.sql`,'utf8')
        .match(/create function atum\.matrix_app_link_status\(.*?\nend \$\$;/s)?.[0]
      assert.ok(previous,'previous status definition must be available for the negative control')
      sql(previous.replace('create function','create or replace function'))
    }
    assert.equal(sql(`select count(*) from atum.app_link_initiations where id in ('${oldIssued}','${oldBound}')
      and state='cancelled' and ticket_hash is null and cancelled_at is not null and cancel_reason='native_return_required'`).trim(),'2')
    assert.equal(sql(`select state from atum.app_link_initiations where id='${oldLegacy}'`).trim(),'issued')
    sql(`delete from atum.app_link_initiations where id in ('${oldIssued}','${oldBound}','${oldLegacy}');
      update atum.principals set state='suspended' where id in ('${issuedPrincipal}','${boundPrincipal}');`)
    console.log('Populated 0136 -> 0137: pending principal consent cancelled with reason; legacy pending preserved PASS')
    // Optional negative control: deliberately restore the old null-actor bug
    // inside this disposable database. The group regression must then fail.
    if (process.argv.includes('--probe-legacy-subject-trigger')) sql(`
      drop trigger addressed_subject_authority_changed on atum.app_subjects;
      create trigger addressed_subject_authority_changed after update of status,user_id,is_primary on atum.app_subjects
        for each row execute function atum_private.addressed_app_authority_changed();`)
    assert.equal(sql(legacyResolve).trim(),before,'populated legacy ownership must survive 0134 unchanged')
    tap('0134_matrix_app_principal_ownership.test.sql')
    tap('0135_matrix_app_connection_cycle.test.sql')
    tap('0136_matrix_app_native_consent.test.sql')
    tap('0137_matrix_app_consent_binding.test.sql')
    tap('0138_matrix_app_workspace_launch.test.sql')
    tap('0132_matrix_domain_authority.test.sql')
    tap('0133_matrix_result_recovery.test.sql')
    tap('0139_matrix_app_proxy_authority.test.sql')
    tap('0140_matrix_app_provider_dispatch.test.sql')
    tap('0141_matrix_agent_continuity.test.sql')
    tap('0156_matrix_mas_lock_propagation.test.sql')
    // 0027 asserts an empty app identity catalog, so run it before the committed
    // concurrency fixtures, in a separate rollback-only transaction that hides
    // our synthetic populated-upgrade rows.
    const baseline=readFileSync(`${root}/supabase/tests/0027_app_pairwise_identity.test.sql`,'utf8')
    const baselineOutput=sql(baseline.replace('begin;',`begin;
      alter table atum.app_identity_events disable trigger app_identity_events_guard;
      delete from atum.app_identity_events where user_id='${legacy}';
      delete from atum.app_installations where user_id='${legacy}';
      delete from atum.app_subjects where user_id='${legacy}';
      alter table atum.app_identity_events enable trigger app_identity_events_guard;`))
    console.log(baselineOutput.trim())
    assert.doesNotMatch(baselineOutput,/^not ok|Looks like you (failed|planned)/m)
    assert.match(baselineOutput,/(?:^|\n)1\.\.100(?:\n|$)/)
    tap('0092_group_addressed_delivery.test.sql')
    const hideUpgrade = `alter table atum.app_identity_events disable trigger app_identity_events_guard;
      delete from atum.app_identity_events where user_id='${legacy}';
      delete from atum.app_installations where user_id='${legacy}';
      delete from atum.app_subjects where user_id='${legacy}';
      alter table atum.app_identity_events enable trigger app_identity_events_guard;`
    for (const file of ['0028_memory_consent_context_binding.test.sql','0053_app_account_claims.test.sql','0058_app_link_lifecycle_authority.test.sql',
      '0061_app_link_initiation.test.sql','0063_app_link_single_consent.test.sql',
      '0065_app_link_attempt_observability.test.sql','0067_public_app_reconnect_completion.test.sql','0079_app_launch_authority.test.sql',
      '0081_app_launch_eligibility.test.sql','0112_explicit_app_connections.test.sql']) tap(file,hideUpgrade)
    await concurrentCreation()
    await concurrentAgentDefinitionCas()
    await appConnectionProof(sql,queryAsync,appProxyProof)
    console.log('Matrix principal app ownership + unchanged legacy identity behavior: PASS')
  }
} finally {
  // This exact database was created above with a fresh UUID. No reset, retained
  // fixture, user database or global role is removed by this proof.
  try { if(databaseCreated) run(['dropdb', '-U', user, database]) } finally { native?.close() }
}

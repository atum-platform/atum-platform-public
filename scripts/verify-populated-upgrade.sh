#!/usr/bin/env bash
set -euo pipefail

# Supabase CLI defaults internal service pulls through Docker Hub.
export SUPABASE_INTERNAL_IMAGE_REGISTRY="${SUPABASE_INTERNAL_IMAGE_REGISTRY:-ghcr.io}"

repository_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
if [[ -n ${ATUM_POPULATED_UPGRADE_TMPDIR:-} ]]; then
  probe_parent=$ATUM_POPULATED_UPGRADE_TMPDIR
elif [[ -n ${XDG_CACHE_HOME:-} ]]; then
  probe_parent=$XDG_CACHE_HOME
elif [[ -n ${HOME:-} ]]; then
  probe_parent=$HOME/.cache
else
  printf 'Set HOME, XDG_CACHE_HOME, or ATUM_POPULATED_UPGRADE_TMPDIR to a Docker-shared directory.\n' >&2
  exit 1
fi
mkdir -p "$probe_parent"
probe_parent=$(cd "$probe_parent" && pwd -P)
probe_port_prefix=${ATUM_POPULATED_UPGRADE_PORT_PREFIX:-563}
if [[ ! $probe_port_prefix =~ ^[1-9][0-9]{2}$ || $probe_port_prefix == 553 ]]; then
  printf 'ATUM_POPULATED_UPGRADE_PORT_PREFIX must be a three-digit prefix other than 553.\n' >&2
  exit 1
fi
probe_root=$(mktemp -d "$probe_parent/atum-populated-upgrade.XXXXXX")
probe_project_id="atum-populated-upgrade-${probe_port_prefix}"
probe_db_container="supabase_db_${probe_project_id}"

lineage_head=0
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  if [[ ! $migration_name =~ ^[0-9]{4}_ ]]; then
    continue
  fi
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version > 10#$lineage_head )); then
    lineage_head=$migration_version
  fi
done

cleanup() {
  probe_status=$?
  if (( probe_status != 0 )); then
    docker logs --tail 200 "$probe_db_container" >&2 || true
  fi
  pnpm --dir "$repository_root" exec supabase stop \
    --workdir "$probe_root" --no-backup >/dev/null 2>&1 || true
  probe_leaf=${probe_root##*/}
  if [[ -d "$probe_root" && ${probe_root%/*} == "$probe_parent" &&
        "$probe_leaf" == atum-populated-upgrade.?????? ]]; then
    rm -r -- "$probe_root"
  else
    printf 'Refusing to remove unexpected probe path: %s\n' "$probe_root" >&2
  fi
}
trap cleanup EXIT

capture_affected_schema() {
  docker exec -i "$probe_db_container" psql -qXAt -F '|' -v ON_ERROR_STOP=1 -U postgres -d postgres \
    < "$repository_root/scripts/sql/staging-upgrade-affected-schema.sql"
}

capture_affected_schema_from_database() {
  local database=$1
  docker exec -i "$probe_db_container" psql -qXAt -F '|' -v ON_ERROR_STOP=1 -U supabase_admin -d "$database" \
    < "$repository_root/scripts/sql/staging-upgrade-affected-schema.sql"
}

require_affected_schema_fixture() {
  local fixture_path=$1
  local checkpoint=$2
  local actual expected
  actual=$(capture_affected_schema)
  expected=$(<"$fixture_path")
  if [[ "$actual" != "$expected" ]]; then
    printf '%s affected-object catalog does not match %s.\n' "$checkpoint" "$fixture_path" >&2
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2 || true
    exit 1
  fi
}

require_0031_logical_restore_round_trip() {
  local fixture_path=$1
  local round_trip_database=atum_catalog_round_trip
  local schema_dump="$probe_root/0031-schema-round-trip.sql"
  local actual expected drifted

  docker exec "$probe_db_container" dropdb -U postgres --if-exists "$round_trip_database"
  # Dump only the affected table. A whole-database schema dump includes
  # Supabase's pg_cron extension, which PostgreSQL correctly refuses to create
  # outside the configured cron database and is unrelated to this oracle.
  docker exec "$probe_db_container" pg_dump -U postgres -d postgres \
    --schema-only --no-owner --no-privileges --table=atum.device_installations > "$schema_dump"
  docker exec "$probe_db_container" createdb -U postgres --template=template0 "$round_trip_database"
  docker exec -i "$probe_db_container" psql -qX -v ON_ERROR_STOP=1 -U postgres -d "$round_trip_database" <<'SQL'
create schema auth;
create table auth.users (id uuid primary key);
create schema atum;
create table atum.device_pairings (id uuid primary key);
SQL
  docker exec -i "$probe_db_container" psql -qX -v ON_ERROR_STOP=1 -U postgres -d "$round_trip_database" \
    < "$schema_dump"

  actual=$(capture_affected_schema_from_database "$round_trip_database")
  expected=$(awk '!/^function\|/' "$fixture_path")
  if [[ "$actual" != "$expected" ]]; then
    printf 'Logical restore affected-object catalog does not match %s.\n' "$fixture_path" >&2
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2 || true
    exit 1
  fi

  docker exec -i "$probe_db_container" psql -qX -v ON_ERROR_STOP=1 -U postgres -d "$round_trip_database" <<'SQL'
alter table atum.device_installations
  drop constraint device_installations_client_version_check,
  add constraint device_installations_client_version_check
    check (char_length(client_version) between 1 and 99 and client_version !~ '[[:space:]]');
SQL
  drifted=$(capture_affected_schema_from_database "$round_trip_database")
  if [[ "$drifted" == "$expected" || "$drifted" == "$actual" ]]; then
    printf 'Logical restore catalog canonicalization hid a genuine client-version bound drift.\n' >&2
    exit 1
  fi

  docker exec "$probe_db_container" dropdb -U postgres "$round_trip_database"
  printf 'POPULATED_UPGRADE_LOGICAL_RESTORE_OK baseline=0031 drift_rejected=true\n'
}

require_synthetic_capabilities_drift() {
  local actual expected
  actual=$(capture_affected_schema)
  expected=$(awk '!/^column\|capabilities\|/ && !/^constraint\|device_installations_capabilities_check\|/' \
    "$repository_root/scripts/fixtures/staging-upgrade-affected-schema-0031-clean.txt")
  if [[ "$actual" != "$expected" ]]; then
    printf 'Synthetic capabilities drift changed an object other than the reviewed column and bound.\n' >&2
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2 || true
    exit 1
  fi
}

mkdir -p "$probe_root/supabase/migrations"
cp "$repository_root/supabase/config.toml" "$probe_root/supabase/config.toml"
sed -i.bak \
  "s/project_id = \"atum-chat\"/project_id = \"${probe_project_id}\"/" \
  "$probe_root/supabase/config.toml"
# Keep the disposable probe isolated from the developer's normal local stack.
sed -i.bak "s/port = 553/port = ${probe_port_prefix}/g" "$probe_root/supabase/config.toml"
rm "$probe_root/supabase/config.toml.bak"

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version < 19 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase start \
  --workdir "$probe_root" \
  --exclude storage-api,imgproxy,mailpit,studio,edge-runtime,logflare,vector,supavisor,postgres-meta

SUPABASE_TEST_WORKDIR="$probe_root" \
  node --experimental-strip-types "$repository_root/apps/shell/test/integration/seed.ts"

docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
declare
  alice_id uuid := (select id from auth.users where email = 'atum-alice@example.test');
  bob_id uuid := (select id from auth.users where email = 'atum-bob@example.test');
  carol_id uuid := (select id from auth.users where email = 'atum-carol@example.test');
  dave_id uuid := (select id from auth.users where email = 'atum-dave@example.test');
  normal_conversation_id uuid;
  safety_conversation_id uuid;
begin
  select participant.conversation_id into normal_conversation_id
  from atum.conversation_participants participant
  where participant.user_id = alice_id
    and exists (
      select 1
      from atum.conversation_participants peer
      where peer.conversation_id = participant.conversation_id
        and peer.user_id = bob_id
    )
  order by participant.created_at
  limit 1;

  safety_conversation_id := atum.ensure_direct_conversation(carol_id, dave_id);

  insert into atum.messages (
    id, conversation_id, sender_type, sender_id, content, metadata
  ) values (
    '31000000-0000-4000-8000-000000000001'::uuid,
    normal_conversation_id,
    'user',
    alice_id::text,
    'populated upgrade sentinel',
    '{"fixture":"canonical-populated-upgrade"}'::jsonb
  ), (
    '31000000-0000-4000-8000-000000000004'::uuid,
    safety_conversation_id,
    'user',
    carol_id::text,
    'populated safety sentinel',
    '{"fixture":"canonical-populated-upgrade"}'::jsonb
  );

  insert into atum.blocks (blocker_user_id, blocked_user_id)
  values (carol_id, dave_id);

  insert into atum.reports (
    id, client_report_id, reporter_user_id, reported_user_id,
    conversation_id, message_id, reason, note, auto_blocked
  ) values (
    '31000000-0000-4000-8000-000000000002'::uuid,
    '31000000-0000-4000-8000-000000000003'::uuid,
    carol_id,
    dave_id,
    safety_conversation_id,
    '31000000-0000-4000-8000-000000000004'::uuid,
    'other',
    'populated upgrade sentinel',
    true
  );

  insert into atum.apps (
    id, slug, display_name, verification_tier, status
  ) values (
    '24000000-0000-4000-8000-000000000002'::uuid,
    'registry-upgrade-probe',
    'Registry upgrade probe',
    'unverified',
    'disabled'
  );
  insert into atum.app_service_credentials (
    id, app_id, direction, secret_hash, scopes
  ) values (
    '24000000-0000-4000-8000-000000000003'::uuid,
    '24000000-0000-4000-8000-000000000002'::uuid,
    'app_to_platform',
    repeat('4', 64),
    array['messages.write']
  );
  insert into atum.app_service_credentials (
    id, app_id, direction, secret_hash, scopes
  ) values (
    '24000000-0000-4000-8000-000000000005'::uuid,
    '00000000-0000-4000-8000-000000000002'::uuid,
    'app_to_platform',
    repeat('5', 64),
    array['memory.write']
  ), (
    '24000000-0000-4000-8000-000000000006'::uuid,
    '00000000-0000-4000-8000-000000000002'::uuid,
    'app_to_platform',
    repeat('6', 64),
    array['conversations.write']
  );
end;
$$;
SQL

before_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from auth.users),
    (select count(*) from atum.conversations),
    (select count(*) from atum.conversation_participants),
    (select count(*) from atum.messages),
    (select count(*) from atum.blocks),
    (select count(*) from atum.reports),
    (select count(*) from atum.app_memory_grants),
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.apps),
    (select count(*) from atum.app_service_credentials),
    (select count(*) from atum.messages where id = '31000000-0000-4000-8000-000000000001'::uuid);
")

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 19 && 10#$migration_version < 26 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

after_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from auth.users),
    (select count(*) from atum.conversations),
    (select count(*) from atum.conversation_participants),
    (select count(*) from atum.messages),
    (select count(*) from atum.blocks),
    (select count(*) from atum.reports),
    (select count(*) from atum.app_memory_grants),
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.apps),
    (select count(*) from atum.app_service_credentials),
    (select count(*) from atum.messages where id = '31000000-0000-4000-8000-000000000001'::uuid);
")

if [[ "$before_snapshot" != "$after_snapshot" ]]; then
  printf 'Populated upgrade changed protected fixture counts.\nbefore=%s\nafter=%s\n' \
    "$before_snapshot" "$after_snapshot" >&2
  exit 1
fi

registry_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    app.slug,
    credential.app_id,
    has_table_privilege('service_role', 'atum.apps', 'DELETE'),
    has_table_privilege('service_role', 'atum.apps', 'TRUNCATE'),
    has_table_privilege('service_role', 'atum.apps', 'SELECT'),
    has_table_privilege('service_role', 'atum.apps', 'INSERT'),
    has_table_privilege('service_role', 'atum.apps', 'UPDATE')
  from atum.apps app
  join atum.app_service_credentials credential on credential.app_id = app.id
  where app.id = '24000000-0000-4000-8000-000000000002'::uuid
    and credential.id = '24000000-0000-4000-8000-000000000003'::uuid;
")

if [[ "$registry_snapshot" != "registry-upgrade-probe|24000000-0000-4000-8000-000000000002|f|f|t|t|t" ]]; then
  printf 'Registry identity or runtime privileges changed unexpectedly: %s\n' \
    "$registry_snapshot" >&2
  exit 1
fi

trust_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.app_versions),
    (select count(*) from atum.apps where status = 'active' and active_version_id is null),
    (select disabled_reason from atum.apps where slug = 'legacy'),
    (select disabled_reason from atum.apps where slug = 'registry-upgrade-probe'),
    (select count(*)
      from atum.app_service_credentials credential
      join atum.apps app on app.id = credential.app_id
      where app.slug = 'moon'
        and app.status = 'active'
        and credential.direction = 'app_to_platform'
        and credential.revoked_at is null
        and credential.scopes && array['memory.write', 'conversations.write']::text[]),
    (select count(*) from atum.authenticate_app_credential(repeat('5', 64), 'memory.write'));
")

if [[ "$trust_snapshot" != "0|5|phase0_registry_state|phase0_registry_state|2|0" ]]; then
  printf 'R1 compatibility bridge, credential vocabulary, or fail-closed resolver changed unexpectedly: %s\n' \
    "$trust_snapshot" >&2
  exit 1
fi

gate_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select enabled from atum.conversation_provider_settings where singleton),
    (select status from atum.conversation_provider_policies where policy_id = 'anonymous.match.v1'),
    (select mode::text from atum.conversations where id = (
      select conversation_id from atum.messages
      where id = '31000000-0000-4000-8000-000000000001'::uuid
    ));
")

if [[ "$gate_snapshot" != "f|disabled|normal" ]]; then
  printf 'Provider rollout defaults or existing conversation mode are unsafe: %s\n' \
    "$gate_snapshot" >&2
  exit 1
fi

# Seed exact R2 upgrade evidence after the current-main through-R1 snapshot has
# passed. These rows are created under the pre-R2 enqueue/finalizer functions,
# then migration 0026 must preserve their counts and leases while backfilling
# only honest pending-version and terminal-reply evidence.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
declare
  owner_id uuid := (select id from auth.users where email = 'atum-alice@example.test');
  pending_job_id uuid;
  processing_job_id uuid;
  completed_job_id uuid;
  completed_lease uuid;
begin
  insert into atum.apps (id, slug, display_name, verification_tier)
  values (
    '26000000-0000-4000-8000-000000000901'::uuid,
    'r2-upgrade-probe', 'R2 upgrade probe', 'unverified'
  );
  insert into atum.app_versions (
    id, app_id, version, runtime_kind, protocol_version, config_digest,
    status, conformance_status, conformance_evidence_digest
  ) values (
    '26000000-0000-4000-8000-000000000902'::uuid,
    '26000000-0000-4000-8000-000000000901'::uuid,
    'upgrade-1', 'internal', 1, repeat('9', 64),
    'approved', 'passed', repeat('8', 64)
  );
  update atum.apps
  set active_version_id = '26000000-0000-4000-8000-000000000902'::uuid,
      status = 'active'
  where id = '26000000-0000-4000-8000-000000000901'::uuid;

  insert into atum.conversations (id, user_id, specialist)
  values (
    '26000000-0000-4000-8000-000000000903'::uuid,
    owner_id,
    'r2-upgrade-probe'
  );
  insert into atum.conversation_participants (
    conversation_id, participant_type, user_id, display_name
  ) values (
    '26000000-0000-4000-8000-000000000903'::uuid,
    'user', owner_id, 'R2 upgrade owner'
  );
  insert into atum.conversation_participants (
    conversation_id, participant_type, specialist, display_name
  ) values (
    '26000000-0000-4000-8000-000000000903'::uuid,
    'specialist', 'r2-upgrade-probe', 'R2 upgrade probe'
  );

  insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
  values (
    '26000000-0000-4000-8000-000000000904'::uuid,
    '26000000-0000-4000-8000-000000000903'::uuid,
    'user', owner_id::text, 'pending upgrade invocation'
  ), (
    '26000000-0000-4000-8000-000000000905'::uuid,
    '26000000-0000-4000-8000-000000000903'::uuid,
    'user', owner_id::text, 'processing upgrade invocation'
  ), (
    '26000000-0000-4000-8000-000000000906'::uuid,
    '26000000-0000-4000-8000-000000000903'::uuid,
    'user', owner_id::text, 'completed upgrade invocation'
  );

  select id into pending_job_id from atum.specialist_turn_jobs
  where source_message_id = '26000000-0000-4000-8000-000000000904'::uuid;
  select id into processing_job_id from atum.claim_specialist_turn_job(
    '26000000-0000-4000-8000-000000000905'::uuid, 'r2-upgrade-probe', 150
  );
  select id, lease_token into completed_job_id, completed_lease
  from atum.claim_specialist_turn_job(
    '26000000-0000-4000-8000-000000000906'::uuid, 'r2-upgrade-probe', 150
  );
  if pending_job_id is null or processing_job_id is null or completed_job_id is null then
    raise exception 'r2_upgrade_fixture_enqueue_failed';
  end if;
  if atum.persist_specialist_turn_reply(
    completed_job_id,
    completed_lease,
    '26000000-0000-4000-8000-000000000907'::uuid,
    'pre-R2 completed reply',
    null,
    '[]'::jsonb
  ) ->> 'state' <> 'completed' then
    raise exception 'r2_upgrade_fixture_completion_failed';
  end if;
end;
$$;
SQL

r2_before_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.messages),
    (select count(*) from atum.app_versions),
    (select count(*) from atum.specialist_turn_jobs
      where app_id = '26000000-0000-4000-8000-000000000901'::uuid),
    (select count(*) from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000905'::uuid
        and status = 'processing' and lease_token is not null);
")

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 26 && 10#$migration_version < 27 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

r2_after_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.messages),
    (select count(*) from atum.app_versions),
    (select count(*) from atum.specialist_turn_jobs
      where app_id = '26000000-0000-4000-8000-000000000901'::uuid),
    (select count(*) from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000905'::uuid
        and status = 'processing' and lease_token is not null);
")

if [[ "$r2_before_snapshot" != "$r2_after_snapshot" ]]; then
  printf 'R2 upgrade changed protected fixture counts or processing lease shape.\nbefore=%s\nafter=%s\n' \
    "$r2_before_snapshot" "$r2_after_snapshot" >&2
  exit 1
fi

r2_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select invocation_app_version_id
      from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000904'::uuid),
    (select invocation_app_version_id is null
      from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000905'::uuid),
    (select terminal_reply_id
      from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000906'::uuid),
    (select invocation_app_version_id is null
      from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000906'::uuid),
    (select count(*) from atum.specialist_turn_jobs
      where app_id = '26000000-0000-4000-8000-000000000901'::uuid
        and retry_generation = 0 and supersedes_job_id is null);
")

if [[ "$r2_snapshot" != "26000000-0000-4000-8000-000000000902|t|26000000-0000-4000-8000-000000000907|t|3" ]]; then
  printf 'R2 pin, compatibility, retry, or terminal-receipt upgrade is unsafe: %s\n' \
    "$r2_snapshot" >&2
  exit 1
fi

# R3 must apply as its own dormant upgrade. The populated R2 fixture remains in
# place so the new migration proves it neither attributes historical jobs nor
# disturbs leases, receipts, grants, accesses, handoffs, messages, or versions.
r3_before_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.messages),
    (select count(*) from atum.app_versions),
    (select count(*) from atum.app_memory_grants),
    (select count(*) from atum.memory_accesses),
    (select count(*) from atum.specialist_handoff_packets),
    (select count(*) from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000905'::uuid
        and status = 'processing' and lease_token is not null),
    (select terminal_reply_id from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000906'::uuid);
")

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 27 && 10#$migration_version < 28 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

r3_after_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.messages),
    (select count(*) from atum.app_versions),
    (select count(*) from atum.app_memory_grants),
    (select count(*) from atum.memory_accesses),
    (select count(*) from atum.specialist_handoff_packets),
    (select count(*) from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000905'::uuid
        and status = 'processing' and lease_token is not null),
    (select terminal_reply_id from atum.specialist_turn_jobs
      where source_message_id = '26000000-0000-4000-8000-000000000906'::uuid);
")

if [[ "$r3_before_snapshot" != "$r3_after_snapshot" ]]; then
  printf 'R3 upgrade changed protected populated state.\nbefore=%s\nafter=%s\n' \
    "$r3_before_snapshot" "$r3_after_snapshot" >&2
  exit 1
fi

r3_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.app_subjects),
    (select count(*) from atum.app_installations),
    (select count(*) from atum.app_account_links),
    (select count(*) from atum.app_identity_bridge_windows),
    (select count(*) from atum.app_identity_events),
    (select count(*) from atum.specialist_turn_jobs
      where identity_installation_id is not null or identity_subject_id is not null),
    (select count(*) from atum.app_versions),
    (select count(*) from atum.apps where status = 'active' and active_version_id is null),
    has_function_privilege(
      'service_role', 'atum.resolve_or_create_app_installation(uuid,uuid)', 'EXECUTE'
    ),
    (select count(*) from pg_trigger
      where tgrelid = 'auth.users'::regclass and not tgisinternal
        and tgname like '%app_identity%');
")

if [[ "$r3_snapshot" != "0|0|0|0|0|0|1|5|f|0" ]]; then
  printf 'R3 dormancy, compatibility, or identity authority is unsafe: %s\n' \
    "$r3_snapshot" >&2
  exit 1
fi

# Seed non-vacuous consent/context evidence under the pre-R4 functions. The
# processing job loads its snapshot before 0028 and must still complete through
# the unchanged public six-argument wrapper after the dormant upgrade.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
declare
  owner_id uuid := (select id from auth.users where email = 'atum-alice@example.test');
  completed_job_id uuid;
  completed_lease uuid;
  processing_job_id uuid;
  processing_lease uuid;
begin
  perform atum.set_app_memory_grant(owner_id, 'r2-upgrade-probe', 'career', 'normal');
  perform atum.set_app_memory_grant(owner_id, 'r2-upgrade-probe', 'health', 'sensitive');
  perform atum.set_app_memory_grant(owner_id, 'r2-upgrade-probe', 'health', null);

  insert into atum.memory_entries (
    id, user_id, content, category, sensitivity, source_specialist,
    source_kind, source_date, source_app_id
  ) values (
    '28000000-0000-4000-8000-000000000901'::uuid,
    owner_id,
    'pre-R4 disclosed memory',
    'career',
    'normal',
    'moon',
    'user_stated',
    current_date,
    '00000000-0000-4000-8000-000000000002'::uuid
  );

  insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
  values (
    '28000000-0000-4000-8000-000000000902'::uuid,
    '26000000-0000-4000-8000-000000000903'::uuid,
    'user', owner_id::text, 'completed pre-R4 disclosure'
  );
  select id, lease_token into strict completed_job_id, completed_lease
  from atum.claim_specialist_turn_job(
    '28000000-0000-4000-8000-000000000902'::uuid, 'r2-upgrade-probe', 300
  );
  if atum.load_specialist_turn_context(completed_job_id, completed_lease)
       -> 'shared_memory' @> jsonb_build_array(jsonb_build_object(
         'entry_id', '28000000-0000-4000-8000-000000000901'::uuid
       )) is not true then
    raise exception 'r4_completed_fixture_context_load_failed';
  end if;
  if atum.persist_specialist_turn_reply(
    completed_job_id,
    completed_lease,
    '28000000-0000-4000-8000-000000000903'::uuid,
    'completed pre-R4 reply',
    null,
    '[]'::jsonb
  ) ->> 'state' <> 'completed' then
    raise exception 'r4_completed_fixture_finalization_failed';
  end if;

  insert into atum.introductions (
    id, user_id, from_specialist, to_specialist, reason, context_summary,
    status, accepted_at, from_app_id, to_app_id, target_conversation_id,
    requested_categories, memory_opt_in, memory_consent_at
  ) values (
    '28000000-0000-4000-8000-000000000904'::uuid,
    owner_id,
    'moon',
    'r2-upgrade-probe',
    'pre-R4 handoff fixture',
    'pre-R4 pending handoff',
    'accepted',
    now(),
    '00000000-0000-4000-8000-000000000002'::uuid,
    '26000000-0000-4000-8000-000000000901'::uuid,
    '26000000-0000-4000-8000-000000000903'::uuid,
    array['career']::atum.memory_category[],
    true,
    now()
  );
  insert into atum.specialist_handoff_packets (
    id, introduction_id, user_id, target_app_id, conversation_id, preamble,
    memory_opt_in, memory_snapshot
  ) values (
    '28000000-0000-4000-8000-000000000905'::uuid,
    '28000000-0000-4000-8000-000000000904'::uuid,
    owner_id,
    '26000000-0000-4000-8000-000000000901'::uuid,
    '26000000-0000-4000-8000-000000000903'::uuid,
    'pre-R4 pending handoff',
    true,
    '[]'::jsonb
  );

  insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
  values (
    '28000000-0000-4000-8000-000000000906'::uuid,
    '26000000-0000-4000-8000-000000000903'::uuid,
    'user', owner_id::text, 'processing pre-R4 disclosure'
  );
  select id, lease_token into strict processing_job_id, processing_lease
  from atum.claim_specialist_turn_job(
    '28000000-0000-4000-8000-000000000906'::uuid, 'r2-upgrade-probe', 300
  );
  perform atum.load_specialist_turn_context(processing_job_id, processing_lease);
  if not exists (
    select 1 from atum.specialist_turn_jobs job
    where job.id = processing_job_id
      and job.status = 'processing'
      and job.context_snapshot ->> 'handoff_packet_id'
        = '28000000-0000-4000-8000-000000000905'
      and jsonb_array_length(job.context_snapshot -> 'memory') = 1
  ) then
    raise exception 'r4_processing_fixture_context_load_failed';
  end if;
end;
$$;
SQL

r4_fixture_shape=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.app_memory_grants
      where app_id = '26000000-0000-4000-8000-000000000901'::uuid),
    (select count(*) from atum.app_memory_grants
      where app_id = '26000000-0000-4000-8000-000000000901'::uuid
        and revoked_at is null),
    (select count(*) from atum.app_memory_grants
      where app_id = '26000000-0000-4000-8000-000000000901'::uuid
        and revoked_at is not null),
    (select count(*) from atum.memory_accesses
      where target_app_id = '26000000-0000-4000-8000-000000000901'::uuid),
    (select count(*) from atum.specialist_handoff_packets
      where id = '28000000-0000-4000-8000-000000000905'::uuid and status = 'pending'),
    (select count(*) from atum.specialist_turn_jobs
      where source_message_id = '28000000-0000-4000-8000-000000000906'::uuid
        and status = 'processing' and context_snapshot <> '{}'::jsonb),
    (select count(*) from atum.specialist_turn_jobs
      where source_message_id = '28000000-0000-4000-8000-000000000902'::uuid
        and status = 'completed' and terminal_reply_id is not null);
")

if [[ "$r4_fixture_shape" != "2|1|1|2|1|1|1" ]]; then
  printf 'R4 pre-upgrade consent fixture is incomplete: %s\n' "$r4_fixture_shape" >&2
  exit 1
fi

r4_before_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select string_agg(category::text || ':' || grant_version || ':' ||
      (revoked_at is not null)::text, ',' order by category)
      from atum.app_memory_grants
      where app_id = '26000000-0000-4000-8000-000000000901'::uuid),
    (select string_agg(entry_id::text || ':' || grant_version, ',' order by turn_id)
      from atum.memory_accesses
      where target_app_id = '26000000-0000-4000-8000-000000000901'::uuid),
    (select status || ':' || claimed_turn_id::text
      from atum.specialist_handoff_packets
      where id = '28000000-0000-4000-8000-000000000905'::uuid),
    (select lease_token from atum.specialist_turn_jobs
      where source_message_id = '28000000-0000-4000-8000-000000000906'::uuid),
    (select context_snapshot::text from atum.specialist_turn_jobs
      where source_message_id = '28000000-0000-4000-8000-000000000906'::uuid),
    (select terminal_reply_id from atum.specialist_turn_jobs
      where source_message_id = '28000000-0000-4000-8000-000000000902'::uuid);
")

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 28 && 10#$migration_version < 29 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

r4_after_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select string_agg(category::text || ':' || grant_version || ':' ||
      (revoked_at is not null)::text, ',' order by category)
      from atum.app_memory_grants
      where app_id = '26000000-0000-4000-8000-000000000901'::uuid),
    (select string_agg(entry_id::text || ':' || grant_version, ',' order by turn_id)
      from atum.memory_accesses
      where target_app_id = '26000000-0000-4000-8000-000000000901'::uuid),
    (select status || ':' || claimed_turn_id::text
      from atum.specialist_handoff_packets
      where id = '28000000-0000-4000-8000-000000000905'::uuid),
    (select lease_token from atum.specialist_turn_jobs
      where source_message_id = '28000000-0000-4000-8000-000000000906'::uuid
        and status = 'processing'),
    (select context_snapshot::text from atum.specialist_turn_jobs
      where source_message_id = '28000000-0000-4000-8000-000000000906'::uuid),
    (select terminal_reply_id from atum.specialist_turn_jobs
      where source_message_id = '28000000-0000-4000-8000-000000000902'::uuid
        and status = 'completed');
")

if [[ "$r4_before_snapshot" != "$r4_after_snapshot" ]]; then
  printf 'R4 upgrade changed protected consent/context evidence.\nbefore=%s\nafter=%s\n' \
    "$r4_before_snapshot" "$r4_after_snapshot" >&2
  exit 1
fi

r4_dormancy_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.app_memory_grants
      where installation_id is not null or subject_id is not null
        or granted_app_version_id is not null or expires_at is not null),
    (select count(*) from atum.memory_accesses
      where evidence_version <> 0 or evidence_key_app_id is not null
        or evidence_digest is not null or evidence_key_id is not null
        or evidence_recorded_at is not null),
    (select count(*) from atum.memory_accesses
      where target_installation_id is not null or target_subject_id is not null
        or target_app_version_id is not null),
    (select count(*) from atum.specialist_handoff_packets
      where target_installation_id is not null or target_subject_id is not null
        or target_app_version_id is not null or revoked_at is not null
        or status = 'revoked'),
    has_table_privilege('service_role', 'atum.app_memory_grants', 'INSERT'),
    has_table_privilege('service_role', 'atum.memory_accesses', 'INSERT'),
    has_table_privilege('service_role', 'atum.memory_accesses', 'UPDATE'),
    has_table_privilege('service_role', 'atum.memory_accesses', 'DELETE'),
    has_table_privilege('authenticated', 'atum.app_memory_grants', 'SELECT'),
    has_function_privilege(
      'service_role',
      'atum.record_memory_disclosure_evidence(uuid,uuid,bytea,text,timestamptz)',
      'EXECUTE'
    );
")

if [[ "$r4_dormancy_snapshot" != "0|0|0|0|f|f|f|f|f|f" ]]; then
  printf 'R4 dormancy, attribution, or privilege posture is unsafe: %s\n' \
    "$r4_dormancy_snapshot" >&2
  exit 1
fi

r4_processing_result=$(docker exec "$probe_db_container" psql -At -U postgres -d postgres -c "
  select atum.persist_specialist_turn_reply(
    job.id,
    job.lease_token,
    '28000000-0000-4000-8000-000000000907'::uuid,
    'completed after dormant R4 upgrade',
    null,
    '[]'::jsonb
  ) ->> 'state'
  from atum.specialist_turn_jobs job
  where job.source_message_id = '28000000-0000-4000-8000-000000000906'::uuid;
")

if [[ "$r4_processing_result" != "completed" ]]; then
  printf 'Pre-R4 processing context did not finalize identically (the 300s lease may have expired): %s\n' \
    "$r4_processing_result" >&2
  exit 1
fi

# P1 adds only empty control-plane tables and definer RPCs during upgrade. It
# must not manufacture proposals, devices, credentials, leases, or receipts
# from historical specialist jobs.
p1_before_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from auth.users),
    (select count(*) from atum.conversations),
    (select count(*) from atum.messages),
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.app_installations),
    (select count(*) from atum.memory_accesses);
")

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 29 && 10#$migration_version < 31 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

p1_after_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from auth.users),
    (select count(*) from atum.conversations),
    (select count(*) from atum.messages),
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.app_installations),
    (select count(*) from atum.memory_accesses);
")

if [[ "$p1_before_snapshot" != "$p1_after_snapshot" ]]; then
  printf 'P1 upgrade changed protected populated evidence.\nbefore=%s\nafter=%s\n' \
    "$p1_before_snapshot" "$p1_after_snapshot" >&2
  exit 1
fi

p1_dormancy_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.action_proposals),
    (select count(*) from atum.action_executions),
    (select count(*) from atum.action_receipts),
    (select count(*) from atum.device_pairings),
    (select count(*) from atum.device_installations),
    (select count(*) from atum.device_credentials),
    has_table_privilege('service_role','atum.action_proposals','INSERT'),
    has_table_privilege('service_role','atum.device_credentials','SELECT'),
    has_function_privilege('service_role','atum.create_action_proposal(uuid,jsonb,text,text,jsonb,jsonb)','EXECUTE'),
    has_function_privilege('service_role','atum.claim_device_execution(bytea,text,text[],text,uuid[])','EXECUTE');
")

if [[ "$p1_dormancy_snapshot" != "0|0|0|0|0|0|f|f|t|t" ]]; then
  printf 'P1 dormancy or privilege posture is unsafe: %s\n' "$p1_dormancy_snapshot" >&2
  exit 1
fi

# Advance to exact 0031 first. This proves the committed clean catalog fixture
# before reproducing the isolated-staging drift and makes the 0032 repair
# assertion attributable to 0032 alone rather than the later 0033-0037 batch.
cp "$repository_root/supabase/migrations/0031_repair_device_repairing.sql" \
  "$probe_root/supabase/migrations/0031_repair_device_repairing.sql"

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

require_affected_schema_fixture \
  "$repository_root/scripts/fixtures/staging-upgrade-affected-schema-0031-clean.txt" \
  "clean 0031"

require_0031_logical_restore_round_trip \
  "$repository_root/scripts/fixtures/staging-upgrade-affected-schema-0031-clean.txt"

# Create the historical shape that exposed 0038's unsafe repair: a protected,
# normal-sensitivity row attributed to the disabled legacy app. The existing
# provenance trigger correctly rejects a new disabled-source row, so the fixture
# transaction bypasses that trigger only while reconstructing history.
#
# First reproduce the exact isolated-staging 0030 drift at ledger 0031: the
# server-owned device_installations.capabilities column and its constraint are
# absent even though 0030 is recorded as applied.
docker exec "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres -c \
  'alter table atum.device_installations drop column capabilities;'

require_synthetic_capabilities_drift

cp "$repository_root/supabase/migrations/0032_device_transport_remediation.sql" \
  "$probe_root/supabase/migrations/0032_device_transport_remediation.sql"

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

require_affected_schema_fixture \
  "$repository_root/scripts/fixtures/staging-upgrade-affected-schema-0031-clean.txt" \
  "amended 0032 repair"

# Advance to the exact pre-P4 state, then create the historical shape that
# exposed 0038's unsafe repair: a protected, normal-sensitivity row attributed
# to the disabled legacy app. The existing provenance trigger correctly rejects
# a new disabled-source row, so the fixture transaction bypasses that trigger
# only while reconstructing history.
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 33 && 10#$migration_version < 38 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

capabilities_repair_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from information_schema.columns
      where table_schema = 'atum' and table_name = 'device_installations'
        and column_name = 'capabilities'),
    (select is_nullable from information_schema.columns
      where table_schema = 'atum' and table_name = 'device_installations'
        and column_name = 'capabilities'),
    (select column_default from information_schema.columns
      where table_schema = 'atum' and table_name = 'device_installations'
        and column_name = 'capabilities'),
    (select count(*) from pg_constraint
      where conrelid = 'atum.device_installations'::regclass
        and conname = 'device_installations_capabilities_check'
        and convalidated
        and pg_get_constraintdef(oid) = 'CHECK ((cardinality(capabilities) <= 256))');
")

if [[ "$capabilities_repair_snapshot" != "1|NO|ARRAY[]::text[]|1" ]]; then
  printf '0032 did not repair the isolated-staging capabilities drift: %s\n' \
    "$capabilities_repair_snapshot" >&2
  exit 1
fi

docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
begin;
alter table atum.memory_entries disable trigger memory_entries_enforce_provenance;
insert into atum.memory_entries (
  id, user_id, content, category, sensitivity, source_specialist,
  source_kind, source_date, source_app_id
) values
(
  '38000000-0000-4000-8000-000000000901'::uuid,
  (select id from auth.users where email = 'atum-alice@example.test'),
  'pre-P4 legacy sensitivity repair probe',
  'health',
  'normal',
  'legacy',
  'user_stated',
  current_date,
  '00000000-0000-4000-8000-000000000099'::uuid
),
(
  '38000000-0000-4000-8000-000000000902'::uuid,
  (select id from auth.users where email = 'atum-alice@example.test'),
  'pre-P4 normal non-protected sentinel',
  'career',
  'normal',
  'legacy',
  'inferred',
  current_date,
  '00000000-0000-4000-8000-000000000099'::uuid
),
(
  '38000000-0000-4000-8000-000000000903'::uuid,
  (select id from auth.users where email = 'atum-alice@example.test'),
  'pre-P4 sensitive non-protected sentinel',
  'career',
  'sensitive',
  'legacy',
  'inferred',
  current_date,
  '00000000-0000-4000-8000-000000000099'::uuid
);
alter table atum.memory_entries enable trigger memory_entries_enforce_provenance;
commit;
SQL

p4_before_count=$(docker exec "$probe_db_container" psql -At -U postgres -d postgres -c \
  "select count(*) from atum.memory_entries;")

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 38 && 10#$migration_version < 39 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

p4_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select sensitivity::text from atum.memory_entries
      where id = '38000000-0000-4000-8000-000000000901'::uuid),
    (select source_specialist from atum.memory_entries
      where id = '38000000-0000-4000-8000-000000000901'::uuid),
    (select category::text || ':' || sensitivity::text from atum.memory_entries
      where id = '38000000-0000-4000-8000-000000000902'::uuid),
    (select category::text || ':' || sensitivity::text from atum.memory_entries
      where id = '38000000-0000-4000-8000-000000000903'::uuid),
    (select status from atum.apps
      where id = '00000000-0000-4000-8000-000000000099'::uuid),
    (select count(*) from atum.memory_entries),
    (select count(*) from atum.memory_entries
      where category in ('health', 'concern', 'spiritual')
        and sensitivity <> 'sensitive');
")

if [[ "$p4_snapshot" != "sensitive|legacy|career:normal|career:sensitive|disabled|${p4_before_count}|0" ]]; then
  printf 'P4 populated sensitivity repair or legacy provenance maintenance is unsafe: %s\n' \
    "$p4_snapshot" >&2
  exit 1
fi

# Seed a real pre-P6 active device credential so 0039 must backfill only the
# additive agent scope while preserving the paired installation and every
# existing product row. P6 must not attribute the historical execution below;
# later P4A/Gate-6 migrations must leave their new authority tables empty.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
declare
  owner_id uuid := (select id from auth.users where email = 'atum-alice@example.test');
  pairing jsonb;
  grant_result jsonb;
begin
  perform atum.register_execution_request_signing_key(
    'current-lineage-upgrade-probe',
    'iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w'
  );
  pairing := atum.issue_device_pairing(
    owner_id,
    'Current-lineage upgrade probe',
    decode(repeat('91',32),'hex')
  );
  grant_result := atum.exchange_device_pairing(
    decode(repeat('91',32),'hex'),
    decode(repeat('92',32),'hex'),
    decode(repeat('93',32),'hex'),
    'Current-lineage upgrade probe',
    '0.7.10',
    'MacBookPro',
    '15.6',
    decode(repeat('94',32),'hex'),
    array[owner_id]
  );
  if pairing ->> 'pairing_id' is null or grant_result ->> 'installation_id' is null then
    raise exception 'current_lineage_device_fixture_failed';
  end if;
end;
$$;
SQL

current_before_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from auth.users),
    (select count(*) from atum.conversations),
    (select count(*) from atum.messages),
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.memory_entries),
    (select count(*) from atum.memory_accesses),
    (select count(*) from atum.action_executions),
    (select count(*) from atum.device_installations),
    (select count(*) from atum.device_credentials),
    (select scopes::text from atum.device_credentials
      where credential_digest=decode(repeat('93',32),'hex'));
")

current_device_fixture=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.device_installations
      where installation_nonce_digest=decode(repeat('92',32),'hex')),
    (select count(*) from atum.device_credentials
      where credential_digest=decode(repeat('93',32),'hex') and state='active'),
    (select scopes::text from atum.device_credentials
      where credential_digest=decode(repeat('93',32),'hex'));
")

if [[ "$current_device_fixture" != "1|1|{heartbeat,claim,renew,progress,settle}" ]]; then
  printf 'Pre-0039 device scope fixture is not the historical shape: %s\n' \
    "$current_device_fixture" >&2
  exit 1
fi

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 39 && 10#$migration_version < 40 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

p6_foundation_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select scopes::text from atum.device_credentials
      where credential_digest=decode(repeat('93',32),'hex')),
    (select count(*) from atum.agent_sessions),
    (select count(*) from atum.agent_session_leases),
    (select count(*) from atum.agent_session_events),
    has_table_privilege('service_role','atum.agent_sessions','SELECT');
")

if [[ "$p6_foundation_snapshot" != "{heartbeat,claim,renew,progress,settle,agent}|0|0|0|f" ]]; then
  printf '0039 scope backfill, dormancy, or privilege posture is unsafe: %s\n' \
    "$p6_foundation_snapshot" >&2
  exit 1
fi

post_0039_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from auth.users),
    (select count(*) from atum.conversations),
    (select count(*) from atum.messages),
    (select count(*) from atum.specialist_turn_jobs),
    (select count(*) from atum.memory_entries),
    (select count(*) from atum.memory_accesses),
    (select count(*) from atum.action_executions),
    (select count(*) from atum.device_installations),
    (select count(*) from atum.device_credentials),
    (select array_remove(scopes,'agent')::text from atum.device_credentials
      where credential_digest=decode(repeat('93',32),'hex'));
")

if [[ "$current_before_snapshot" != "$post_0039_snapshot" ]]; then
  printf '0039 changed protected populated evidence beyond the additive agent scope.\nbefore=%s\nafter=%s\n' \
    "$current_before_snapshot" "$post_0039_snapshot" >&2
  exit 1
fi

# Exercise the preserved device credential against a genuine pre-0040 action
# execution. Migration 0040 must add its agent-session binding as null rather
# than attributing this historical execution to newly created authority.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
declare
  owner_id uuid := (select id from auth.users where email = 'atum-alice@example.test');
  source_job_id uuid := (
    select id from atum.specialist_turn_jobs
    where source_message_id = '28000000-0000-4000-8000-000000000902'::uuid
  );
  proposal_result jsonb;
  probe_proposal_id uuid;
  execution_id uuid;
  claim_result jsonb;
begin
  insert into atum.app_version_action_capabilities (
    app_version_id, app_id, action_kind, action_domain, executor_kind, policy_expires_at
  ) values (
    '26000000-0000-4000-8000-000000000902'::uuid,
    '26000000-0000-4000-8000-000000000901'::uuid,
    'machine.repository.test', 'machine', 'device', now() + interval '1 day'
  );

  proposal_result := atum.create_action_proposal(
    source_job_id,
    jsonb_build_object(
      'action_id', 'current-lineage-device-action',
      'kind', 'machine.repository.test',
      'summary', 'Exercise the preserved device credential',
      'details', '[]'::jsonb,
      'params', jsonb_build_object('suite', 'upgrade-probe'),
      'risk', jsonb_build_object(
        'domain', 'machine', 'reversible', true, 'cancellable', true
      ),
      'expires_at', now() + interval '15 minutes'
    ),
    repeat('7',64), 'en', '[]'::jsonb, '[]'::jsonb
  );
  probe_proposal_id := (proposal_result ->> 'proposal_id')::uuid;
  if atum.decide_action_proposal(owner_id, probe_proposal_id, 'approve') ->> 'state' <> 'queued' then
    raise exception 'current_lineage_action_approval_failed';
  end if;

  select id into strict execution_id
  from atum.action_executions where proposal_id = probe_proposal_id;
  perform atum.store_execution_request_signature(
    execution_id,
    'current-lineage-upgrade-probe',
    (select execution_request::text from atum.action_executions where id = execution_id),
    repeat('A',86)
  );
  claim_result := atum.claim_device_execution(
    decode(repeat('93',32),'hex'),
    'current-lineage-boot',
    array['machine.repository.test'],
    '0.7.10',
    array[owner_id]
  );
  if claim_result ->> 'result' <> 'claimed'
      or (claim_result #>> '{execution,execution_id}')::uuid <> execution_id then
    raise exception 'current_lineage_device_claim_failed';
  end if;
end;
$$;
SQL

capture_current_lineage_snapshot() {
  docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from auth.users),
      (select count(*) from atum.conversations),
      (select count(*) from atum.messages),
      (select count(*) from atum.specialist_turn_jobs),
      (select count(*) from atum.memory_entries),
      (select count(*) from atum.memory_accesses),
      (select count(*) from atum.action_executions),
      (select count(*) from atum.action_executions
        where proposal_id in (
          select id from atum.action_proposals
          where action_id='current-lineage-device-action'
        ) and state='claimed'),
      (select count(*) from atum.device_installations),
      (select count(*) from atum.device_credentials),
      (select scopes::text from atum.device_credentials
        where credential_digest=decode(repeat('93',32),'hex'));
  "
}

p6_before_snapshot=$(capture_current_lineage_snapshot)

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 40 && 10#$migration_version < 42 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

p6_runtime_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.agent_sessions),
    (select count(*) from atum.agent_session_requests),
    (select count(*) from atum.agent_action_grants),
    (select count(*) from atum.agent_receipts),
    (select count(*) from atum.action_executions
      where proposal_id in (
        select id from atum.action_proposals
        where action_id='current-lineage-device-action'
      )),
    (select count(*) from atum.action_executions
      where proposal_id in (
        select id from atum.action_proposals
        where action_id='current-lineage-device-action'
      ) and agent_session_id is not null),
    has_table_privilege('service_role','atum.agent_action_grants','SELECT'),
    has_table_privilege('service_role','atum.agent_receipts','SELECT');
")

if [[ "$p6_runtime_snapshot" != "0|0|0|0|1|0|f|f" ]]; then
  printf '0040-0041 upgrade manufactured agent authority or weakened privileges: %s\n' \
    "$p6_runtime_snapshot" >&2
  exit 1
fi

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 42 && 10#$migration_version < 44 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

p4a_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    (select count(*) from atum.andy_canary_memory_decisions),
    has_table_privilege('service_role','atum.andy_canary_memory_decisions','SELECT'),
    has_table_privilege('service_role','atum.andy_canary_memory_decisions','INSERT');
")

if [[ "$p4a_snapshot" != "0|t|f" ]]; then
  printf '0042-0043 upgrade manufactured Andy decisions or weakened authority: %s\n' \
    "$p4a_snapshot" >&2
  exit 1
fi

p6_after_snapshot=$(capture_current_lineage_snapshot)
if [[ "$p6_before_snapshot" != "$p6_after_snapshot" ]]; then
  printf '0040-0043 changed protected populated evidence.\nbefore=%s\nafter=%s\n' \
    "$p6_before_snapshot" "$p6_after_snapshot" >&2
  exit 1
fi

# Leave a real populated specialist job in flight across the Gate-6 context
# projection rewrite. The post-0045 call must preserve provider-facing memory
# bytes and add one server-owned origin record for every disclosed entry.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
declare
  owner_id uuid := (select id from auth.users where email = 'atum-alice@example.test');
  context_job_id uuid;
  context_lease uuid;
  loaded_context jsonb;
begin
  insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
  values (
    '44000000-0000-4000-8000-000000000901'::uuid,
    '26000000-0000-4000-8000-000000000903'::uuid,
    'user', owner_id::text, 'Gate-6 populated context continuity'
  );
  select id, lease_token into strict context_job_id, context_lease
  from atum.claim_specialist_turn_job(
    '44000000-0000-4000-8000-000000000901'::uuid,
    'r2-upgrade-probe',
    300
  );
  loaded_context := atum.load_specialist_turn_context(context_job_id, context_lease);
  if loaded_context is null
      or jsonb_array_length(loaded_context -> 'shared_memory') = 0
      or not (loaded_context -> 'shared_memory') @> jsonb_build_array(jsonb_build_object(
        'entry_id', '28000000-0000-4000-8000-000000000901'::uuid
      )) then
    raise exception 'gate6_pre_upgrade_context_fixture_failed';
  end if;
end;
$$;
SQL

gate6_shared_memory_before=$(docker exec "$probe_db_container" psql -At -U postgres -d postgres -c "
  select (atum.load_specialist_turn_context(job.id, job.lease_token) -> 'shared_memory')::text
  from atum.specialist_turn_jobs job
  where job.source_message_id='44000000-0000-4000-8000-000000000901'::uuid;
")

# This is the exact protected baseline for the 0044-0045 rewrite, including
# the exercised historical action execution and the in-flight context job.
current_lineage_before_snapshot=$(capture_current_lineage_snapshot)

for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 44 && 10#$migration_version < 46 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

current_after_snapshot=$(capture_current_lineage_snapshot)

if [[ "$current_lineage_before_snapshot" != "$current_after_snapshot" ]]; then
  printf '0044-0045 changed protected populated evidence.\nbefore=%s\nafter=%s\n' \
    "$current_lineage_before_snapshot" "$current_after_snapshot" >&2
  exit 1
fi

applied_head=$(docker exec "$probe_db_container" psql -At -U postgres -d postgres -c \
  "select max(version) from supabase_migrations.schema_migrations;")
if [[ "$applied_head" != "0045" ]]; then
  printf 'Populated-upgrade 0045 boundary is stale: expected=0045 applied=%s.\n' \
    "$applied_head" >&2
  exit 1
fi

require_affected_schema_fixture \
  "$repository_root/scripts/fixtures/staging-upgrade-affected-schema-0045-clean.txt" \
  "clean 0045"

gate6_shared_memory_after=$(docker exec "$probe_db_container" psql -At -U postgres -d postgres -c "
  select (atum.load_specialist_turn_context(job.id, job.lease_token) -> 'shared_memory')::text
  from atum.specialist_turn_jobs job
  where job.source_message_id='44000000-0000-4000-8000-000000000901'::uuid;
")

if [[ "$gate6_shared_memory_before" != "$gate6_shared_memory_after" ]]; then
  printf '0044-0045 changed provider-facing shared-memory bytes.\nbefore=%s\nafter=%s\n' \
    "$gate6_shared_memory_before" "$gate6_shared_memory_after" >&2
  exit 1
fi

gate6_context_projection=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  with loaded as (
    select atum.load_specialist_turn_context(job.id, job.lease_token) as context
    from atum.specialist_turn_jobs job
    where job.source_message_id='44000000-0000-4000-8000-000000000901'::uuid
  )
  select
    jsonb_array_length(context -> 'shared_memory'),
    jsonb_array_length(context -> 'memory_origins'),
    not exists (
      select 1 from jsonb_array_elements(context -> 'memory_origins') origin
      where not (origin ? 'entry_id')
        or not (origin ? 'source_app_id')
        or not (origin ? 'source_app_name')
        or not (origin ? 'recorded_at')
        or jsonb_typeof(origin -> 'entry_id') <> 'string'
        or jsonb_typeof(origin -> 'source_app_id') <> 'string'
        or jsonb_typeof(origin -> 'source_app_name') <> 'string'
        or btrim(origin ->> 'source_app_name') = ''
        or jsonb_typeof(origin -> 'recorded_at') <> 'string'
    ),
    not exists (
      select 1 from jsonb_array_elements(context -> 'shared_memory') memory
      where not exists (
        select 1 from jsonb_array_elements(context -> 'memory_origins') origin
        where origin ->> 'entry_id' = memory ->> 'entry_id'
      )
    )
  from loaded;
")

gate6_shared_count=${gate6_context_projection%%|*}
if [[ "$gate6_context_projection" != "$gate6_shared_count|$gate6_shared_count|t|t" ||
      "$gate6_shared_count" == "0" ]]; then
  printf '0044-0045 memory-origin projection is incomplete: %s\n' \
    "$gate6_context_projection" >&2
  exit 1
fi

gate6_snapshot=$(docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
  select
    atum.safe_memory_origin_display_name('Moon', 'moon'),
    atum.safe_memory_origin_display_name(E'\\u200B', 'moon'),
    (select count(*) from atum.agent_sessions),
    (select count(*) from atum.agent_action_grants),
    (select count(*) from atum.agent_receipts),
    (select count(*) from atum.andy_canary_memory_decisions);
")

if [[ "$gate6_snapshot" != "Moon|moon|0|0|0|0" ]]; then
  printf '0044-0045 projection safety or current-lineage dormancy is unsafe: %s\n' \
    "$gate6_snapshot" >&2
  exit 1
fi

# Apply the local-messaging foundation only after the established 0045
# affected-schema and provider-context boundaries have been checked. The new
# migration may backfill its own server-owned version/sync ledgers, but it must
# not rewrite the protected authority evidence carried through the older line.
pre_0046_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 46 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

post_0046_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0046_snapshot" != "$post_0046_snapshot" ]]; then
  printf '0046 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0046_snapshot" "$post_0046_snapshot" >&2
  exit 1
fi

# Apply the account-membership foundation as a final dark upgrade. It must
# preserve the populated authority graph, seed no membership or identifier
# claim, and keep privileged implementations outside the exposed API schema.
pre_0047_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 47 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

post_0047_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0047_snapshot" != "$post_0047_snapshot" ]]; then
  printf '0047 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0047_snapshot" "$post_0047_snapshot" >&2
  exit 1
fi

# Add the Auth-deletion fence only after the dark membership foundation is in
# place. It must preserve all populated authority evidence and must not seed a
# membership while making retirement the sole path past Auth deletion.
pre_0048_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 48 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

post_0048_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0048_snapshot" != "$post_0048_snapshot" ]]; then
  printf '0048 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0048_snapshot" "$post_0048_snapshot" >&2
  exit 1
fi

# Add the self-only runtime fence and direct-operator retirement transaction.
# The migration must remain data-dark and preserve every older authority row.
pre_0049_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 49 )) ||
      [[ $migration_name == 20260813140707_secure_profile_birth_data_health.sql ]]; then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --local --workdir "$probe_root"

post_0049_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0049_snapshot" != "$post_0049_snapshot" ]]; then
  printf '0049 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0049_snapshot" "$post_0049_snapshot" >&2
  exit 1
fi

membership_foundation_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.account_memberships),
      (select count(*) from atum.account_membership_identifiers),
      has_schema_privilege('authenticated', 'atum_private', 'USAGE'),
      has_schema_privilege('service_role', 'atum_private', 'USAGE'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum'
          and procedure.prosecdef
          and procedure.proname in (
            'ensure_account_membership', 'resume_account_membership',
            'resolve_or_create_active_app_installation',
            'establish_active_app_account_link',
            'suspend_account_membership', 'retire_account_membership'
          )),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum_private'
          and procedure.prosecdef
          and procedure.proname in (
            'sync_account_membership', 'require_active_account_membership',
            'resolve_or_create_active_app_installation',
            'establish_active_app_account_link',
            'suspend_account_membership', 'retire_account_membership'
          )),
      exists(select 1 from pg_trigger
        where tgrelid = 'auth.users'::regclass
          and tgname = 'auth_users_require_account_membership_retirement'
          and not tgisinternal),
      has_function_privilege('authenticated',
        'atum.has_active_account_membership()', 'EXECUTE'),
      has_function_privilege('anon',
        'atum.has_active_account_membership()', 'EXECUTE'),
      has_function_privilege('service_role',
        'atum_private.operator_retire_and_delete_account_membership(uuid,uuid,text,text)',
        'EXECUTE'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum'
          and procedure.prosecdef
          and procedure.proname = 'has_active_account_membership'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum_private'
          and procedure.prosecdef
          and procedure.proname = 'operator_retire_and_delete_account_membership'),
      (select count(*) from atum_private.account_membership_runtime_settings),
      (select data_access_enforced
        from atum_private.account_membership_runtime_settings where singleton),
      has_table_privilege('authenticated',
        'atum_private.account_membership_runtime_settings', 'SELECT'),
      has_table_privilege('service_role',
        'atum_private.account_membership_runtime_settings', 'UPDATE'),
      (select count(*) from atum_private.account_membership_delete_receipts),
      has_table_privilege('authenticated',
        'atum_private.account_membership_delete_receipts', 'SELECT'),
      has_table_privilege('service_role',
        'atum_private.account_membership_delete_receipts', 'SELECT'),
      (select relrowsecurity from pg_class
        where oid = 'atum_private.account_membership_delete_receipts'::regclass),
      has_function_privilege('authenticated',
        'atum.account_membership_data_access_allowed()', 'EXECUTE'),
      has_function_privilege('service_role',
        'atum.account_membership_data_access_allowed()', 'EXECUTE'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum'
          and procedure.prosecdef
          and procedure.proname = 'account_membership_data_access_allowed'),
      (select count(*) from pg_policies
        where policyname = 'account_membership_active_data_fence'
          and schemaname in ('atum', 'realtime')),
      (select count(*) from pg_policies
        where policyname = 'account_membership_active_data_fence'
          and schemaname in ('atum', 'realtime')
          and permissive = 'RESTRICTIVE' and cmd = 'ALL'
          and roles = array['authenticated'::name]),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum'
          and procedure.proname in (
            'is_conversation_participant', 'can_use_conversation_live',
            'can_read_raw_conversation', 'can_read_raw_message',
            'can_receive_anonymous_live', 'can_receive_conversation_safety',
            'get_anonymous_conversation_presentations',
            'desktop_can_receive_sync', 'desktop_can_use_typing'
          )
          and pg_get_functiondef(procedure.oid)
            like '%account_membership_data_access_allowed%');
  ")
if [[ "$membership_foundation_snapshot" != "0|0|f|t|0|6|t|t|f|f|1|1|1|f|f|f|0|f|f|t|t|f|1|14|14|9" ]]; then
  printf '0047-0049 membership foundation is not dark or privilege-safe: %s\n' \
    "$membership_foundation_snapshot" >&2
  exit 1
fi

# Add the matched-account migration adapter only after the account-membership
# lifecycle is proven dark. It must preserve all older populated authority
# evidence, seed no candidate, expose no table access, and keep the operator
# rearm outside the service-role boundary.
pre_0050_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 50 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0050_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0050_snapshot" != "$post_0050_snapshot" ]]; then
  printf '0050 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0050_snapshot" "$post_0050_snapshot" >&2
  exit 1
fi

app_match_foundation_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.app_match_candidates),
      (select relrowsecurity from pg_class
        where oid = 'atum.app_match_candidates'::regclass),
      has_table_privilege('anon', 'atum.app_match_candidates', 'SELECT'),
      has_table_privilege('authenticated', 'atum.app_match_candidates', 'SELECT'),
      has_table_privilege('service_role', 'atum.app_match_candidates', 'SELECT'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum'
          and procedure.proname in (
            'begin_app_match_probe', 'record_app_match_probe',
            'app_match_candidate_for_user', 'dismiss_app_match_candidate',
            'complete_app_match_link'
          )),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum_private'
          and procedure.proname in (
            'begin_app_match_probe', 'record_app_match_probe',
            'app_match_candidate_for_user', 'rearm_app_match_candidate',
            'dismiss_app_match_candidate', 'complete_app_match_link'
          )),
      has_function_privilege('service_role',
        'atum_private.begin_app_match_probe(uuid,uuid,integer)', 'EXECUTE'),
      has_function_privilege('service_role',
        'atum_private.rearm_app_match_candidate(uuid,uuid,integer)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.begin_app_match_probe(uuid,uuid,integer)', 'EXECUTE'),
      has_function_privilege('service_role',
        'atum.begin_app_match_probe(uuid,uuid,integer)', 'EXECUTE'),
      (select pg_get_functiondef(procedure.oid) like '%app_match_candidates%'
        from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum_private'
          and procedure.proname = 'retire_account_membership');
  ")
if [[ "$app_match_foundation_snapshot" != "0|t|f|f|f|5|6|t|f|f|t|t" ]]; then
  printf '0050 app-match foundation is not empty, private, or retirement-safe: %s\n' \
    "$app_match_foundation_snapshot" >&2
  exit 1
fi

# Add the closed-beta access gate only after the app-match foundation is proven
# dark. It must preserve all older populated authority evidence, seed no
# allowlist row, keep both beta tables service-invisible behind RLS, and expose
# exactly the single authenticated-executable predicate.
pre_0051_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 51 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0051_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0051_snapshot" != "$post_0051_snapshot" ]]; then
  printf '0051 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0051_snapshot" "$post_0051_snapshot" >&2
  exit 1
fi

closed_beta_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum_private.beta_access_allowlist),
      (select relrowsecurity from pg_class
        where oid = 'atum_private.beta_access_settings'::regclass),
      (select relrowsecurity from pg_class
        where oid = 'atum_private.beta_access_allowlist'::regclass),
      has_table_privilege('anon', 'atum_private.beta_access_allowlist', 'SELECT'),
      has_table_privilege('authenticated', 'atum_private.beta_access_allowlist', 'SELECT'),
      has_function_privilege('authenticated', 'atum.has_beta_access()', 'EXECUTE'),
      has_function_privilege('anon', 'atum.has_beta_access()', 'EXECUTE');
  ")
if [[ "$closed_beta_snapshot" != "0|t|t|f|f|t|f" ]]; then
  printf '0051 closed-beta gate is not empty, private, or predicate-only: %s\n' \
    "$closed_beta_snapshot" >&2
  exit 1
fi

# Add the desktop wire metadata projection last. Unlike the dark foundations
# above it changes an already-live projection, so the assertion is behavioural:
# it must preserve older populated authority evidence, stay invisible to browser
# roles, project the three named render keys and nothing else, and add the
# metadata field to every message already in the populated database.
pre_0052_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 52 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0052_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0052_snapshot" != "$post_0052_snapshot" ]]; then
  printf '0052 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0052_snapshot" "$post_0052_snapshot" >&2
  exit 1
fi

desktop_metadata_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      has_function_privilege('service_role',
        'atum.desktop_message_metadata_json(jsonb)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.desktop_message_metadata_json(jsonb)', 'EXECUTE'),
      has_function_privilege('anon',
        'atum.desktop_message_metadata_json(jsonb)', 'EXECUTE'),
      atum.desktop_message_metadata_json('{}'::jsonb) is null,
      atum.desktop_message_metadata_json(
        jsonb_build_object('locale', 'vi', 'idempotency_key', 'abc')) is null,
      atum.desktop_message_metadata_json(jsonb_build_object(
        'specialist_dispatch', jsonb_build_object(
          'job_id', 'j', 'specialist', 'andy', 'state', 'failed', 'attempt', 2,
          'error_code', 'changed_during_turn', 'retry_generation', 3),
        'andy_memory', jsonb_build_object(
          'v', 1, 'outcome', 'supplied', 'used', true,
          'selected_entry_ids', jsonb_build_array('x')),
        'agent_session', jsonb_build_object(
          'session_id', 's', 'request_id', 'r', 'state', 'accepted',
          'lease_token', 't'),
        'handoff_packet_id', 'h'))
      = jsonb_build_object(
        'specialist_dispatch', jsonb_build_object(
          'specialist', 'andy', 'state', 'failed', 'error_code', 'changed_during_turn'),
        'andy_memory', jsonb_build_object('v', 1, 'outcome', 'supplied', 'used', true),
        'agent_session', jsonb_build_object(
          'session_id', 's', 'request_id', 'r', 'state', 'accepted')),
      (select count(*) from atum.messages message
        where atum.desktop_message_json(message.id) ? 'metadata')
        = (select count(*) from atum.messages),
      (select count(*) from atum.messages message,
        lateral jsonb_each(
          case when jsonb_typeof(atum.desktop_message_json(message.id) -> 'metadata') = 'object'
            then atum.desktop_message_json(message.id) -> 'metadata'
            else '{}'::jsonb end) entry
        where entry.key not in ('specialist_dispatch', 'andy_memory', 'agent_session')) = 0;
  ")
if [[ "$desktop_metadata_snapshot" != "t|f|f|t|t|t|t|t" ]]; then
  printf '0052 desktop metadata projection is not server-owned or leaks a key: %s\n' \
    "$desktop_metadata_snapshot" >&2
  exit 1
fi

# Add the claims foundation last. It introduces the app-first linking state
# machine, so the assertion is that it lands dark: no claim, no registered
# return URI, no lifecycle event, invisible to browser roles, and with every
# claim authority function reachable only by the service runtime.
pre_0053_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 53 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0053_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0053_snapshot" != "$post_0053_snapshot" ]]; then
  printf '0053 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0053_snapshot" "$post_0053_snapshot" >&2
  exit 1
fi

app_claims_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.app_claims),
      (select count(*) from atum.app_claim_return_uris),
      (select count(*) from atum.app_claim_lifecycle_outbox),
      (select count(*) from atum.app_claim_idempotency),
      has_table_privilege('authenticated', 'atum.app_claims', 'SELECT'),
      has_table_privilege('anon', 'atum.app_claims', 'SELECT'),
      has_table_privilege('service_role', 'atum.app_claims', 'SELECT'),
      has_function_privilege('service_role',
        'atum.redeem_app_claim(uuid,uuid,text,text)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.redeem_app_claim(uuid,uuid,text,text)', 'EXECUTE'),
      has_function_privilege('anon', 'atum.inspect_app_claim(text)', 'EXECUTE'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname in ('atum', 'atum_private')
          and procedure.proname in (
            'create_app_claim', 'inspect_app_claim', 'redeem_app_claim',
            'revoke_app_claim', 'expire_app_claims', 'linked_app_subject',
            'observe_app_claim_expiry')
          and not coalesce(procedure.proconfig @> array['search_path=\"\"'], false));
  ")
if [[ "$app_claims_snapshot" != "0|0|0|0|f|f|f|t|f|f|0" ]]; then
  printf '0053 claims foundation is not empty, private, or search-path pinned: %s\n' \
    "$app_claims_snapshot" >&2
  exit 1
fi

# 0054 widens the inbound credential scope allowlist by exactly two names so the
# 0053 claim routes can be provisioned at all. The assertion is that it is a
# vocabulary change and nothing more: the guard and its trigger survive the
# replacement, the runtime still cannot call the guard, both claims scopes and
# all three original inbound scopes are now storable, an invented scope is still
# refused, and the migration mints no claims-scoped credential on populated data.
pre_0054_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 54 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0054_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0054_snapshot" != "$post_0054_snapshot" ]]; then
  printf '0054 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0054_snapshot" "$post_0054_snapshot" >&2
  exit 1
fi

# A storability probe rather than a text match: each candidate scope array is
# inserted inside a plpgsql subtransaction that always rolls back, so the guard
# is exercised on the populated database without leaving a row, an app, or a
# trust event behind.
claims_scope_snapshot=$(docker exec -i "$probe_db_container" \
  psql -qAt -F '|' -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
create function pg_temp.probe_scope_is_storable(candidate text[])
returns boolean
language plpgsql
as $probe$
begin
  begin
    insert into atum.apps (id, slug, display_name, verification_tier)
    values (
      '54000000-0000-4000-8000-0000000000ff', 'populated-scope-probe',
      'Populated Scope Probe', 'unverified'
    );
    insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-0000000000ff', 'app_to_platform',
      md5(random()::text) || md5(random()::text), candidate
    );
    raise exception using message = 'atum_probe_rollback';
  exception
    when others then
      return sqlerrm = 'atum_probe_rollback';
  end;
end;
$probe$;

select
  to_regprocedure('atum.guard_app_service_credential()') is not null,
  has_function_privilege('service_role',
    'atum.guard_app_service_credential()', 'EXECUTE'),
  (select count(*) from pg_trigger trigger_entry
    where trigger_entry.tgrelid = 'atum.app_service_credentials'::regclass
      and trigger_entry.tgname = 'app_service_credentials_guard'
      and not trigger_entry.tgisinternal),
  (select count(*) from atum.app_service_credentials credential
    where credential.scopes && array[
      'identity.claim.create', 'identity.claim.revoke']::text[]),
  pg_temp.probe_scope_is_storable(array['identity.claim.create']),
  pg_temp.probe_scope_is_storable(array['identity.claim.revoke']),
  pg_temp.probe_scope_is_storable(
    array['messages.write', 'memory.write', 'conversations.write']),
  pg_temp.probe_scope_is_storable(array['identity.claim.mint']);
SQL
)
if [[ "$claims_scope_snapshot" != "t|f|1|0|t|t|t|f" ]]; then
  printf '0054 credential scope allowlist is not the expected vocabulary: %s\n' \
    "$claims_scope_snapshot" >&2
  exit 1
fi

# Add the generic lifecycle delivery authority after the claims scope vocabulary.
# It must land dark on a populated database: no endpoint, key, receipt, or dead
# letter is fabricated, no existing claim event is made deliverable, and the
# browser roles receive no table authority. The isolated signer role exists but
# cannot log in; key registration remains operator-only.
pre_0055_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 55 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0055_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0055_snapshot" != "$post_0055_snapshot" ]]; then
  printf '0055 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0055_snapshot" "$post_0055_snapshot" >&2
  exit 1
fi

lifecycle_authority_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.app_lifecycle_signing_keys),
      (select count(*) from atum.app_lifecycle_endpoints),
      (select count(*) from atum.app_lifecycle_delivery_receipts),
      (select count(*) from atum.app_lifecycle_dead_letters),
      (select count(*) from atum.app_claim_lifecycle_outbox
        where payload_utf8 is not null or signature is not null),
      has_table_privilege('authenticated', 'atum.app_lifecycle_endpoints', 'SELECT'),
      has_table_privilege('anon', 'atum.app_lifecycle_endpoints', 'SELECT'),
      has_function_privilege('service_role',
        'atum.register_app_lifecycle_signing_key(text,text,integer)', 'EXECUTE'),
      (select rolcanlogin from pg_roles
        where rolname = 'atum_lifecycle_signing_authority');
  ")
if [[ "$lifecycle_authority_snapshot" != "0|0|0|0|0|f|f|f|f" ]]; then
  printf '0055 lifecycle authority is not dark or least-privileged: %s\n' \
    "$lifecycle_authority_snapshot" >&2
  exit 1
fi

# Seed the two upgrade cases that 0058 must classify rather than infer from an
# empty database: an operator-created active link with no provider claim, and
# one pending v1 claim delivery behind an enabled v1 receiver.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
declare
  founder_id uuid := (select id from auth.users where email = 'atum-alice@example.test');
  claimant_id uuid := (select id from auth.users where email = 'atum-bob@example.test');
  founder_installation uuid;
  claimant_claim uuid;
begin
  insert into atum.apps (id, slug, display_name, verification_tier)
  values (
    '58000000-0000-4000-8000-000000000010',
    'lifecycle-v1-upgrade-probe', 'Lifecycle v1 Upgrade Probe', 'unverified'
  );
  insert into atum.app_versions (
    id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
    manifest_digest, config_digest, status, conformance_status,
    conformance_evidence_digest
  ) values (
    '58000000-0000-4000-8000-000000000011',
    '58000000-0000-4000-8000-000000000010',
    '1.0.0', 'remote', 'https://moon-upgrade.example', 0,
    repeat('a', 64), repeat('b', 64), 'approved', 'passed', repeat('c', 64)
  );
  update atum.apps
  set active_version_id = '58000000-0000-4000-8000-000000000011', status = 'active'
  where id = '58000000-0000-4000-8000-000000000010';

  perform atum.ensure_account_membership(founder_id, decode(repeat('d1', 32), 'hex'), null, 1);
  perform atum.ensure_account_membership(claimant_id, decode(repeat('d2', 32), 'hex'), null, 1);

  select installation_id into strict founder_installation
  from atum_private.resolve_or_create_active_app_installation(
    '58000000-0000-4000-8000-000000000010', founder_id
  );
  perform atum_private.establish_active_app_account_link(
    '58000000-0000-4000-8000-000000000010', founder_id, founder_installation,
    (select subject_token from atum.app_subjects
      where app_id = '58000000-0000-4000-8000-000000000010' and user_id = founder_id),
    '58000000-0000-4000-8000-000000000011', repeat('F', 43),
    'populated-upgrade-founder-link'
  );

  insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
  values (
    '58000000-0000-4000-8000-000000000010',
    '58000000-0000-4000-8000-000000000011',
    'https://moon-upgrade.example/linked'
  );
  claimant_claim := (atum.create_app_claim(
    '58000000-0000-4000-8000-000000000010',
    '58000000-0000-4000-8000-000000000011', repeat('C', 43),
    'populated-upgrade-create', 600,
    'https://moon-upgrade.example/linked', repeat('1', 64), repeat('2', 64)
  ) ->> 'claim_id')::uuid;
  perform atum.redeem_app_claim(
    claimant_claim, claimant_id, 'populated-upgrade-redeem', repeat('3', 64)
  );

  insert into atum.app_service_credentials (
    id, app_id, direction, secret_hash, scopes
  ) values (
    '58000000-0000-4000-8000-000000000021',
    '58000000-0000-4000-8000-000000000010',
    'platform_to_app', repeat('8', 64), array['lifecycle.deliver']
  );
  insert into atum.app_lifecycle_endpoints (
    app_id, app_version_id, issuer, audience, delivery_url, credential_id, enabled
  ) values (
    '58000000-0000-4000-8000-000000000010',
    '58000000-0000-4000-8000-000000000011',
    'https://atum-upgrade.example', 'https://moon-upgrade.example',
    'https://moon-upgrade.example/api/atum/lifecycle',
    '58000000-0000-4000-8000-000000000021', true
  );
  perform atum.register_app_lifecycle_signing_key(
    'populated-upgrade-key',
    'A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg', 3600
  );
end;
$$;
SQL

# Add the append-only commercial shadow ledger. It must not fabricate a run on
# populated data, expose its table to any API role, or make its recorder
# callable by a browser role. Only service authority may record sanitized usage.
pre_0056_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 56 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0056_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0056_snapshot" != "$post_0056_snapshot" ]]; then
  printf '0056 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0056_snapshot" "$post_0056_snapshot" >&2
  exit 1
fi

commercial_shadow_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.commercial_shadow_runs),
      has_table_privilege('authenticated', 'atum.commercial_shadow_runs', 'SELECT'),
      has_table_privilege('anon', 'atum.commercial_shadow_runs', 'SELECT'),
      has_table_privilege('service_role', 'atum.commercial_shadow_runs', 'SELECT'),
      has_function_privilege('service_role',
        'atum.record_commercial_shadow_run(jsonb)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.record_commercial_shadow_run(jsonb)', 'EXECUTE'),
      (select count(*) from pg_trigger trigger_entry
        where trigger_entry.tgrelid = 'atum.commercial_shadow_runs'::regclass
          and trigger_entry.tgname = 'commercial_shadow_runs_append_only'
          and not trigger_entry.tgisinternal),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum'
          and procedure.proname = 'record_commercial_shadow_run'
          and not coalesce(procedure.proconfig @> array['search_path=\"\"'], false));
  ")
if [[ "$commercial_shadow_snapshot" != "0|f|f|f|t|f|1|0" ]]; then
  printf '0056 commercial shadow authority is not empty, private, append-only, or search-path pinned: %s\n' \
    "$commercial_shadow_snapshot" >&2
  exit 1
fi

# Add the owner-only managed-model control plane. Its singleton configuration
# is intentional, but it must arrive blocked and unowned, with no allowance,
# reservation, claim, attempt, or event fabricated on populated data.
pre_0057_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 57 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0057_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0057_snapshot" != "$post_0057_snapshot" ]]; then
  printf '0057 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0057_snapshot" "$post_0057_snapshot" >&2
  exit 1
fi

owner_managed_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.owner_managed_model_control
        where singleton and not dispatch_enabled and owner_subject_id is null),
      (select count(*) from atum.owner_managed_grants),
      (select count(*) from atum.owner_managed_reservations),
      (select count(*) from atum.owner_managed_dispatch_claims),
      (select count(*) from atum.owner_managed_provider_attempts),
      (select count(*) from atum.owner_managed_allowance_events),
      (select count(*) from atum.owner_managed_control_events),
      has_table_privilege('authenticated', 'atum.owner_managed_model_control', 'SELECT'),
      has_table_privilege('anon', 'atum.owner_managed_grants', 'SELECT'),
      has_table_privilege('service_role', 'atum.owner_managed_reservations', 'SELECT'),
      has_function_privilege('authenticated',
        'atum.owner_managed_access_state()', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.configure_owner_managed_access(uuid,text)', 'EXECUTE'),
      has_function_privilege('service_role',
        'atum.configure_owner_managed_access(uuid,text)', 'EXECUTE'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum'
          and procedure.proname like '%owner_managed%'
          and not coalesce(procedure.proconfig @> array['search_path=\"\"'], false));
  ")
if [[ "$owner_managed_snapshot" != "1|0|0|0|0|0|0|f|f|f|t|f|t|0" ]]; then
  printf '0057 owner-managed authority is not blocked, empty, private, or search-path pinned: %s\n' \
    "$owner_managed_snapshot" >&2
  exit 1
fi

# Extend the existing lifecycle queue in place. Populated v1 rows retain their
# frozen profile and the migration must not fabricate provider transitions.
pre_0058_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 58 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0058_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0058_snapshot" != "$post_0058_snapshot" ]]; then
  printf '0058 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0058_snapshot" "$post_0058_snapshot" >&2
  exit 1
fi

lifecycle_v2_upgrade_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.app_claim_lifecycle_outbox
        where event_type = 'link.unlinked'),
      (select count(*) from atum.app_claim_lifecycle_outbox
        where wire_profile <> 'atum.app-lifecycle/1'),
      (select count(*) from atum.app_lifecycle_endpoints
        where accepted_profiles <> array['atum.app-lifecycle/1']::text[]),
      (select installation.link_epoch from atum.app_installations installation
        join auth.users user_entry on user_entry.id = installation.user_id
        where installation.app_id = '58000000-0000-4000-8000-000000000010'
          and user_entry.email = 'atum-alice@example.test'),
      (atum.app_link_state(
        (select id from auth.users where email = 'atum-alice@example.test'),
        '58000000-0000-4000-8000-000000000010') ->> 'reason'),
      (select installation.link_epoch from atum.app_installations installation
        join auth.users user_entry on user_entry.id = installation.user_id
        where installation.app_id = '58000000-0000-4000-8000-000000000010'
          and user_entry.email = 'atum-bob@example.test'),
      (atum.app_link_state(
        (select id from auth.users where email = 'atum-bob@example.test'),
        '58000000-0000-4000-8000-000000000010') ->> 'state');
  ")
if [[ "$lifecycle_v2_upgrade_snapshot" != "0|0|0|0|authority_not_claimed|1|linked" ]]; then
  printf '0058 fabricated lifecycle-v2 exposure on populated data: %s\n' \
    "$lifecycle_v2_upgrade_snapshot" >&2
  exit 1
fi

# The exact pending v1 row must still cross preparation, signature storage, and
# delivery leasing after 0058. This is the compatibility bridge while a
# receiver is deployed and explicitly opted into v2 for future transitions.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
declare
  prepared jsonb;
  leased jsonb;
begin
  prepared := atum.prepare_next_app_lifecycle_envelope('populated-upgrade-key');
  if prepared is null
     or prepared ->> 'profile' <> 'atum.app-lifecycle/1'
     or (prepared ->> 'payload_utf8')::jsonb ->> 'profile' <> 'atum.app-lifecycle/1' then
    raise exception 'populated_upgrade_v1_prepare_failed';
  end if;
  perform atum.store_app_lifecycle_signature(
    (prepared ->> 'outbox_id')::uuid, 'populated-upgrade-key',
    prepared ->> 'payload_utf8', repeat('A', 86)
  );
  leased := atum.claim_app_lifecycle_delivery(60);
  if leased is null
     or leased #>> '{wire,profile}' <> 'atum.app-lifecycle/1'
     or (leased #>> '{wire,event_id}') <> (prepared ->> 'event_id') then
    raise exception 'populated_upgrade_v1_lease_failed';
  end if;
end;
$$;
SQL

# Add only the service-owned, read-side return projection after lifecycle v2.
# It must preserve every populated row and expose no direct browser authority.
pre_0059_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 59 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0059_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0059_snapshot" != "$post_0059_snapshot" ]]; then
  printf '0059 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0059_snapshot" "$post_0059_snapshot" >&2
  exit 1
fi

claim_return_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      has_function_privilege('service_role',
        'atum.redeemed_app_claim_return_uri(uuid,uuid)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.redeemed_app_claim_return_uri(uuid,uuid)', 'EXECUTE'),
      has_function_privilege('anon',
        'atum.redeemed_app_claim_return_uri(uuid,uuid)', 'EXECUTE'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname in ('atum','atum_private')
          and procedure.proname = 'redeemed_app_claim_return_uri'
          and not coalesce(procedure.proconfig @> array['search_path=\"\"'], false));
  ")
if [[ "$claim_return_snapshot" != "t|f|f|0" ]]; then
  printf '0059 return projection is not service-only and search-path pinned: %s\n' \
    "$claim_return_snapshot" >&2
  exit 1
fi

# Stage one artifact-v0 row before the desktop contract exists. Migration 0060
# must preserve it, keep the unsafe reference out of the desktop projection,
# allow unrelated metadata maintenance, and reject any attempted unsafe
# resource-ref replacement.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
update atum.messages
set metadata = metadata || '{"resource_refs":[{"kind":"artifact","resource_id":"../legacy",
  "type":"file","title":"Legacy","status":"ready"}]}'::jsonb
where id = '31000000-0000-4000-8000-000000000001'::uuid;
SQL

pre_0060_snapshot=$(capture_current_lineage_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version == 60 )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_0060_snapshot=$(capture_current_lineage_snapshot)
if [[ "$pre_0060_snapshot" != "$post_0060_snapshot" ]]; then
  printf '0060 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0060_snapshot" "$post_0060_snapshot" >&2
  exit 1
fi
artifact_contract_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.messages
        where id = '31000000-0000-4000-8000-000000000001'::uuid),
      (select metadata #>> '{resource_refs,0,resource_id}' from atum.messages
        where id = '31000000-0000-4000-8000-000000000001'::uuid),
      atum.desktop_message_json('31000000-0000-4000-8000-000000000001'::uuid)
        #> '{metadata,resource_refs}' is null,
      has_function_privilege('service_role',
        'atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)', 'EXECUTE'),
      has_function_privilege('anon',
        'atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)', 'EXECUTE'),
      exists (
        select 1 from pg_trigger trigger_entry
        where trigger_entry.tgrelid = 'atum.messages'::regclass
          and trigger_entry.tgname = 'messages_require_url_free_resource_refs'
          and trigger_entry.tgenabled = 'O'
      ),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum'
          and procedure.proname in ('desktop_resource_refs_json',
            'require_url_free_resource_refs', 'resolve_desktop_artifact_ref')
          and not coalesce(procedure.proconfig @> array['search_path=\"\"'], false));
  ")
if [[ "$artifact_contract_snapshot" != "1|../legacy|t|t|f|f|t|0" ]]; then
  printf '0060 artifact contract is not preserved, fail-closed, private, or search-path pinned: %s\n' \
    "$artifact_contract_snapshot" >&2
  exit 1
fi

docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
update atum.messages
set metadata = metadata || '{"specialist_dispatch":{"state":"complete"}}'::jsonb
where id = '31000000-0000-4000-8000-000000000001'::uuid;

do $$
begin
  begin
    update atum.messages
    set metadata = pg_catalog.jsonb_set(
      metadata, '{resource_refs,0,resource_id}', '"../changed"'::jsonb
    )
    where id = '31000000-0000-4000-8000-000000000001'::uuid;
    raise exception 'populated_upgrade_unsafe_resource_ref_was_accepted';
  exception when sqlstate '22023' then
    if sqlerrm <> 'invalid_resource_refs' then raise; end if;
  end;
end;
$$;

update atum.messages
set metadata = metadata - 'resource_refs' - 'specialist_dispatch'
where id = '31000000-0000-4000-8000-000000000001'::uuid;
SQL

# Capture each pre-existing registry row before migrations may add new apps.
# The post-upgrade verifier uses these exact IDs and values, so deleting or
# mutating an old row cannot disappear behind an allowed candidate filter.
capture_populated_app_rows() {
  docker exec "$probe_db_container" psql -XAt -U postgres -d postgres -c "
    select coalesce(jsonb_agg(jsonb_build_object(
      'id',id,'slug',slug,'display_name',display_name,'verification_tier',verification_tier,
      'status',status,'active_version_id',active_version_id,'disabled_at',disabled_at,
      'disabled_reason',disabled_reason,'created_at',created_at,'updated_at',updated_at
    ) order by id),'[]'::jsonb)
    from atum.apps;
  "
}

# Capture populated claim/link/install/member authority independently of the
# app registry. The lifecycle fixture above guarantees this is non-vacuous: it
# has two redeemed claims and two active links before 0061 is applied.
capture_app_link_authority_snapshot() {
  docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.app_claims),
      (select string_agg(id::text || ':' || status || ':' || coalesce(redeemed_user_id::text, ''), ',' order by id)
        from atum.app_claims),
      (select count(*) from atum.app_account_links),
      (select string_agg(id::text || ':' || authority_state || ':' || installation_id::text, ',' order by id)
        from atum.app_account_links),
      (select count(*) from atum.app_installations),
      (select count(*) from atum.app_subjects),
      (select count(*) from atum.app_claim_idempotency),
      (select count(*) from atum.app_claim_lifecycle_outbox),
      (select count(*) from atum.account_memberships);
  "
}

capture_owner_managed_issuance_snapshot() {
  docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.owner_managed_grants),
      (select coalesce(string_agg(id::text || ':' || subject_id::text || ':' ||
        issued_microcredits::text || ':' || status, ',' order by id), '')
        from atum.owner_managed_grants),
      (select count(*) from atum.owner_managed_allowance_events),
      (select coalesce(string_agg(id::text || ':' || grant_id::text || ':' || event_type || ':' ||
        issued_delta::text || ':' || settled_delta::text || ':' || held_delta::text,
        ',' order by id), '') from atum.owner_managed_allowance_events);
  "
}

capture_handle_snapshot() {
  docker exec "$probe_db_container" psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.handles),
      (select coalesce(string_agg(user_id::text || ':' || handle || ':' || display_name || ':' ||
        coalesce(assistant_name, '<null>') || ':' || assistant_naming_state,
        ',' order by user_id), '') from atum.handles);
  "
}

# Add the initiating-account binding authority, managed-model catalog,
# single-consent authority, dark member-disconnect authority, attempt
# observability authority, public-shape managed starter allowance, and public
# reconnect completion authority, open-gate issuance controls, and identity
# handle rename authority, durable mention authority, the dark hosted document
# broker registry, social contract, S7.3 P2P lifecycle projection, managed
# reservation recovery, managed turn budget by allowance, desktop identity
# profile, desktop identity avatar, the dark app-launch authority, its active-member policy, and its eligibility set last.
# They must preserve existing link/claim state, default every existing app to
# optional enforcement, and create no live initiation or billing rows during
# migration.
# Compare every pre-existing conversation field, especially updated_at; adding
# kind must not reorder the user's legacy roster or rewrite identity/state.
capture_legacy_conversation_rows() {
  docker exec "$probe_db_container" psql -XAt -v ON_ERROR_STOP=1 -U postgres -d postgres -c "
    select md5(coalesce(jsonb_agg(to_jsonb(c) - 'kind' - 'title' - 'retired_at' - 'group_revision' - 'context_mode' - 'audience_revision' - 'advisory_context_revision' - 'last_shared_order' order by id)::text, '[]'))
    from atum.conversations c;
  "
}
pre_group_conversation_rows=$(capture_legacy_conversation_rows)
pre_0061_snapshot=$(capture_current_lineage_snapshot)
pre_0061_app_rows=$(capture_populated_app_rows)
pre_0061_link_snapshot=$(capture_app_link_authority_snapshot)
pre_0068_issuance_snapshot=$(capture_owner_managed_issuance_snapshot)
pre_0069_handle_snapshot=$(capture_handle_snapshot)
for migration in "$repository_root"/supabase/migrations/*.sql; do
  migration_name=$(basename "$migration")
  migration_version=${migration_name%%_*}
  if (( 10#$migration_version >= 61 && 10#$migration_version <= 10#$lineage_head )); then
    cp "$migration" "$probe_root/supabase/migrations/$migration_name"
  fi
done

pnpm --dir "$repository_root" exec supabase migration up \
  --include-all --local --workdir "$probe_root"

post_group_conversation_rows=$(capture_legacy_conversation_rows)
if [[ "$pre_group_conversation_rows" != "$post_group_conversation_rows" ]]; then
  printf 'Group kind backfill changed a legacy conversation field or roster timestamp.\n' >&2
  exit 1
fi
group_backfill_invalid=$(docker exec "$probe_db_container" psql -XAt -v ON_ERROR_STOP=1 -U postgres -d postgres -c "
  select count(*) from atum.conversations where kind is distinct from
    (case when specialist is null then 'direct' else 'specialist' end)::atum.conversation_kind
    or title is not null or retired_at is not null or group_revision <> 1
    or context_mode <> 'ordinary'::atum.conversation_context_mode
    or audience_revision <> 1 or advisory_context_revision <> 1 or last_shared_order <> 0;
")
if [[ "$group_backfill_invalid" != "0" ]]; then
  printf 'Legacy conversation kind backfill is incomplete or changed room state.\n' >&2
  exit 1
fi
shared_backfill_invalid=$(docker exec "$probe_db_container" psql -XAt -v ON_ERROR_STOP=1 -U postgres -d postgres -c "
  select (select count(*) from atum_private.group_runtime_settings where shared_agents_enabled)
    + (select count(*) from atum.assistants where shared_device_id is not null or shared_persona_revision <> 0)
    + (select count(*) from atum.owner_managed_reservations where shared_job_id is not null);
")
if [[ "$shared_backfill_invalid" != "0" ]]; then
  printf 'Shared migration enabled execution or fabricated persona/financial bindings.\n' >&2
  exit 1
fi
printf 'GROUP_POPULATED_BACKFILL_OK legacy_fields_preserved=true advisory_defaults_preserved=true shared_defaults_dark=true\n'
connection_backfill_invalid=$(docker exec "$probe_db_container" psql -XAt -v ON_ERROR_STOP=1 -U postgres -d postgres -c "
  select (select count(*) from atum.apps where connection_required)
    + (select count(*) from atum.specialist_turn_jobs where identity_link_epoch is not null)
    + (select count(*) from atum.private_advisory_turn_jobs where invocation_installation_id is not null or invocation_link_epoch is not null);
")
if [[ "$connection_backfill_invalid" != "0" ]]; then
  printf 'Explicit connection migration activated a policy or invented historical invocation authority.\n' >&2
  exit 1
fi
printf 'APP_CONNECTION_POPULATED_BACKFILL_OK policy_disabled=true historical_epochs_unbound=true\n'
app_registry_preservation=$(docker exec -i "$probe_db_container" \
  psql -qXAt -v ON_ERROR_STOP=1 -v "app_baseline=$pre_0061_app_rows" -U postgres -d postgres \
  < "$repository_root/scripts/sql/verify-populated-upgrade-app-preservation.sql")
if [[ "$app_registry_preservation" != \
      "APP_REGISTRY_POPULATED_UPGRADE_OK preexisting_rows_preserved=true moon_metadata_backfill=verified skinexa_candidate_inert=true" ]]; then
  printf 'Populated app-registry verifier returned unexpected evidence: %s\n' \
    "$app_registry_preservation" >&2
  exit 1
fi
printf '%s\n' "$app_registry_preservation"
post_0061_snapshot=$(capture_current_lineage_snapshot)
post_0061_link_snapshot=$(capture_app_link_authority_snapshot)
post_0068_issuance_snapshot=$(capture_owner_managed_issuance_snapshot)
post_0069_handle_snapshot=$(capture_handle_snapshot)
if [[ "$pre_0061_snapshot" != "$post_0061_snapshot" ]]; then
  printf '0061-0113 changed protected populated authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0061_snapshot" "$post_0061_snapshot" >&2
  exit 1
fi
if [[ "$pre_0061_link_snapshot" != "$post_0061_link_snapshot" ]]; then
  printf '0061-0113 changed populated link/claim/install/member authority evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0061_link_snapshot" "$post_0061_link_snapshot" >&2
  exit 1
fi
if [[ "$pre_0068_issuance_snapshot" != "$post_0068_issuance_snapshot" ]]; then
  printf '0068 changed historical populated grant or allowance evidence.\nbefore=%s\nafter=%s\n' \
    "$pre_0068_issuance_snapshot" "$post_0068_issuance_snapshot" >&2
  exit 1
fi
if [[ "$pre_0069_handle_snapshot" != "$post_0069_handle_snapshot" ]]; then
  printf '0069 changed populated handle rows during upgrade.\nbefore=%s\nafter=%s\n' \
    "$pre_0069_handle_snapshot" "$post_0069_handle_snapshot" >&2
  exit 1
fi

p2p_history_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.p2p_history_records
        where record_kind = 'message'
          and record_id = '31000000-0000-4000-8000-000000000001'::uuid),
      (select lifecycle from atum.p2p_history_records
        where record_kind = 'message'
          and record_id = '31000000-0000-4000-8000-000000000001'::uuid),
      (select payload ->> 'content' from atum.p2p_history_records
        where record_kind = 'message'
          and record_id = '31000000-0000-4000-8000-000000000001'::uuid),
      (select count(*) > 0 from atum.p2p_history_change_ledger
        where record_kind = 'message'
          and record_id = '31000000-0000-4000-8000-000000000001'::uuid),
      has_table_privilege('authenticated', 'atum.p2p_history_records', 'SELECT'),
      has_function_privilege('service_role',
        'atum.desktop_p2p_history_sync_v1(uuid,uuid,uuid,integer)', 'EXECUTE');
  ")
if [[ "$p2p_history_snapshot" != "0|||f|f|t" ]]; then
  printf '0074 unexpectedly ran backfill or exposed the projection: %s\n' \
    "$p2p_history_snapshot" >&2
  exit 1
fi

backfill_converged=false
for ((backfill_call = 1; backfill_call <= 10000; backfill_call++)); do
  backfill_count=$(docker exec "$probe_db_container" psql -At -v ON_ERROR_STOP=1 \
    -U postgres -d postgres -c "select atum.desktop_backfill_p2p_history(500);")
  if [[ ! "$backfill_count" =~ ^[0-9]+$ ]]; then
    printf '0074 backfill returned a non-count value on call %s: %s\n' \
      "$backfill_call" "$backfill_count" >&2
    exit 1
  fi
  if [[ "$backfill_count" == "0" ]]; then
    backfill_converged=true
    break
  fi
done
if [[ "$backfill_converged" != "true" ]]; then
  printf '0074 backfill did not converge after %s bounded calls.\n' "$backfill_call" >&2
  exit 1
fi

p2p_history_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.p2p_history_records
        where record_kind = 'message'
          and record_id = '31000000-0000-4000-8000-000000000001'::uuid),
      (select lifecycle from atum.p2p_history_records
        where record_kind = 'message'
          and record_id = '31000000-0000-4000-8000-000000000001'::uuid),
      (select payload ->> 'content' from atum.p2p_history_records
        where record_kind = 'message'
          and record_id = '31000000-0000-4000-8000-000000000001'::uuid),
      (select count(*) > 0 from atum.p2p_history_change_ledger
        where record_kind = 'message'
          and record_id = '31000000-0000-4000-8000-000000000001'::uuid),
      has_table_privilege('authenticated', 'atum.p2p_history_records', 'SELECT'),
      has_function_privilege('service_role',
        'atum.desktop_p2p_history_sync_v1(uuid,uuid,uuid,integer)', 'EXECUTE');
  ")
if [[ "$p2p_history_snapshot" != "1|active|populated upgrade sentinel|t|f|t" ]]; then
  printf '0074 did not backfill the populated P2P source safely: %s\n' \
    "$p2p_history_snapshot" >&2
  exit 1
fi

link_initiation_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.app_link_initiations),
      (select count(*) from atum.apps where link_initiation_policy <> 'optional'),
      has_function_privilege('service_role',
        'atum.issue_app_link_initiation(uuid,uuid,text,text,integer,integer)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.issue_app_link_initiation(uuid,uuid,text,text,integer,integer)', 'EXECUTE'),
      has_table_privilege('service_role', 'atum.app_link_initiations', 'SELECT'),
      has_function_privilege('service_role',
        'atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)', 'EXECUTE'),
      exists (
        select 1 from information_schema.columns
        where table_schema = 'atum' and table_name = 'app_link_initiations'
          and column_name = 'consent_source'
      );
  ")
if [[ "$link_initiation_snapshot" != "0|0|t|f|f|t|f|t" ]]; then
  printf '0061/0063 initiation authority is not empty, optional, RPC-only, and consent-aware: %s\n' \
    "$link_initiation_snapshot" >&2
  exit 1
fi

member_disconnect_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      has_function_privilege('service_role',
        'atum.member_disconnect_app_account(uuid,uuid)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.member_disconnect_app_account(uuid,uuid)', 'EXECUTE'),
      has_function_privilege('service_role',
        'atum.unlink_app_account(uuid,uuid,text,text)', 'EXECUTE');
  ")
if [[ "$member_disconnect_snapshot" != "t|f|f" ]]; then
  printf '0064 member disconnect authority widened an unsafe grant: %s\n' \
    "$member_disconnect_snapshot" >&2
  exit 1
fi

public_managed_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from atum.owner_managed_grants),
      has_function_privilege('authenticated',
        'atum_private.ensure_managed_usage_context()', 'EXECUTE'),
      has_function_privilege('service_role',
        'atum_private.ensure_managed_usage_context()', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.public_managed_subject_eligible(uuid)', 'EXECUTE'),
      has_function_privilege('service_role',
        'atum.public_managed_subject_eligible(uuid)', 'EXECUTE'),
      has_function_privilege('authenticated',
        'atum.owner_managed_access_state_for_alias(text)', 'EXECUTE'),
      (select count(*) from pg_proc procedure
        join pg_namespace namespace on namespace.oid = procedure.pronamespace
        where namespace.nspname = 'atum_private'
          and procedure.proname = 'ensure_managed_usage_context'
          and not coalesce(procedure.proconfig @> array['search_path=\"\"'], false));
  ")
if [[ "$public_managed_snapshot" != "0|f|f|f|f|t|0" ]]; then
  printf '0066 public managed authority fabricated grants or widened helper access: %s\n' \
    "$public_managed_snapshot" >&2
  exit 1
fi

# Historical allowance rows were compared byte-for-byte above. Current runtime
# must have no callable free-model issuer, while one-wallet trial controls remain.
proton_authority_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select to_regprocedure('atum.ensure_public_managed_grant()') is null,
      to_regprocedure('atum.ensure_public_managed_grant_v0108()') is null,
      to_regprocedure('atum.set_owner_managed_grant_allowance(uuid,text,bigint,text)') is null,
      to_regclass('atum_private.proton_trial_grants') is not null,
      not has_function_privilege('service_role','atum.authorize_owner_managed_provider_call(uuid,uuid,integer)','EXECUTE'),
      has_function_privilege('service_role','atum.authorize_managed_request(uuid,uuid,uuid,integer,text,uuid)','EXECUTE');
  ")
if [[ "$proton_authority_snapshot" != "t|t|t|t|t|t" ]]; then
  printf 'Proton authority retained a legacy issuer or lost its dispatch boundary: %s\n' "$proton_authority_snapshot" >&2
  exit 1
fi

identity_handle_snapshot=$(docker exec "$probe_db_container" \
  psql -At -F '|' -U postgres -d postgres -c "
    select
      (select count(*) from information_schema.columns
        where table_schema = 'atum' and table_name = 'handles'
          and column_name in ('last_handle_change_at', 'handle_customized')),
      to_regclass('atum.reserved_handles') is not null,
      (select count(*) from atum.reserved_handles),
      to_regclass('atum.handle_change_events') is not null;
  ")
if [[ "$identity_handle_snapshot" != "2|t|26|t" ]]; then
  printf '0069 handle columns, reserved registry, or audit authority is incomplete: %s\n' \
    "$identity_handle_snapshot" >&2
  exit 1
fi

# New portability and payment authority must land empty and closed even on an
# existing account graph. It must not infer paid status from historical grants.
docker exec -i "$probe_db_container" psql -qX -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
do $$
begin
  if exists(select 1 from atum_private.assistant_definitions)
    or exists(select 1 from atum_private.proton_wallets)
    or exists(select 1 from atum_private.proton_orders)
    or exists(select 1 from atum_private.proton_ledger)
    or exists(select 1 from atum_private.proton_trial_grants)
    or exists(select 1 from atum_private.proton_usage_holds)
    or exists(select 1 from atum_private.proton_spend_events)
    or exists(select 1 from atum_private.proton_spend_refunds)
    or exists(select 1 from atum_private.proton_creation_rejections) then
    raise exception '0105-0107 manufactured private definitions or payment authority';
  end if;
  if exists(select 1 from atum_private.proton_commercial_settings where checkout_enabled or spending_ready or spending_enabled) then
    raise exception '0106 enabled checkout on upgrade';
  end if;
  if atum_private.managed_funding_denial('31000000-0000-4000-8000-000000000001', 'nguyet-thuc')
    is distinct from 'funding_required' then
    raise exception '0107 inferred funded entitlement on upgrade';
  end if;
end $$;
SQL
printf 'PORTABILITY_PROTON_UPGRADE_OK private_data_empty=true checkout_closed=true funding_required=true\n'

applied_head=$(docker exec "$probe_db_container" psql -At -U postgres -d postgres -c \
  "select max(version) from supabase_migrations.schema_migrations where version ~ '^[0-9]{4}$';")
if [[ "$applied_head" != "$lineage_head" ]]; then
  printf 'Populated-upgrade verifier is stale: repository head=%s applied head=%s.\n' \
    "$lineage_head" "$applied_head" >&2
  exit 1
fi

reconciliation_count=$(docker exec "$probe_db_container" psql -At -U postgres -d postgres -c \
  "select count(*) from supabase_migrations.schema_migrations where version = '20260813140707';")
if [[ "$reconciliation_count" != "1" ]]; then
  printf 'Hosted migration-history reconciliation was not replayed exactly once: %s.\n' \
    "$reconciliation_count" >&2
  exit 1
fi

# Remove the purpose-built upgrade evidence so the migration-level pgTAP suites
# still begin from the clean canonical seed state they independently verify.
docker exec -i "$probe_db_container" psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
begin;
alter table atum.device_audit_events disable trigger device_audit_events_append_only;
alter table atum.action_audit_events disable trigger action_audit_events_append_only;
alter table atum.app_identity_events disable trigger app_identity_events_guard;
delete from atum.app_lifecycle_delivery_receipts
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_lifecycle_dead_letters
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_claim_lifecycle_outbox
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_lifecycle_endpoints
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_lifecycle_signing_keys
where key_id = 'populated-upgrade-key';
delete from atum.app_claim_idempotency
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_claims
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_claim_return_uris
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_identity_events
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_account_links
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_installations
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_subjects
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_trust_events
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_service_credentials
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
update atum.apps
set status = 'disabled', active_version_id = null, disabled_reason = 'fixture_cleanup'
where id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_trust_events
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.app_versions
where app_id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.apps
where id = '58000000-0000-4000-8000-000000000010'::uuid;
delete from atum.account_membership_identifiers
where membership_id in (
  select membership.id from atum.account_memberships membership
  join auth.users user_entry on user_entry.id = membership.user_id
  where user_entry.email in ('atum-alice@example.test', 'atum-bob@example.test')
);
delete from atum.account_memberships membership
using auth.users user_entry
where user_entry.id = membership.user_id
  and user_entry.email in ('atum-alice@example.test', 'atum-bob@example.test');
delete from atum.device_audit_events
where installation_id = (
  select installation_id from atum.device_credentials
  where credential_digest=decode(repeat('93',32),'hex')
) or pairing_id = (
  select id from atum.device_pairings
  where code_digest=decode(repeat('91',32),'hex')
);
delete from atum.device_presence
where installation_id = (
  select installation_id from atum.device_credentials
  where credential_digest=decode(repeat('93',32),'hex')
);

-- The claimed action attempt holds the device installation. Remove the exact
-- synthetic action graph before removing its credential or installation.
delete from atum.action_audit_events
where proposal_id in (
  select id from atum.action_proposals
  where action_id='current-lineage-device-action'
);
delete from atum.action_execution_attempts
where execution_id in (
  select execution.id from atum.action_executions execution
  join atum.action_proposals proposal on proposal.id=execution.proposal_id
  where proposal.action_id='current-lineage-device-action'
);
delete from atum.action_executions
where proposal_id in (
  select id from atum.action_proposals
  where action_id='current-lineage-device-action'
);
delete from atum.action_proposals
where action_id='current-lineage-device-action';
delete from atum.app_version_action_capabilities
where app_version_id='26000000-0000-4000-8000-000000000902'::uuid
  and action_kind='machine.repository.test';
alter table atum.action_audit_events enable trigger action_audit_events_append_only;

delete from atum.device_credentials
where credential_digest=decode(repeat('93',32),'hex');
update atum.device_pairings
set state='revoked', revoked_at=now(), installation_id=null
where code_digest=decode(repeat('91',32),'hex');
delete from atum.device_installations
where installation_nonce_digest=decode(repeat('92',32),'hex');
delete from atum.device_pairings
where code_digest=decode(repeat('91',32),'hex');
alter table atum.device_audit_events enable trigger device_audit_events_append_only;

-- These non-deferrable app-identity relationships also require child-first
-- cleanup after the action proposal released its installation and subject.
delete from atum.app_identity_events
where app_id='26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.app_account_links
where app_id='26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.app_installations
where app_id='26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.app_subjects
where app_id='26000000-0000-4000-8000-000000000901'::uuid;
alter table atum.app_identity_events enable trigger app_identity_events_guard;

delete from atum.execution_request_signing_keys
where key_id='current-lineage-upgrade-probe';
delete from atum.memory_entries
where id in (
  '38000000-0000-4000-8000-000000000901'::uuid,
  '38000000-0000-4000-8000-000000000902'::uuid,
  '38000000-0000-4000-8000-000000000903'::uuid
);
delete from atum.memory_accesses
where target_app_id = '26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.specialist_handoff_packets
where id = '28000000-0000-4000-8000-000000000905'::uuid;
delete from atum.introductions
where id = '28000000-0000-4000-8000-000000000904'::uuid;
delete from atum.app_memory_grants
where app_id = '26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.memory_entries
where id = '28000000-0000-4000-8000-000000000901'::uuid;
delete from atum.specialist_turn_jobs
where app_id = '26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.messages
where conversation_id = '26000000-0000-4000-8000-000000000903'::uuid;
delete from atum.conversation_participants
where conversation_id = '26000000-0000-4000-8000-000000000903'::uuid;
delete from atum.conversations
where id = '26000000-0000-4000-8000-000000000903'::uuid;
update atum.apps
set status = 'disabled', active_version_id = null, disabled_reason = 'fixture_cleanup'
where id = '26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.app_trust_events
where app_id = '26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.app_versions
where app_id = '26000000-0000-4000-8000-000000000901'::uuid;
delete from atum.apps
where id = '26000000-0000-4000-8000-000000000901'::uuid;
commit;
SQL

upgrade_tests=(
  "$repository_root/supabase/tests/0019_anonymous_transport.test.sql"
  "$repository_root/supabase/tests/0022_nhan_duyen_policy.test.sql"
  "$repository_root/supabase/tests/0024_app_registry_identity_guard.test.sql"
  "$repository_root/supabase/tests/0025_app_trust_runtime.test.sql"
  "$repository_root/supabase/tests/0026_specialist_invocation_ledger.test.sql"
  "$repository_root/supabase/tests/0027_app_pairwise_identity.test.sql"
  "$repository_root/supabase/tests/0028_memory_consent_context_binding.test.sql"
  "$repository_root/supabase/tests/0029_action_execution_control_plane.test.sql"
  "$repository_root/supabase/tests/0030_device_pairing_and_leases.test.sql"
  "$repository_root/supabase/tests/0031_repair_device_repairing.test.sql"
  "$repository_root/supabase/tests/0032_device_transport_remediation.test.sql"
  "$repository_root/supabase/tests/0033_execution_request_signing.test.sql"
  "$repository_root/supabase/tests/0034_device_rotation_and_authority_integrity.test.sql"
  "$repository_root/supabase/tests/0035_memory_subject_binding.test.sql"
  "$repository_root/supabase/tests/0036_app_conversation_subject_binding.test.sql"
  "$repository_root/supabase/tests/0037_anonymous_conversation_participant_binding.test.sql"
  "$repository_root/supabase/tests/0038_platform_memory_authority.test.sql"
  "$repository_root/supabase/tests/0039_agent_session_foundations.test.sql"
  "$repository_root/supabase/tests/0040_agent_requests_and_grants.test.sql"
  "$repository_root/supabase/tests/0041_agent_runtime_control.test.sql"
  "$repository_root/supabase/tests/0042_andy_canary_authority.test.sql"
  "$repository_root/supabase/tests/0043_andy_canary_render_authority.test.sql"
  "$repository_root/supabase/tests/0044_memory_origin_projection.test.sql"
  "$repository_root/supabase/tests/0045_memory_origin_display_safety.test.sql"
  "$repository_root/supabase/tests/local_macos_messaging.test.sql"
  "$repository_root/supabase/tests/0047_account_membership_foundation.test.sql"
  "$repository_root/supabase/tests/0048_account_membership_activation_readiness.test.sql"
  "$repository_root/supabase/tests/0049_account_membership_lifecycle.test.sql"
  "$repository_root/supabase/tests/0050_app_match_candidates.test.sql"
  "$repository_root/supabase/tests/0051_closed_beta_access.test.sql"
  "$repository_root/supabase/tests/0052_desktop_message_metadata_projection.test.sql"
  "$repository_root/supabase/tests/0053_app_account_claims.test.sql"
  "$repository_root/supabase/tests/0054_claims_credential_scopes.test.sql"
  "$repository_root/supabase/tests/0055_app_lifecycle_delivery_authority.test.sql"
  "$repository_root/supabase/tests/0056_commercial_shadow_metering.test.sql"
  "$repository_root/supabase/tests/0057_owner_managed_deepseek_control.test.sql"
  "$repository_root/supabase/tests/0058_app_link_lifecycle_authority.test.sql"
  "$repository_root/supabase/tests/0059_claim_return_handoff.test.sql"
  "$repository_root/supabase/tests/0060_desktop_artifact_contract.test.sql"
  "$repository_root/supabase/tests/0061_app_link_initiation.test.sql"
  "$repository_root/supabase/tests/0062_owner_managed_model_catalog.test.sql"
  "$repository_root/supabase/tests/0063_app_link_single_consent.test.sql"
  "$repository_root/supabase/tests/0064_member_app_disconnect_authority.test.sql"
  "$repository_root/supabase/tests/0065_app_link_attempt_observability.test.sql"
  "$repository_root/supabase/tests/0066_public_managed_model_access.test.sql"
  "$repository_root/supabase/tests/0067_public_app_reconnect_completion.test.sql"
  "$repository_root/supabase/tests/0069_identity_handle_rename.test.sql"
  "$repository_root/supabase/tests/0071_durable_assistant_mentions.test.sql"
  "$repository_root/supabase/tests/0072_hosted_document_server_broker.test.sql"
  "$repository_root/supabase/tests/0073_social_contract.test.sql"
  "$repository_root/supabase/tests/0074_p2p_lifecycle_projection.test.sql"
  "$repository_root/supabase/tests/0075_owner_managed_reservation_recovery.test.sql"
  "$repository_root/supabase/tests/0077_desktop_identity_profile.test.sql"
  "$repository_root/supabase/tests/0078_desktop_identity_avatar.test.sql"
  "$repository_root/supabase/tests/0079_app_launch_authority.test.sql"
  "$repository_root/supabase/tests/0080_app_launch_active_member.test.sql"
  "$repository_root/supabase/tests/0081_app_launch_eligibility.test.sql"
  "$repository_root/supabase/tests/0082_app_version_network_origins.test.sql"
  "$repository_root/supabase/tests/0083_desktop_mention_enqueue.test.sql"
  "$repository_root/supabase/tests/0084_app_lifecycle_outbox_index_repair.test.sql"
  "$repository_root/supabase/tests/0085_assistant_registry.test.sql"
  "$repository_root/supabase/tests/0086_group_conversation_foundation.test.sql"
  "$repository_root/supabase/tests/0088_assistant_attribution.test.sql"
  "$repository_root/supabase/tests/0090_human_group_client.test.sql"
  "$repository_root/supabase/tests/0091_group_specialist_membership.test.sql"
  "$repository_root/supabase/tests/0092_group_addressed_delivery.test.sql"
  "$repository_root/supabase/tests/0093_group_history_rpc_privileges.test.sql" \
  "$repository_root/supabase/tests/0094_assistant_profile_photos.test.sql" \
  "$repository_root/supabase/tests/0096_private_advisory_conversations.test.sql" \
  "$repository_root/supabase/tests/0097_private_advisory_freeze_digest_fix.test.sql" \
  "$repository_root/supabase/tests/0098_private_advisory_artifact_resolution.test.sql" \
  "$repository_root/supabase/tests/0099_advisory_history_search.test.sql" \
  "$repository_root/supabase/tests/0100_default_assistant_atum_identity.test.sql"
  "$repository_root/supabase/tests/0102_participant_references.test.sql"
  "$repository_root/supabase/tests/0105_assistant_portability.test.sql"
  "$repository_root/supabase/tests/0106_proton_wallet.test.sql"
  "$repository_root/supabase/tests/0107_managed_funding_entitlements.test.sql"
  "$repository_root/supabase/tests/0108_shared_group_optional_avatar.test.sql"
  "$repository_root/supabase/tests/0109_proton_metered_spending.test.sql"
  "$repository_root/supabase/tests/0111_group_room_v2_catalog.test.sql"
  "$repository_root/supabase/tests/0112_explicit_app_connections.test.sql"
  "$repository_root/supabase/tests/0113_shared_group_pairing.test.sql"
  "$repository_root/supabase/tests/0114_openrouter_managed_inference.test.sql"
  "$repository_root/supabase/tests/0115_proton_connection_rewards.test.sql"
  "$repository_root/supabase/tests/0126_group_create_defaults.test.sql"
  "$repository_root/supabase/tests/0128_proton_managed_concurrency.test.sql"
  "$repository_root/supabase/tests/0185_app_bots.test.sql"
)
upgrade_tap_output="$probe_root/populated-upgrade-pgtap.log"
: > "$upgrade_tap_output"
for test_file in "${upgrade_tests[@]}"; do
  if ! docker exec -i "$probe_db_container" \
    psql -X -t -A -v ON_ERROR_STOP=1 -U postgres -d postgres < "$test_file" \
    | tee -a "$upgrade_tap_output"; then
    printf 'Populated upgrade pgTAP file failed: %s\n' "$(basename "$test_file")" >&2
    exit 1
  fi
done

upgrade_plans=$(grep -Ec '^1\.\.[0-9]+$' "$upgrade_tap_output" || true)
upgrade_planned=$(awk '/^1\.\.[0-9]+$/ { split($0, parts, /\.\./); total += parts[2] } END { print total + 0 }' "$upgrade_tap_output")
upgrade_passed=$(grep -c '^ok ' "$upgrade_tap_output" || true)
upgrade_failed=$(grep -c '^not ok ' "$upgrade_tap_output" || true)
upgrade_zero_plans=$(grep -c '^1\.\.0$' "$upgrade_tap_output" || true)
if (( upgrade_plans != ${#upgrade_tests[@]} || upgrade_planned <= 0 || upgrade_failed != 0 || upgrade_zero_plans != 0 || upgrade_passed != upgrade_planned )); then
  printf 'Populated upgrade pgTAP mismatch: files=%s plans=%s planned=%s passed=%s failed=%s zero_plans=%s\n' \
    "${#upgrade_tests[@]}" "$upgrade_plans" "$upgrade_planned" "$upgrade_passed" "$upgrade_failed" "$upgrade_zero_plans" >&2
  exit 1
fi
printf 'POPULATED_UPGRADE_PGTAP_OK files=%s plans=%s planned=%s passed=%s failed=%s zero_plans=%s\n' \
  "${#upgrade_tests[@]}" "$upgrade_plans" "$upgrade_planned" "$upgrade_passed" "$upgrade_failed" "$upgrade_zero_plans"

printf 'POPULATED_UPGRADE_OK snapshot=%s gate=%s registry=%s trust=%s r2=%s r3=%s r4=%s r4_dormancy=%s p1=%s p1_dormancy=%s p4=%s p6_foundation=%s p6_runtime=%s p4a=%s gate6=%s\n' \
  "$after_snapshot" "$gate_snapshot" "$registry_snapshot" "$trust_snapshot" "$r2_snapshot" "$r3_snapshot" "$r4_after_snapshot" "$r4_dormancy_snapshot" "$p1_after_snapshot" "$p1_dormancy_snapshot" "$p4_snapshot" "$p6_foundation_snapshot" "$p6_runtime_snapshot" "$p4a_snapshot" "$gate6_snapshot"

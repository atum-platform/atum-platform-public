#!/usr/bin/env bash
# Replay the recorded 0558 held history in a disposable CI database, populate
# it, apply D1, the Apple forward port, D2/D3, 0586 and 0587, then run the
# same account-deletion pgTAP suites.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
workdir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/atum-deletion-upgrade.XXXXXX")"
project="atum-deletion-upgrade-${workdir##*.}"
container="supabase_db_$project"
export SUPABASE_INTERNAL_IMAGE_REGISTRY="${SUPABASE_INTERNAL_IMAGE_REGISTRY:-ghcr.io}"
cleanup() {
  pnpm --dir "$root" exec supabase stop --workdir "$workdir" --no-backup >/dev/null 2>&1 || true
  rm -r -- "$workdir"
}
trap cleanup EXIT

mkdir -p "$workdir/supabase/migrations"
sed -e "s/project_id = \"atum-chat\"/project_id = \"$project\"/" -e 's/port = 553/port = 564/g' \
  "$root/supabase/config.toml" > "$workdir/supabase/config.toml"
for migration in "$root"/supabase/migrations/*.sql; do
  name="${migration##*/}"
  version="${name%%_*}"
  # 30 November deploy audit. The timestamped hosted reconciliation migration
  # is present in both histories.
  case "$version" in
    0074|0173|0190|0191|0192|0193|0202|0261|0404|0432|0439|0440|0441|0442|0444|0445|0449|0450) continue ;;
  esac
  if [[ "${#version}" == 4 && "$version" > 0558 ]]; then continue; fi
  cp "$migration" "$workdir/supabase/migrations/"
done

pnpm --dir "$root" exec supabase db start --workdir "$workdir"
pnpm --dir "$root" exec supabase migration up --local --workdir "$workdir"
psql=(docker exec -i "$container" psql -X -qAt -v ON_ERROR_STOP=1 -U postgres -d postgres)
"${psql[@]}" <<'SQL'
do $$
declare p uuid;
begin
  if to_regclass('atum_private.apple_transactions') is not null
    or to_regclass('atum_private.owner_languages') is not null
    or to_regprocedure('atum.account_deletion_status(text,text,text,text)') is not null
    or not exists (select 1 from supabase_migrations.schema_migrations where version='0558') then
    raise exception 'expected 0558 with Apple, owner language and D1 absent';
  end if;
  p := (atum.matrix_resolve_principal_named('https://upgrade.deletion.test/',
    '01JZZZZZZZZZZZZZZZZZZZZZZV', 'Deletion Upgrade Fixture')->>'principal')::uuid;
  -- Use a pending Drive association to verify existing identities and storage
  -- bindings survive installation without being advanced or fenced.
  perform atum.drive_mapping_provision_begin('https://upgrade.deletion.test/', '01JZZZZZZZZZZZZZZZZZZZZZZV');
  perform ledger.topup(p,1000000,'deletion-upgrade','deletion-upgrade');
end $$;
SQL

snapshot() {
  "${psql[@]}" <<'SQL'
select p.id, p.state, m.state, m.storage_identity, ledger._balances(p.id)
from atum.principal_identities i
join atum.principals p on p.id=i.principal
join atum_private.drive_mappings m on m.principal=p.id
where i.issuer='https://upgrade.deletion.test/';
select md5(prosrc) from pg_proc
where oid='atum_private.operator_erase_account_provider_location_state(uuid)'::regprocedure;
SQL
}

before="$(snapshot)"
"${psql[@]}" < "$root/supabase/migrations/0561_account_deletion_request.sql"
after="$(snapshot)"
if [[ -z "$before" || "$before" != "$after" ]]; then
  echo 'D1 changed an existing identity, Drive mapping, wallet or erasure predecessor' >&2
  exit 1
fi
"${psql[@]}" <<'SQL'
do $$ begin
  if exists(select 1 from atum_private.account_deletion_requests)
    or to_regclass('atum_private.apple_transactions') is not null
    or to_regclass('atum_private.owner_languages') is not null
    or to_regclass('atum_private.matrix_proton_topup_refunds') is not null then
    raise exception 'D1 must leave the queue empty and the held tables absent';
  end if;
end $$;
SQL

# Apply the staged window order to held history without the independent lanes:
# the Apple forward port (0570/0571), the D2/D3 chain, the 0586 ordinary CoS
# schedule and the default-off 0587 D4 closeout. 0190 stays held.
# 0587 forward-ports its settlement authority without replacing the recorder.
for migration in "$root"/supabase/migrations/0570_apple_purchases_forward_port.sql \
  "$root"/supabase/migrations/0571_apple_refund_forward_port.sql \
  "$root"/supabase/migrations/05{72,73,74,75,86,87}_account_deletion_*.sql; do
  "${psql[@]}" < "$migration"
done
"${psql[@]}" <<'SQL'
do $$ begin
  if to_regclass('atum_private.matrix_proton_topup_refunds') is null
    or to_regprocedure('atum.operator_topup_refund_transferred(text,text,text)') is null
    or to_regprocedure('ledger.claw_back(uuid,bigint,text,text,text)') is null
    or exists(select 1 from supabase_migrations.schema_migrations where version='0190')
    or to_regclass('atum_private.apple_refund_adjustments') is null
    or to_regclass('atum_private.account_deletion_commerce_closeouts') is null
    or exists(select 1 from atum_private.account_deletion_commerce_settings where closeout_enabled)
    or position('''account_closure''' in (select pg_get_constraintdef(oid) from pg_constraint
      where conrelid='ledger.operations'::regclass and conname='operations_kind_check'))=0 then
    raise exception 'expected 0587 default-off on the held shape with 0570/0571 and without 0190';
  end if;
end $$;
SQL
total=0
docker cp "$root/supabase/tests/0404_company_private_cos_erasure.test.sql" "$container:/tmp/"
for test in "$root"/supabase/tests/05{61,73,74,75,86,87}_account_deletion_*.test.sql; do
  tap="$workdir/${test##*/}.tap"
  tap_psql=("${psql[@]}")
  case "${test##*/}" in
    057[34]_*|0587_*) # This disposable test must impersonate distinct session logins.
      tap_psql=(docker exec -i "$container" psql -X -qAt -v ON_ERROR_STOP=1 -U supabase_admin -d postgres)
      ;;
  esac
  # The 0575 and 0586 suites include the ordinary controller contract by relative path.
  docker cp "$test" "$container:/tmp/"
  "${tap_psql[@]}" -f "/tmp/${test##*/}" | tee "$tap"
  planned="$(awk '/^1\.\.[1-9][0-9]*$/ { print substr($0, 4) }' "$tap")"
  passed="$(grep -c '^ok ' "$tap" || true)"
  if [[ -z "$planned" || "$planned" != "$passed" ]] || grep -Eq '^not ok|Looks like you' "$tap"; then
    echo "Account deletion upgrade pgTAP failed: ${test##*/}" >&2
    exit 1
  fi
  total=$((total + passed))
done
printf 'ACCOUNT_DELETION_HELD_UPGRADE_OK baseline=0558 migrations=0561,0570-0575,0586,0587 passed=%s\n' "$total"

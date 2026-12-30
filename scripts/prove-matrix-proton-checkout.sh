#!/usr/bin/env bash
set -euo pipefail

# Disposable SQL proof for 0164.  This has no PayOS credential and makes no
# payment request: it proves the DB transaction that a signature-verified SDK
# status read uses.  The temporary cluster supplies only atum.principals and
# the legacy sequence shared by both PayOS order families.
pg_bin="${PG_BIN:-$(dirname "$(command -v pg_ctl)")}";
port="${ATUM_MATRIX_PROTON_PG_PORT:-55461}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
data_root="$(mktemp -d "${TMPDIR:-/tmp}/atum-matrix-proton.XXXXXX")"
container="atum-matrix-proton-${RANDOM}${RANDOM}"
mode="native"
if [[ ! -x "$pg_bin/postgres" ]]; then mode="docker"; fi
cleanup() {
  if [[ "$mode" == native ]]; then
    "$pg_bin/pg_ctl" -D "$data_root/data" -m fast stop >/dev/null 2>&1 || true
  else
    docker rm -f "$container" >/dev/null 2>&1 || true
  fi
  rm -rf "$data_root"
}
trap cleanup EXIT INT TERM

if pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1; then
  echo "refusing occupied PostgreSQL port $port" >&2
  exit 1
fi
if [[ "$mode" == native ]]; then
  export LC_ALL="${LC_ALL:-C}"
  "$pg_bin/initdb" -D "$data_root/data" -U postgres -A trust --no-locale -E UTF8 >/dev/null
  "$pg_bin/pg_ctl" -D "$data_root/data" -o "-h 127.0.0.1 -p $port" -w start >/dev/null
else
  docker run -d --rm --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust -p "127.0.0.1:$port:5432" mirror.gcr.io/library/postgres:17-alpine@sha256:eee6c6e1b0894fa4fe0075eb054af9fd1cf39a35321c2d4110626cfe506411fb >/dev/null
  for _ in {1..30}; do pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1 && break; sleep 1; done
  pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1 || { docker logs "$container" >&2; exit 1; }
fi
psql=("$(command -v psql)" -X -q -h 127.0.0.1 -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1)

"${psql[@]}" <<'SQL'
create extension pgcrypto;
create role anon nologin;
create role authenticated nologin;
create role service_role nologin;
create schema atum;
create schema atum_private;
create table atum.principals (
  id uuid primary key, kind text not null, state text not null,
  check (kind in ('human','agent')), check (state in ('active','suspended'))
);
insert into atum.principals values
  ('16100000-0000-4000-8000-000000000001','human','active'),
  ('16100000-0000-4000-8000-000000000002','human','active'),
  ('16100000-0000-4000-8000-000000000003','agent','active');
create sequence atum_private.proton_order_codes start with 9000000000 maxvalue 9007199254740991;
SQL
for migration in 0142_proton_ledger_core.sql 0143_proton_ledger.sql; do
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$migration" >/dev/null
done
"${psql[@]}" -c 'alter table ledger.settings add column checkout_open boolean not null default false' >/dev/null
"${psql[@]}" -1 -f "$repo_root/supabase/migrations/0164_matrix_proton_checkout.sql" >/dev/null

"${psql[@]}" <<'SQL'
create function pg_temp.assert(p_ok boolean, p_message text) returns void language plpgsql as $$
begin if not coalesce(p_ok,false) then raise exception '%', p_message; end if; end $$;
do $$
declare owner_a uuid := '16100000-0000-4000-8000-000000000001';
  owner_b uuid := '16100000-0000-4000-8000-000000000002';
  first_order jsonb; replay jsonb; second_order jsonb; code bigint;
begin
  perform pg_temp.assert((atum.matrix_proton_topup_catalog(owner_a)->>'checkout_open')::boolean = false,
    'checkout must default closed');
  update ledger.settings set checkout_open = true;
  perform pg_temp.assert(atum.matrix_proton_topup_catalog(owner_a)->'packs' =
    '[{"id":"protons-100k","amount_vnd":95000,"paid_micro_protons":95000000000,"bonus_micro_protons":5000000000,"total_micro_protons":100000000000},{"id":"protons-500k","amount_vnd":395000,"paid_micro_protons":395000000000,"bonus_micro_protons":105000000000,"total_micro_protons":500000000000}]'::jsonb,
    'fixed packs preserve exact VND and micro-Proton values');
  first_order := atum.matrix_proton_topup_create(owner_a, 'protons-100k',
    '16100000-0000-4000-8000-000000000101', 'https://checkout.atum.test');
  code := (first_order->>'order_code')::bigint;
  replay := atum.matrix_proton_topup_create(owner_a, 'protons-100k',
    '16100000-0000-4000-8000-000000000101', 'https://checkout.atum.test');
  perform pg_temp.assert(replay->>'id' = first_order->>'id', 'lost create reply reuses one durable intent');
  begin
    perform atum.matrix_proton_topup_create(owner_a, 'protons-500k',
      '16100000-0000-4000-8000-000000000101', 'https://checkout.atum.test');
    raise exception 'idempotency conflict accepted';
  exception when others then
    if sqlerrm <> 'matrix_conflict' then raise; end if;
  end;
  perform pg_temp.assert((atum.matrix_proton_topup_claim_creation((first_order->>'id')::uuid)->>'claimed')::boolean,
    'one worker claims provider creation');
  perform pg_temp.assert(not (atum.matrix_proton_topup_claim_creation((first_order->>'id')::uuid)->>'claimed')::boolean,
    'a replay never posts a second provider create');
  begin
    perform atum.matrix_proton_topup_order(owner_b, (first_order->>'id')::uuid);
    raise exception 'foreign owner read accepted';
  exception when others then
    if sqlerrm <> 'matrix_not_found' then raise; end if;
  end;
  begin
    perform atum.matrix_proton_topup_create('16100000-0000-4000-8000-000000000003', 'protons-100k',
      '16100000-0000-4000-8000-000000000102', 'https://checkout.atum.test');
    raise exception 'agent created a wallet order';
  exception when others then
    if sqlerrm <> 'matrix_denied' then raise; end if;
  end;
  perform atum.matrix_proton_topup_record_payment(code, 'native-payos-1', 95000, 'pending',
    'https://pay.payos.vn/web/native-payos-1');
  perform atum.matrix_proton_topup_record_payment(code, 'native-payos-1', 95000, 'paid',
    'https://pay.payos.vn/web/native-payos-1');
  -- Webhook retry and an older pending read after paid are both harmless.
  perform atum.matrix_proton_topup_record_payment(code, 'native-payos-1', 95000, 'paid',
    'https://pay.payos.vn/web/native-payos-1');
  perform atum.matrix_proton_topup_record_payment(code, 'native-payos-1', 95000, 'pending',
    'https://pay.payos.vn/web/native-payos-1');
  perform pg_temp.assert(ledger.balances(owner_a) =
    '{"paid":95000000000,"earned":0,"promo":5000000000,"held":0,"available":100000000000}'::jsonb,
    'one paid status credits paid and bonus provenance atomically');
  perform pg_temp.assert((select count(*) from ledger.operations where idempotency_key in
    ('matrix-payos:paid:' || (first_order->>'id'), 'matrix-payos:promo:' || (first_order->>'id'))) = 2,
    'replay creates exactly one paid and one promo ledger operation');
  second_order := atum.matrix_proton_topup_create(owner_a, 'protons-100k',
    '16100000-0000-4000-8000-000000000103', 'https://checkout.atum.test');
  begin
    perform atum.matrix_proton_topup_record_payment((second_order->>'order_code')::bigint, 'native-payos-2', 94999,
      'paid', 'https://pay.payos.vn/web/native-payos-2');
    raise exception 'cross amount payment credited';
  exception when others then
    if sqlerrm <> 'matrix_payment_mismatch' then raise; end if;
  end;
  perform pg_temp.assert((ledger.balances(owner_a)->>'available')::bigint = 100000000000,
    'mismatched provider amount cannot credit');
end $$;
set role authenticated;
do $$ begin
  begin perform atum.matrix_proton_topup_catalog('16100000-0000-4000-8000-000000000001');
    raise exception 'client executed service RPC';
  exception when insufficient_privilege then null; end;
end $$;
reset role;
SQL

echo 'matrix-native Proton checkout SQL proof passed'

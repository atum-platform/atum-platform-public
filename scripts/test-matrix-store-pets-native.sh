#!/usr/bin/env bash
set -euo pipefail

# Disposable PostgreSQL proof for 0171, its seed/visit repair 0188, the rounds-left ceiling
# 0189 and the hatch-credit rounds 0193 (with its rollback round trip).  It uses no
# Supabase project, account, backup, secret or volume. Prefer a local PostgreSQL 17
# install; hosted CI falls back to one disposable PostgreSQL 17 container on a bounded tmpfs.
pg_bin="${PG_BIN:-}"
if [[ -z "$pg_bin" ]] && command -v pg_ctl >/dev/null 2>&1; then
  pg_bin="$(dirname "$(command -v pg_ctl)")"
fi
port="${ATUM_MATRIX_STORE_PETS_PG_PORT:-55470}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
data_root="$(mktemp -d "${TMPDIR:-/tmp}/atum-0171-pets.XXXXXX")"
container="atum-matrix-store-pets-${RANDOM}${RANDOM}"
mode="native"
if [[ ! -x "$pg_bin/postgres" || ! -x "$pg_bin/initdb" || ! -x "$pg_bin/pg_ctl" || ! -x "$pg_bin/psql" ]]; then
  mode="docker"
fi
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
  echo "refusing to use occupied PostgreSQL port $port" >&2
  exit 1
fi
if [[ "$mode" == native ]]; then
  export LC_ALL="${LC_ALL:-C}"
  "$pg_bin/initdb" -D "$data_root/data" -A trust --no-locale -E UTF8 >/dev/null
  "$pg_bin/pg_ctl" -D "$data_root/data" -o "-h 127.0.0.1 -p $port" -w start >/dev/null
  psql=("$pg_bin/psql" -X -h 127.0.0.1 -p "$port" -d postgres -v ON_ERROR_STOP=1)
else
  command -v docker >/dev/null 2>&1 || { echo "PostgreSQL 17 or Docker is required" >&2; exit 1; }
  command -v psql >/dev/null 2>&1 || { echo "psql client is required for Docker fallback" >&2; exit 1; }
  docker run -d --rm --name "$container" --tmpfs /var/lib/postgresql/data:rw,size=128m \
    -e POSTGRES_HOST_AUTH_METHOD=trust -p "127.0.0.1:$port:5432" mirror.gcr.io/library/postgres:17-alpine@sha256:eee6c6e1b0894fa4fe0075eb054af9fd1cf39a35321c2d4110626cfe506411fb >/dev/null
  for _ in {1..30}; do pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1 && break; sleep 1; done
  pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1 || { docker logs "$container" >&2; exit 1; }
  psql=("$(command -v psql)" -X -h 127.0.0.1 -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1)
fi

"${psql[@]}" -f "$repo_root/scripts/fixtures/matrix-store-pets-native-bootstrap.sql" >/dev/null
for migration in 0124_account_preferences.sql 0125_account_pet_cloud.sql 0132_matrix_domain_authority.sql; do
  "${psql[@]}" -f "$repo_root/supabase/migrations/$migration" >/dev/null
done
"${psql[@]}" -f "$repo_root/scripts/fixtures/matrix-store-pets-native-pre0141.sql" >/dev/null
"${psql[@]}" -f "$repo_root/supabase/migrations/0149_matrix_pet_preferences.sql" >/dev/null
"${psql[@]}" -f "$repo_root/scripts/fixtures/matrix-store-pets-native-pre0171.sql" >/dev/null
"${psql[@]}" -f "$repo_root/supabase/migrations/0171_matrix_store_pets.sql" >/dev/null
"${psql[@]}" -f "$repo_root/scripts/fixtures/matrix-store-pets-native-proof.sql" >/dev/null
"${psql[@]}" -f "$repo_root/scripts/fixtures/matrix-store-pets-native-pre0188.sql" >/dev/null
"${psql[@]}" -f "$repo_root/supabase/migrations/0188_matrix_pet_seed_precedence.sql" >/dev/null
"${psql[@]}" -f "$repo_root/scripts/fixtures/matrix-store-pets-native-proof0188.sql" >/dev/null
"${psql[@]}" -f "$repo_root/supabase/migrations/0189_matrix_pet_rounds_left_global.sql" >/dev/null
bodies() {
  "${psql[@]}" -At -c "select md5(prosrc) from pg_proc where oid in (to_regprocedure('atum.matrix_pet_draft_reserve(uuid,uuid,bigint)'),
    to_regprocedure('atum.matrix_pet_rounds_left(uuid)')) order by proname"
}
before_0193="$(bodies)"
"${psql[@]}" -f "$repo_root/supabase/migrations/0193_matrix_pet_credit_rounds.sql" >/dev/null
# Before any credit round exists the rollback restores 0171's and 0189's bodies exactly,
# so 0193's guard accepts a roll-forward.
"${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0193_matrix_pet_credit_rounds.down.sql" >/dev/null
[[ "$(bodies)" == "$before_0193" ]] || { echo "0193 rollback did not restore the 0171/0189 bodies" >&2; exit 1; }
"${psql[@]}" -f "$repo_root/supabase/migrations/0193_matrix_pet_credit_rounds.sql" >/dev/null
"${psql[@]}" -f "$repo_root/scripts/fixtures/matrix-store-pets-native-proof0193.sql" >/dev/null
# Once a credit has spent rounds, the rollback refuses rather than reset every budget.
if refusal="$("${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0193_matrix_pet_credit_rounds.down.sql" 2>&1)"; then
  echo "0193 rollback dropped spent credit budgets" >&2; exit 1
fi
grep -q '0193 rollback refused: credit-funded draft rounds exist' <<<"$refusal" || { echo "$refusal" >&2; exit 1; }
echo "matrix store pets PostgreSQL proof passed"

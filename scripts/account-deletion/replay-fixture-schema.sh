#!/usr/bin/env bash
# Disposable proof bootstrap. The caller supplies a psql invocation bound to
# its own disposable Postgres container. Stop at the D2/D3 allocation.
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
sed '/^create extension pgtap;/d' "$repo/scripts/cloud-native-bootstrap.sql" | "$@"
for migration in "$repo"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
  name="${migration##*/}"
  [[ "${name:0:4}" > 0575 ]] && continue
  if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
    sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' "$migration" | "$@" -1
  else
    "$@" -1 < "$migration"
  fi
done
"$@" -1 < "$repo/supabase/migrations/20260813140707_secure_profile_birth_data_health.sql"

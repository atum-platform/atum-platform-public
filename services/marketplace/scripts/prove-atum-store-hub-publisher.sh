#!/usr/bin/env bash
set -euo pipefail

# An isolated fresh PostgreSQL fixture for the Hub publisher proof. It uses the
# dedicated 55476 port and never contacts a developer's existing cluster.
root="$(cd "$(dirname "$0")/../../.." && pwd)"
port=55476
pg_bin="${ATUM_STORE_HUB_PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}"
[[ -x "$pg_bin/initdb" && -x "$pg_bin/pg_ctl" && -x "$pg_bin/postgres" ]] || {
  echo "ATUM_STORE_HUB_PG_BIN must name a complete PostgreSQL bin directory" >&2
  exit 1
}
fixture="$(mktemp -d "${TMPDIR:-/tmp}/atum-store-hub-publisher.XXXXXX")"
data="$fixture/data"
socket="$fixture/socket"
mkdir "$socket"
trap '"$pg_bin/pg_ctl" -D "$data" -m fast -w stop >/dev/null 2>&1 || true; rm -rf -- "$fixture"' EXIT

if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$port" >/dev/null 2>&1; then
  echo "PostgreSQL port $port is already in use; refusing to use a non-isolated fixture" >&2
  exit 1
fi
"$pg_bin/initdb" -D "$data" -U postgres --auth=trust --no-locale --encoding=UTF8 >/dev/null
"$pg_bin/pg_ctl" -D "$data" -l "$data/server.log" -o "-h 127.0.0.1 -p $port -k $socket" -w start >/dev/null
ATUM_STORE_HUB_TEST_DSN="postgres://postgres@127.0.0.1:$port/postgres" \
  bash "$root/services/marketplace/scripts/run-atum-store-hub-publisher-proof.sh"

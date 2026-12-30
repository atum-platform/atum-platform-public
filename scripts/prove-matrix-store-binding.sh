#!/usr/bin/env bash
# Disposable Postgres 17 proof for scripts/fixtures/matrix-store-model-binding.sql.
# This uses a tmpfs data directory and no Docker volume so it is safe on a low-disk host.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
container_name="atum-store-binding-proof"
port="55464"

cleanup() {
  docker rm -f "$container_name" >/dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

docker run -d --rm --name "$container_name" \
  -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=postgres \
  -p "127.0.0.1:${port}:5432" \
  --tmpfs /var/lib/postgresql/data:rw,size=128m \
  mirror.gcr.io/library/postgres:17-alpine@sha256:eee6c6e1b0894fa4fe0075eb054af9fd1cf39a35321c2d4110626cfe506411fb >/dev/null

for _attempt in $(seq 1 80); do
  # The image's init script briefly starts a socket-only temporary server.
  # Wait for TCP so we cannot mistake that server for the final process.
  if docker exec "$container_name" pg_isready -h 127.0.0.1 -U postgres -d postgres >/dev/null 2>&1; then
    # Docker Desktop does not consistently share ephemeral /private worktrees.
    # Copy only the two small SQL inputs into the disposable container instead.
    docker exec "$container_name" mkdir -p /work/scripts/fixtures /work/supabase/migrations
    docker cp "$repo_root/scripts/fixtures/matrix-store-model-binding.sql" \
      "$container_name:/work/scripts/fixtures/matrix-store-model-binding.sql"
    docker cp "$repo_root/supabase/migrations/0165_matrix_store_model_binding.sql" \
      "$container_name:/work/supabase/migrations/0165_matrix_store_model_binding.sql"
    docker exec "$container_name" psql -X -h 127.0.0.1 -v ON_ERROR_STOP=1 -U postgres -d postgres \
      -f /work/scripts/fixtures/matrix-store-model-binding.sql
    printf '0165 matrix store model binding proof passed\n'
    exit 0
  fi
  sleep 0.25
done

docker logs "$container_name" >&2 || true
exit 1

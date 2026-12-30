#!/usr/bin/env bash

set -euo pipefail

# This runner shares Docker with the developer stack. Reclaim only the two
# disposable project namespaces owned by CI and the populated-upgrade probe.
readonly disposable_project_pattern='^(atum-ci-[0-9]+-[0-9]+|atum-populated-upgrade)$'

container_projects=$(docker ps -a \
  --filter 'label=com.supabase.cli.project' \
  --format '{{.Label "com.supabase.cli.project"}}')
volume_projects=$(docker volume ls \
  --filter 'label=com.supabase.cli.project' \
  --format '{{.Label "com.supabase.cli.project"}}')
projects=$(
  printf '%s\n%s\n' "$container_projects" "$volume_projects" \
    | LC_ALL=C sort -u \
    | awk -v pattern="$disposable_project_pattern" '$0 ~ pattern'
)

while IFS= read -r project_id; do
  [[ -n "$project_id" ]] || continue
  printf 'RECLAIM_SUPABASE_PROJECT project=%s\n' "$project_id"

  container_ids=$(docker ps -aq --filter "label=com.supabase.cli.project=$project_id")
  while IFS= read -r container_id; do
    [[ -n "$container_id" ]] || continue
    docker rm -f "$container_id"
  done <<< "$container_ids"

  volume_names=$(docker volume ls -q --filter "label=com.supabase.cli.project=$project_id")
  while IFS= read -r volume_name; do
    [[ -n "$volume_name" ]] || continue
    docker volume rm "$volume_name"
  done <<< "$volume_names"
done <<< "$projects"

printf 'RECLAIM_SUPABASE_OK\n'

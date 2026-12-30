#!/usr/bin/env bash
# Run on the trusted deletion runner every 15 minutes with its existing SQL
# credentials and a CloudWatch publisher role limited to AccountDeletion.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

age=$(node "$here/run.mjs" metrics | jq -er '
  select(.event == "account_deletion_queue")
  | .oldestAgeSeconds
  | select(type == "number" and . >= 0 and . == floor)
')
aws cloudwatch put-metric-data --region ap-southeast-1 \
  --namespace AccountDeletion --metric-name OldestRequestAge \
  --value "$age" --unit Seconds

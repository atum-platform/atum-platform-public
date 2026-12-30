#!/usr/bin/env bash
# Creates the invitation mailer's IAM access key and installs it in the Shell's PRODUCTION environment as two
# Sensitive Vercel variables, failing closed (docs/operations/team-space-invite-mail.md, "Activation" step 3).
#
#   scripts/ses-install-mailer-key.sh install      # create key, upload, verify, keep the key file until the probe
#   scripts/ses-install-mailer-key.sh cleanup DIR  # delete the key file and its directory (after the probe)
#
# Secret handling: the key goes AWS -> a mode-600 file in a mode-700 directory -> Vercel on STDIN. It is never an
# argument, never echoed, never traced. Each upload is verified by reading back the variable NAME and its target,
# never its value (Sensitive values cannot be read back).
#
# Failure contract. Once a key MAY exist (from just before `create-access-key` is called) every way out other than
# the final success line, including ERR, Ctrl-C and SIGTERM at any instant, ends with a NON-ZERO exit and:
#   - every key the user holds now that it did not hold at the preflight snapshot (and this run's key, recovered from
#     the retained JSON if need be) is made INACTIVE, never deleted; if that cannot be confirmed the output says so and
#     gives the exact commands to reconcile the user's keys;
#   - only variables THIS run created are removed. A variable is this run's only if the preflight listing completed and
#     showed it absent, and its add succeeded, or failed ambiguously and the name is now present. An explicit
#     "already exists" conflict, or a listing that cannot be read, never removes anything;
#   - the key file is KEPT (mode 600) and the next steps are printed.
# If the environment cannot be listed before the key is created, nothing is created or written. Only the
# `production` target is ever written: no preview or development copies.
set -Eeuo pipefail
umask 077

USER_NAME="${ATUM_MAILER_USER:-atum-company-invite-mailer}"
PROJECT="${ATUM_VERCEL_PROJECT:-atum-shell-prod}"
SCOPE="${ATUM_VERCEL_SCOPE:-team_CCCCCCCCCCCCCCCCCCCCCCCC}"
TARGET=production
ID_NAME=ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID
SECRET_NAME=ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY
KEY_ID_PATTERN='^[A-Z0-9]{16,128}$'

vc() { vercel "$@" --project "$PROJECT" --scope "$SCOPE"; }
# Succeeds only when the listing command itself succeeded; its output is the listing.
list_env() { vc env ls "$TARGET" 2>/dev/null; }
in_listing() { printf '%s\n' "$1" | awk -v n="$2" '$1==n' | grep -q .; }

cmd="${1:-}"
case "$cmd" in
  cleanup)
    dir="${2:-}"
    [[ "$dir" == */atum-ses-mailer-key.* && -d "$dir" ]] || { echo "refusing: not a key directory made by this script" >&2; exit 2; }
    rm -f "$dir/key.json"; rmdir "$dir"
    echo "key file removed"
    exit 0 ;;
  install) ;;
  *) echo "usage: $0 install | cleanup DIR" >&2; exit 2 ;;
esac

for tool in aws vercel jq; do command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }; done

# ---- Preflight: read-only. Nothing is created or written unless BOTH listings completed. ----
if ! preflight_env="$(list_env)"; then
  echo "refusing: could not list the $TARGET environment (vercel env ls failed), so existing variables are unknown. Nothing was created or changed." >&2
  exit 3
fi
if in_listing "$preflight_env" "$ID_NAME" || in_listing "$preflight_env" "$SECRET_NAME"; then
  echo "refusing: $ID_NAME or $SECRET_NAME already exists in $TARGET. Remove it deliberately (vercel env rm) after deciding which key it holds." >&2
  exit 3
fi
if ! snapshot="$(aws iam list-access-keys --user-name "$USER_NAME" --query 'AccessKeyMetadata[].AccessKeyId' --output text)"; then
  echo "refusing: could not list $USER_NAME's access keys. Nothing was created or changed." >&2
  exit 3
fi
read -r -a existing_keys <<<"$snapshot"
[ "${#existing_keys[@]}" -lt 2 ] || { echo "refusing: $USER_NAME already holds ${#existing_keys[@]} access keys (limit 2)" >&2; exit 3; }

dir="$(mktemp -d "${TMPDIR:-/tmp}/atum-ses-mailer-key.XXXXXX")"
chmod 700 "$dir"
key_id=""
may_have_key=0
owned=()        # variables this run created: removed on failure
attempted=()    # adds that failed ambiguously: reconciled against a fresh listing before any removal
stage="start"
failed=0

holds() { local x; for x in "${existing_keys[@]:-}"; do [ "$x" = "$1" ] && return 0; done; return 1; }

deactivate() { # id -> prints the result, returns 0 only if IAM accepted it
  if aws iam update-access-key --user-name "$USER_NAME" --access-key-id "$1" --status Inactive >/dev/null 2>&1; then
    echo "- access key $1 is now INACTIVE (delete it once you have looked: aws iam delete-access-key --user-name $USER_NAME --access-key-id $1)." >&2
  else
    echo "- access key $1 COULD NOT be deactivated. Do it now: aws iam update-access-key --user-name $USER_NAME --access-key-id $1 --status Inactive" >&2
    return 1
  fi
}

on_fail() {
  local rc=$?
  local line="${1:-?}" status="${2:-$rc}"
  trap - ERR INT TERM
  set +e +u
  [ "$failed" = 0 ] || exit "${status:-1}"
  failed=1
  [ -n "$status" ] && [ "$status" != 0 ] || status=1   # a trap must never turn a failure into exit 0
  echo "FAILED at stage '$stage' (line $line, status $status)." >&2

  if [ "$may_have_key" = 1 ]; then
    # 1. This run's key: from memory, else recovered from the retained JSON.
    if [ -z "$key_id" ] && [ -s "$dir/key.json" ]; then
      key_id="$(jq -er '.AccessKey.AccessKeyId | select(type=="string")' "$dir/key.json" 2>/dev/null)"
      [[ "$key_id" =~ $KEY_ID_PATTERN ]] || key_id=""
    fi
    [ -z "$key_id" ] || deactivate "$key_id" || true
    # 2. Anything else the user holds that it did not hold at the snapshot (a key created before the interrupt,
    #    whose JSON never reached the file).
    if now="$(aws iam list-access-keys --user-name "$USER_NAME" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>/dev/null)"; then
      for id in $now; do
        holds "$id" && continue
        [ "$id" = "$key_id" ] && continue
        deactivate "$id" || true
      done
      [ -n "$key_id" ] || [ "$now" != "$snapshot" ] || echo "- no new access key was found for $USER_NAME." >&2
    else
      echo "- COULD NOT list $USER_NAME's keys: a key MAY exist and be ACTIVE. Reconcile now: aws iam list-access-keys --user-name $USER_NAME ; deactivate any key not in this snapshot [${snapshot:-none}] with aws iam update-access-key --user-name $USER_NAME --access-key-id <id> --status Inactive." >&2
    fi
  fi

  # Variables: only ones this run created.
  recheck=""
  if [ "${#attempted[@]}" -gt 0 ]; then
    if recheck="$(list_env)"; then :; else recheck="__unreadable__"; fi
  fi
  for name in "${attempted[@]:-}"; do
    [ -n "$name" ] || continue
    if [ "$recheck" = "__unreadable__" ]; then
      echo "- $name: the add failed ambiguously and the environment could not be listed. NOT removed. Check 'vercel env ls $TARGET' and remove it only if you know this run created it." >&2
    elif in_listing "$recheck" "$name"; then
      owned+=("$name")   # absent at preflight, present now, add did not report a conflict: this run's
    fi
  done
  for name in "${owned[@]:-}"; do
    [ -n "$name" ] || continue
    if vc env rm "$name" "$TARGET" --yes >/dev/null 2>&1; then echo "- removed $name from $TARGET (this run created it)." >&2
    else echo "- $name was created by this run and may still be set in $TARGET: check 'vercel env ls $TARGET' and remove it." >&2; fi
  done
  [ ! -f "$dir/key.json" ] || echo "- the key file was KEPT (mode 600): $dir/key.json. Delete it with '$0 cleanup $dir' only once the key is dealt with." >&2
  echo "- the Shell is still paused and cannot send. Fix the cause, then run '$0 install' again." >&2
  exit "$status"
}
trap 'on_fail $LINENO' ERR
trap 'on_fail $LINENO 130' INT
trap 'on_fail $LINENO 143' TERM

# ---- From here a key may exist at any instant. ----
stage="create access key"
may_have_key=1
aws iam create-access-key --user-name "$USER_NAME" --output json >"$dir/key.json"
chmod 600 "$dir/key.json"
key_id="$(jq -er '.AccessKey.AccessKeyId | select(type=="string" and length>0)' "$dir/key.json")"
stage="validate access key"
jq -e '.AccessKey.SecretAccessKey | type=="string" and length>0' "$dir/key.json" >/dev/null

put() { # NAME JQ-PATH : value goes through stdin only
  stage="upload $1"
  local out status=0
  out="$(jq -er "$2 | select(type==\"string\" and length>0)" "$dir/key.json" | tr -d '\n' | vc env add "$1" "$TARGET" --sensitive 2>&1)" || status=$?
  if [ "$status" = 0 ]; then
    owned+=("$1")
  elif printf '%s' "$out" | grep -qi 'already exists'; then
    echo "variable $1 already exists in $TARGET (created by someone else since the preflight); it was NOT touched." >&2
    return 1
  else
    attempted+=("$1")
    return 1
  fi
}
put "$ID_NAME" .AccessKey.AccessKeyId
put "$SECRET_NAME" .AccessKey.SecretAccessKey

stage="verify uploads"
listing="$(list_env)"
for name in "$ID_NAME" "$SECRET_NAME"; do
  printf '%s\n' "$listing" | awk -v n="$name" '$1==n' | grep -qi "$TARGET" \
    || { echo "variable $name not found in $TARGET after upload" >&2; false; }
done

trap - ERR INT TERM
echo "installed and verified (names and target only): $ID_NAME, $SECRET_NAME in $TARGET; access key id $key_id"
echo "The key file is kept for the activation probe: $dir/key.json (mode 600)."
echo "After the probe, run: $0 cleanup $dir"

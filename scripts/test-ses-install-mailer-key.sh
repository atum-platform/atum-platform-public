#!/usr/bin/env bash
# Offline test of scripts/ses-install-mailer-key.sh with stub `aws` and `vercel` on PATH (no network, no AWS, no Vercel).
# Includes the fault injections of the PR #802 round-2 review: a signal landing right after a key was created,
# creation that fails after writing usable JSON, a key created with no JSON, an unreadable environment listing, and a
# conflicting pre-existing variable.
set -uo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/ses-install-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT
command -v jq >/dev/null || { echo "jq required" >&2; exit 2; }
mkdir -p "$work/bin"
SECRET='SECRETSENTINEL0123456789abcdefghijklmnopqrstuv'
KEYID='AKIATESTKEY000000001'
OLDKEY='AKIAOLDKEY0000000001'
ID_VAR=ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID
SECRET_VAR=ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY

# ---- aws stub. State: $STUB_DIR/keys (one id per line, with status in $STUB_DIR/inactive). ----
cat >"$work/bin/aws" <<STUB
#!/usr/bin/env bash
echo "aws \$*" >>"\$STUB_LOG"
case "\$*" in
  *list-access-keys*)
    [ "\${STUB_AWS_LIST_FAIL:-}" = 1 ] && exit 255
    [ "\${STUB_AWS_LIST_FAIL_AFTER_CREATE:-}" = 1 ] && [ -f "\$STUB_DIR/created" ] && exit 255
    tr '\n' ' ' <"\$STUB_DIR/keys"; echo ;;
  *create-access-key*)
    [ "\${STUB_AWS_CREATE_FAIL:-}" = 1 ] && exit 255
    echo $KEYID >>"\$STUB_DIR/keys"; : >"\$STUB_DIR/created"       # the key exists from this instant
    case "\${STUB_CREATE_MODE:-ok}" in
      ok) printf '{"AccessKey":{"UserName":"u","AccessKeyId":"$KEYID","Status":"Active","SecretAccessKey":"$SECRET"}}\n' ;;
      signal_after_json) printf '{"AccessKey":{"UserName":"u","AccessKeyId":"$KEYID","Status":"Active","SecretAccessKey":"$SECRET"}}\n'
        kill -\${STUB_SIGNAL:-TERM} \$PPID; sleep 0.2 ;;
      fail_with_json) printf '{"AccessKey":{"UserName":"u","AccessKeyId":"$KEYID","Status":"Active","SecretAccessKey":"$SECRET"}}\n'; exit 255 ;;
      signal_no_json) kill -\${STUB_SIGNAL:-TERM} \$PPID; sleep 0.2 ;;
      partial_json) printf '{"AccessKey":{"UserName":"u","AccessKeyId":"$KEYID"'; exit 255 ;;
    esac ;;
  *update-access-key*) [ "\${STUB_AWS_DEACTIVATE_FAIL:-}" = 1 ] && exit 255
    id="\$(printf '%s' "\$*" | sed -n 's/.*--access-key-id \([A-Z0-9]*\).*/\1/p')"; echo "\$id" >>"\$STUB_DIR/inactive" ;;
esac
STUB

# ---- vercel stub. State: $STUB_STATE (lines "var:NAME" are existing variables). ----
cat >"$work/bin/vercel" <<'STUB'
#!/usr/bin/env bash
echo "vercel $*" >>"$STUB_LOG"
sub="$1 $2"
case "$sub" in
  "env ls")
    n=$(( $(cat "$STUB_DIR/lscount" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$STUB_DIR/lscount"
    [ -n "${STUB_VERCEL_LS_FAIL_FROM:-}" ] && [ "$n" -ge "$STUB_VERCEL_LS_FAIL_FROM" ] && { echo "Error: network" >&2; exit 1; }
    [ "${STUB_VERCEL_LS_HIDES_FROM:-0}" != 0 ] && [ "$n" -ge "${STUB_VERCEL_LS_HIDES_FROM}" ] && exit 0
    [ -f "$STUB_STATE" ] || exit 0
    while read -r name; do [ "${name#var:}" != "$name" ] && echo "${name#var:}   Encrypted   Production   1m ago"; done <"$STUB_STATE" ;;
  "env add") name="$3"; cat >"$STUB_DIR/stdin-$name"
    if [ "${STUB_VERCEL_ADD_CONFLICT:-}" = "$name" ]; then   # someone else created it after the preflight
      echo "var:$name" >>"$STUB_STATE"; echo "Error: Variable already exists" >&2; exit 1; fi
    if [ "${STUB_VERCEL_ADD_PARTIAL:-}" = "$name" ]; then echo "var:$name" >>"$STUB_STATE"; echo "Error: connection reset" >&2; exit 1; fi
    if [ "${STUB_VERCEL_ADD_FAIL:-}" = "$name" ]; then echo "Error: 500" >&2; exit 1; fi
    echo "var:$name" >>"$STUB_STATE" ;;
  "env rm") name="$3"; grep -vx "var:$name" "$STUB_STATE" >"$STUB_STATE.new" || true; mv "$STUB_STATE.new" "$STUB_STATE" ;;
esac
STUB
chmod +x "$work/bin/aws" "$work/bin/vercel"

failures=0
case_dir() { rm -rf "$work/c"; mkdir -p "$work/c/tmp"; : >"$work/c/log"; : >"$work/c/state"; : >"$work/c/inactive"
  printf '%s\n' "${1:-}" | sed '/^$/d' >"$work/c/keys"; }
run() { # extra env passed as args
  env PATH="$work/bin:$PATH" STUB_LOG="$work/c/log" STUB_STATE="$work/c/state" STUB_DIR="$work/c" TMPDIR="$work/c/tmp" "$@" \
    "$repo/scripts/ses-install-mailer-key.sh" install >"$work/c/out" 2>&1
}
check() { if ! eval "$2"; then echo "FAIL: $1"; sed 's/^/    /' "$work/c/out"; failures=$((failures+1)); else echo "ok: $1"; fi; }
no_secret_leak() { ! grep -rq "$SECRET" "$work/c/out" "$work/c/log"; }
keyfile() { ls "$work/c/tmp"/atum-ses-mailer-key.*/key.json 2>/dev/null | head -1; }
inactive() { grep -qx "$1" "$work/c/inactive"; }
called() { grep -q -- "$1" "$work/c/log"; }
mode_of() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1"; }

# ---------------------------------------------------------------- success
case_dir; run; rc=$?
check "success: exit 0" "[ $rc = 0 ]"
check "success: both variables stored with the exact values via stdin" "[ \"\$(cat $work/c/stdin-$ID_VAR)\" = $KEYID ] && [ \"\$(cat $work/c/stdin-$SECRET_VAR)\" = $SECRET ]"
check "success: only the production target, sensitive" "! grep -E 'env add' $work/c/log | grep -v -- ' production ' && grep -c -- '--sensitive' $work/c/log | grep -qx 2"
check "success: the key file is kept at mode 600 in a 700 directory for the probe" "[ -n \"\$(keyfile)\" ] && [ \"\$(mode_of \"\$(keyfile)\")\" = 600 ] && [ \"\$(mode_of \"\$(dirname \"\$(keyfile)\")\")\" = 700 ]"
check "success: no deactivation, no secret in output or logs" "! called update-access-key && no_secret_leak"
dir="$(dirname "$(keyfile)")"
env PATH="$work/bin:$PATH" "$repo/scripts/ses-install-mailer-key.sh" cleanup "$dir" >/dev/null 2>&1
check "cleanup removes the key file and its directory" "[ ! -e \"$dir\" ]"
env PATH="$work/bin:$PATH" "$repo/scripts/ses-install-mailer-key.sh" cleanup /etc >/dev/null 2>&1
check "cleanup refuses a directory it did not make" "[ $? != 0 ] && [ -d /etc ]"

# ---------------------------------------------------------------- upload / verify failures (round 1)
case_dir; run STUB_VERCEL_ADD_FAIL=$SECRET_VAR; rc=$?
check "secret upload fails: non-zero, key inactive by id, id variable (created by this run) removed, key file kept 600" \
  "[ $rc != 0 ] && inactive $KEYID && called 'env rm $ID_VAR production' && ! grep -q var: $work/c/state && [ -n \"\$(keyfile)\" ] && [ \"\$(mode_of \"\$(keyfile)\")\" = 600 ] && grep -q INACTIVE $work/c/out && no_secret_leak"

case_dir; run STUB_VERCEL_LS_HIDES_FROM=2; rc=$?
check "verification failure (variable not visible after upload): fails closed, key inactive, both created variables removed" \
  "[ $rc != 0 ] && inactive $KEYID && called 'env rm $SECRET_VAR' && called 'env rm $ID_VAR' && [ -n \"\$(keyfile)\" ]"

case_dir; run STUB_VERCEL_ADD_FAIL=$ID_VAR STUB_AWS_DEACTIVATE_FAIL=1; rc=$?
check "a failed deactivation is reported loudly with the exact command and a non-zero exit" \
  "[ $rc != 0 ] && grep -q 'COULD NOT be deactivated' $work/c/out && grep -q 'update-access-key' $work/c/out"

case_dir; run STUB_AWS_CREATE_FAIL=1; rc=$?
check "key creation fails with nothing created: nothing uploaded, nothing to deactivate, non-zero" \
  "[ $rc != 0 ] && ! called 'env add' && ! called update-access-key && grep -q 'no new access key was found' $work/c/out"

case_dir; echo "var:$ID_VAR" >"$work/c/state"; run; rc=$?
check "preflight: existing variable refuses before creating any key" "[ $rc = 3 ] && ! called create-access-key"
case_dir "$OLDKEY
AKIAOLDKEY0000000002"; run; rc=$?
check "preflight: a user already holding two keys is refused" "[ $rc = 3 ] && ! called create-access-key"

# ---------------------------------------------------------------- R2-N1: interruption during key creation
for sig in TERM INT; do
  case_dir "$OLDKEY"; run STUB_CREATE_MODE=signal_after_json STUB_SIGNAL=$sig; rc=$?
  check "$sig right after the key is created (reviewer probe): NON-ZERO exit, key made inactive, old key untouched, recovery file kept 600, no uploads" \
    "[ $rc != 0 ] && inactive $KEYID && ! inactive $OLDKEY && [ -n \"\$(keyfile)\" ] && [ \"\$(mode_of \"\$(keyfile)\")\" = 600 ] && ! called 'env add' && grep -q 'INACTIVE' $work/c/out && no_secret_leak"
done

case_dir "$OLDKEY"; run STUB_CREATE_MODE=fail_with_json; rc=$?
check "create exits non-zero but wrote usable JSON: the id is recovered from the file and the key is made inactive" \
  "[ $rc != 0 ] && inactive $KEYID && ! inactive $OLDKEY && [ -n \"\$(keyfile)\" ]"

case_dir "$OLDKEY"; run STUB_CREATE_MODE=signal_no_json; rc=$?
check "signal while a key exists but no JSON was written: the key is found by diffing against the preflight snapshot and made inactive" \
  "[ $rc != 0 ] && inactive $KEYID && ! inactive $OLDKEY && ! called 'env add'"

case_dir "$OLDKEY"; run STUB_CREATE_MODE=partial_json; rc=$?
check "truncated JSON from a failed create: the key is found by snapshot diff and made inactive" \
  "[ $rc != 0 ] && inactive $KEYID && ! inactive $OLDKEY"

case_dir "$OLDKEY"; run STUB_CREATE_MODE=signal_no_json STUB_AWS_LIST_FAIL_AFTER_CREATE=1; rc=$?
check "no JSON AND the key list is unreadable: non-zero, says a key MAY be active, never claims success, gives the reconcile commands" \
  "[ $rc != 0 ] && grep -q 'MAY exist and be ACTIVE' $work/c/out && grep -q 'list-access-keys' $work/c/out && ! grep -qi 'installed and verified' $work/c/out"

# a signal while uploading also ends non-zero with the key inactive: reuse a failing add to stand in (signals share the handler)
case_dir "$OLDKEY"; run STUB_VERCEL_ADD_PARTIAL=$ID_VAR; rc=$?
check "ambiguous add failure that did create the variable: non-zero, key inactive, the variable (absent at preflight, present now) removed" \
  "[ $rc != 0 ] && inactive $KEYID && called 'env rm $ID_VAR production' && ! grep -q var: $work/c/state"

# ---------------------------------------------------------------- R2-N2: failed discovery must not delete existing state
case_dir; echo "var:$ID_VAR" >"$work/c/state"; run STUB_VERCEL_LS_FAIL_FROM=1 STUB_VERCEL_ADD_CONFLICT=$ID_VAR; rc=$?
check "environment listing fails before any write (reviewer probe): aborts, creates no key, writes nothing, removes nothing, existing variable intact" \
  "[ $rc = 3 ] && ! called create-access-key && ! called 'env add' && ! called 'env rm' && grep -qx 'var:$ID_VAR' $work/c/state && grep -q 'could not list' $work/c/out"

case_dir; run STUB_VERCEL_ADD_CONFLICT=$ID_VAR; rc=$?
check "an existing variable appears between preflight and add (explicit conflict): it is NOT removed, key inactive, non-zero" \
  "[ $rc != 0 ] && inactive $KEYID && ! called 'env rm' && grep -qx 'var:$ID_VAR' $work/c/state && grep -q 'NOT touched' $work/c/out"

case_dir; run STUB_VERCEL_ADD_CONFLICT=$SECRET_VAR; rc=$?
check "conflict on the second variable: only the first (created by this run) is removed; the conflicting one is untouched" \
  "[ $rc != 0 ] && called 'env rm $ID_VAR production' && ! called 'env rm $SECRET_VAR' && grep -qx 'var:$SECRET_VAR' $work/c/state && ! grep -qx 'var:$ID_VAR' $work/c/state"

case_dir; run STUB_VERCEL_ADD_PARTIAL=$ID_VAR STUB_VERCEL_LS_FAIL_FROM=2; rc=$?
check "ambiguous add failure and the cleanup listing is unreadable: nothing is removed, and the output says to check by hand" \
  "[ $rc != 0 ] && inactive $KEYID && ! called 'env rm' && grep -q 'NOT removed' $work/c/out"

case_dir; echo "var:ATUM_UNRELATED" >"$work/c/state"; run STUB_VERCEL_ADD_FAIL=$SECRET_VAR; rc=$?
check "unrelated existing variables are never touched" "[ $rc != 0 ] && grep -qx 'var:ATUM_UNRELATED' $work/c/state && ! called 'env rm ATUM_UNRELATED'"

[ "$failures" = 0 ] && echo "SES_INSTALL_MAILER_KEY_TESTS_OK" || { echo "$failures failure(s)"; exit 1; }

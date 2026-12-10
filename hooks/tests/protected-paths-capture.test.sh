#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
#
# Regression test for #884 (#883 part a) -- hooks/protected-paths-capture.sh
# (PostToolUse / AskUserQuestion) and hooks/lib/protected-paths-record.sh: capture of
# an affirmative main-session protected-paths answer into an HMAC-signed record, and
# the separation between protected-paths and size-waiver records.
#
# Hermetic: ATELIER_CONFIG_DIR and CLAUDE_PROJECT_DIR point at a temp dir;
# CLAUDE_CODE_BRIDGE_SESSION_ID is cleared. Requires jq and openssl.
#
# Run:  hooks/tests/protected-paths-capture.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="$REPO_ROOT/hooks/protected-paths-capture.sh"
FIX="$REPO_ROOT/hooks/tests/fixtures"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq required"; exit 0; }
command -v openssl >/dev/null 2>&1 || { echo "SKIP: openssl required"; exit 0; }

TMP="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }
check() { local n="$1"; shift; if "$@"; then pass "$n"; else fail "$n"; fi; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

unset CLAUDE_CODE_BRIDGE_SESSION_ID
export CLAUDE_PLUGIN_ROOT="$REPO_ROOT"

fresh_env() {
  local d; d="$(mktemp -d "$TMP/env.XXXXXX")"
  export ATELIER_CONFIG_DIR="$d/cfg" CLAUDE_PROJECT_DIR="$d/wt"
  mkdir -p "$ATELIER_CONFIG_DIR" "$CLAUDE_PROJECT_DIR"
  ROOT="$ATELIER_CONFIG_DIR/state/consent"
  LEDGER="$ROOT/ledger.jsonl"
  KEY="$ROOT/protected-paths-approval.key"
}

# lib <bash code>: run code with both record libraries sourced.
lib() {
  bash -c 'source "$1/hooks/lib/log-decision.sh"; source "$1/hooks/lib/protected-paths-record.sh"; shift; eval "$1"' _ "$REPO_ROOT" "$1"
}

SHA="0123456789abcdef0123456789abcdef01234567"
SHA2="fedcba9876543210fedcba9876543210fedcba98"
REPO="AkaLab-Tech/atelier"
YES_EN="Yes, approve these protected paths"
YES_ES="Sí, apruebo estos archivos protegidos"
PATHS=("package.json" ".github/workflows/ci.yml")
DG="$(lib 'ppr_digest package.json .github/workflows/ci.yml')"
MARK="[atelier protected-paths $REPO#9999 @$SHA paths:$DG n=2]"

payload() { # question answer [extra jq filter]
  jq -c --arg q "$1" --arg a "$2" '
    .tool_input.questions[0].question = $q
    | .tool_response.questions[0].question = $q
    | .tool_input.answers = {($q): $a}
    | .tool_response.answers = {($q): $a}
    | '"${3:-.}" "$FIX/askuserquestion-posttooluse-main.json"
}
run() { printf '%s' "$1" | bash "$HOOK" >"$TMP/out" 2>"$TMP/err"; RC=$?; }
rec() { printf '%s/protected-paths-approvals/%s__%s.json' "$ROOT" "${REPO/\//__}" "${1:-9999}"; }
nledger() { if [ -f "$LEDGER" ]; then grep -c "\"event\":\"$1\"" "$LEDGER"; else echo 0; fi; }
nrecords() { find "$ROOT/protected-paths-approvals" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }

QMAIN="Approve these? $MARK"

echo "== digest and marker helpers =="
check "digest is 12 hex" bash -c '[[ "$1" =~ ^[0-9a-f]{12}$ ]]' _ "$DG"
check "digest is order independent" test "$DG" = "$(lib 'ppr_digest .github/workflows/ci.yml package.json')"
check "digest changes with the list" test "$DG" != "$(lib 'ppr_digest package.json')"
check "marker format" test "$(lib "ppr_marker $REPO 9999 $SHA $DG 2")" = "$MARK"

echo "== capture: affirmative answer in both languages =="
for yes in "$YES_EN" "$YES_ES"; do
  fresh_env
  run "$(payload "$QMAIN" "$yes")"
  R="$(rec)"
  check "[$yes] exit 0" test "$RC" = 0
  check "[$yes] record exists" test -f "$R"
  check "[$yes] record fields" jq -e --arg sha "$SHA" --arg dg "$DG" --arg q "$QMAIN" --arg a "$yes" '
    .v=="ppr1" and .repo=="AkaLab-Tech/atelier" and .pr==9999 and .head_sha==$sha
    and .paths_digest==$dg and .n==2 and .question==$q and .answer==$a
    and .session_id=="00000000-0000-0000-0000-000000000000"
    and .source=="askuserquestion-posttooluse"
    and (.captured_at|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$"))
    and (.hmac|test("^[0-9a-f]{64}$"))' "$R" >/dev/null
  check "[$yes] record mode 0600" test "$(mode_of "$R")" = 600
  check "[$yes] key mode 0600" test "$(mode_of "$KEY")" = 600
  check "[$yes] ppr_verify accepts" lib "ppr_verify '$R'"
  check "[$yes] ledger protected-paths-capture" test "$(nledger protected-paths-capture)" = 1
  check "[$yes] systemMessage emitted" bash -c 'jq -e ".systemMessage|test(\"recorded protected-paths approval\")" "$1" >/dev/null' _ "$TMP/out"
done

echo "== HMAC: independent recomputation, prefix ppr1, own key =="
canon="$(jq -j '"ppr1\u001f"+([.repo,.pr,.head_sha,.paths_digest,.n,.question,.answer,.session_id,.captured_at]|map(tostring)|join("\u001f"))' "$R")"
want="$(printf '%s' "$canon" | openssl dgst -sha256 -hmac "$(cat "$KEY")" | awk '{print $NF}')"
check "HMAC matches recomputation with the key" test "$want" = "$(jq -r .hmac "$R")"
check "no size-waiver key created" test ! -e "$ROOT/size-waiver.key"
for f in .head_sha .paths_digest .n .repo .pr .answer; do
  t="$TMP/tamper.json"
  case "$f" in
    .n|.pr) jq "$f=12345" "$R" >"$t" ;;
    .head_sha) jq --arg v "$SHA2" "$f=\$v" "$R" >"$t" ;;
    *) jq --arg v "zzzzzzzzzzzz" "$f=\$v" "$R" >"$t" ;;
  esac
  check "ppr_verify rejects edited $f" bash -c '! { source "$1/hooks/lib/protected-paths-record.sh"; ppr_verify "$2"; }' _ "$REPO_ROOT" "$t"
done
k1="$(cat "$KEY")"
run "$(payload "Again? [atelier protected-paths $REPO#9998 @$SHA2 paths:$DG n=2]" "$YES_EN")"
check "key reused on second capture" test "$k1" = "$(cat "$KEY")"
check "second PR record written" test -f "$(rec 9998)"

echo "== re-capture replaces the record (new head sha) =="
run "$(payload "Approve these? [atelier protected-paths $REPO#9999 @$SHA2 paths:$DG n=2]" "$YES_EN")"
check "record has new sha" test "$(jq -r .head_sha "$R")" = "$SHA2"
check "replaced record verifies" lib "ppr_verify '$R'"
check "no leftover temp files" test -z "$(find "$ROOT/protected-paths-approvals" -name '.tmp.*' 2>/dev/null)"
check "exactly two records" test "$(nrecords)" = 2
before="$(cat "$R")"
run "$(payload "$QMAIN" "No")"
check "decline leaves record unchanged" test "$before" = "$(cat "$R")"

echo "== no record cases =="
no_record() { # name payload [ledger-event]
  fresh_env
  run "$2"
  if [ "$RC" = 0 ] && [ "$(nrecords)" = 0 ]; then pass "no record: $1"; else fail "no record: $1 (rc=$RC, records=$(nrecords))"; fi
  if [ -n "${3:-}" ]; then check "ledger $3 logged: $1" test "$(nledger "$3")" = 1; fi
}
no_record "subagent payload (agent_id)" "$(payload "$QMAIN" "$YES_EN" '.agent_id="agent-123"')" protected-paths-reject
no_record "decline No" "$(payload "$QMAIN" "No")" protected-paths-decline
no_record "free-text Other answer" "$(payload "$QMAIN" "sure, approve them all")" protected-paths-decline
no_record "label with trailing text" "$(payload "$QMAIN" "$YES_EN please")" protected-paths-decline
no_record "size-waiver label on protected-paths question" "$(payload "$QMAIN" "Yes, waive the size limit")" protected-paths-decline
no_record "lowercase label" "$(payload "$QMAIN" "yes, approve these protected paths")" protected-paths-decline
no_record "unmarked question" "$(payload "Approve protected paths?" "$YES_EN")"
no_record "size-waiver marker only" "$(payload "Q [atelier size-waiver $REPO#9999 @$SHA 300L/12F]" "$YES_EN")"
no_record "short sha" "$(payload "Q [atelier protected-paths $REPO#9999 @0123456789abcdef paths:$DG n=2]" "$YES_EN")"
no_record "uppercase sha" "$(payload "Q [atelier protected-paths $REPO#9999 @$(printf %s "$SHA" | tr a-f A-F) paths:$DG n=2]" "$YES_EN")"
no_record "short digest" "$(payload "Q [atelier protected-paths $REPO#9999 @$SHA paths:abc n=2]" "$YES_EN")"
no_record "missing count" "$(payload "Q [atelier protected-paths $REPO#9999 @$SHA paths:$DG]" "$YES_EN")"
no_record "non-numeric pr" "$(payload "Q [atelier protected-paths $REPO#abc @$SHA paths:$DG n=2]" "$YES_EN")"
no_record "non-AskUserQuestion tool" "$(payload "$QMAIN" "$YES_EN" '.tool_name="Bash"')"
no_record "answer keyed by another question" "$(payload "$QMAIN" "$YES_EN" '.tool_response.answers = {"other question": "Yes, approve these protected paths"}')"
no_record "pre-filled tool_input answer only" "$(payload "$QMAIN" "$YES_EN" '.tool_response.answers = {}')"

echo "== ppr_question: generated question round-trips through the hook =="
for lang in en es; do
  fresh_env
  qj="$(lib "ppr_question $REPO 777 $SHA $lang package.json .github/workflows/ci.yml")"
  q="$(printf '%s' "$qj" | jq -r '.[0].question')"
  y="$(printf '%s' "$qj" | jq -r '.[0].options[0].label')"
  check "[$lang] question lists every held path" bash -c 'grep -qF -- "- package.json" <<<"$1" && grep -qF -- "- .github/workflows/ci.yml" <<<"$1"' _ "$q"
  check "[$lang] affirmative label is the closed set" bash -c '[ "$1" = "$2" ] || [ "$1" = "$3" ]' _ "$y" "$YES_EN" "$YES_ES"
  run "$(payload "$q" "$y")"
  check "[$lang] generated question captured" test -f "$(rec 777)"
  check "[$lang] digest bound to the held list" test "$(jq -r .paths_digest "$(rec 777)")" = "$DG"
  check "[$lang] count bound" test "$(jq -r .n "$(rec 777)")" = 2
done

echo "== cross-verification: size-waiver and protected-paths never verify as each other =="
fresh_env
run "$(payload "$QMAIN" "$YES_EN")"
PR_REC="$(rec)"
SW_Q="Waive? [atelier size-waiver $REPO#9999 @$SHA 300L/12F]"
lib "swr_write $REPO 9999 $SHA 300 12 '$SW_Q' 'Yes, waive the size limit' sid 2026-01-01T00:00:00Z"
SW_REC="$ROOT/size-waivers/${REPO/\//__}__9999.json"
check "size record exists" test -f "$SW_REC"
check "swr_verify accepts size record" lib "swr_verify '$SW_REC'"
check "ppr_verify accepts protected-paths record" lib "ppr_verify '$PR_REC'"
check "ppr_verify rejects a size record" bash -c '! { source "$1/hooks/lib/protected-paths-record.sh"; ppr_verify "$2"; }' _ "$REPO_ROOT" "$SW_REC"
check "swr_verify rejects a protected-paths record" bash -c '! { source "$1/hooks/lib/size-waiver-record.sh"; swr_verify "$2"; }' _ "$REPO_ROOT" "$PR_REC"
check "keys are distinct" test "$(cat "$ROOT/size-waiver.key")" != "$(cat "$KEY")"
# Same fields, signed with the other key/prefix: re-labelled records must still fail.
relabel="$TMP/relabel.json"
jq '.v="1"' "$PR_REC" >"$relabel"
check "ppr_verify ignores the unsigned v field (HMAC covers the signed fields)" lib "ppr_verify '$relabel'"
forged="$TMP/forged.json"
jq -n --slurpfile s "$SW_REC" '$s[0] | {v:"ppr1",repo,pr,head_sha,paths_digest:"000000000000",n:2,question,answer,session_id,captured_at,source,hmac}' >"$forged"
check "size hmac grafted onto a ppr-shaped record fails ppr_verify" bash -c '! { source "$1/hooks/lib/protected-paths-record.sh"; ppr_verify "$2"; }' _ "$REPO_ROOT" "$forged"

echo "== size-waiver parameterised key/hmac keep defaults =="
fresh_env
check "swr_key default creates size-waiver.key" bash -c 'source "$1/hooks/lib/size-waiver-record.sh"; k="$(swr_key)"; [ "$k" = "$(cat "$2/size-waiver.key")" ]' _ "$REPO_ROOT" "$ROOT"
check "swr_hmac default equals explicit default key file" bash -c 'source "$1/hooks/lib/size-waiver-record.sh"; [ "$(swr_hmac abc)" = "$(swr_hmac abc "$2/size-waiver.key")" ]' _ "$REPO_ROOT" "$ROOT"
check "swr_hmac with other key file differs" bash -c 'source "$1/hooks/lib/size-waiver-record.sh"; [ "$(swr_hmac abc)" != "$(swr_hmac abc "$2/other.key")" ]' _ "$REPO_ROOT" "$ROOT"
check "swr_key with explicit file is 0600" bash -c 'source "$1/hooks/lib/size-waiver-record.sh"; swr_key "$2/x/y.key" >/dev/null; [ "$(stat -c %a "$2/x/y.key" 2>/dev/null || stat -f %Lp "$2/x/y.key")" = 600 ]' _ "$REPO_ROOT" "$ROOT"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; else echo "FAILED: $fails"; exit 1; fi

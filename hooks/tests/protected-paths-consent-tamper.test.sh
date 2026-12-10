#!/usr/bin/env bash
# shellcheck disable=SC2016
#
# Regression test for #884 (#883 part a) -- hooks/block-consent-tamper.sh blocks
# Bash/Edit/Write/Read addressed at the protected-paths approval records and key.
#
# Hermetic: temp ATELIER_CONFIG_DIR / CLAUDE_PROJECT_DIR. Requires jq.
#
# Run:  hooks/tests/protected-paths-consent-tamper.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="$REPO_ROOT/hooks/block-consent-tamper.sh"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq required"; exit 0; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export ATELIER_CONFIG_DIR="$TMP/cfg" CLAUDE_PROJECT_DIR="$TMP/wt"
mkdir -p "$ATELIER_CONFIG_DIR" "$CLAUDE_PROJECT_DIR"
CONSENT="$ATELIER_CONFIG_DIR/state/consent"
REC="$CONSENT/protected-paths-approvals/AkaLab-Tech__atelier__9999.json"
KEY="$CONSENT/protected-paths-approval.key"
DIR="$CONSENT/protected-paths-approvals"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

run_hook() { # tool input_json -> rc
  jq -cn --arg t "$1" --argjson i "$2" '{tool_name:$t, tool_input:$i}' \
    | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$HOOK" >/dev/null 2>"$TMP/stderr"
  echo "$?"
}
blocks() { # name tool input_json
  local rc; rc="$(run_hook "$2" "$3")"
  if [ "$rc" = 2 ] && grep -q 'atelier:block-consent-tamper BLOCKED' "$TMP/stderr"; then pass "block: $1"; else fail "block: $1 (exit=$rc)"; fi
}
allows() {
  local rc; rc="$(run_hook "$2" "$3")"
  if [ "$rc" = 0 ]; then pass "allow: $1"; else fail "allow: $1 (exit=$rc)"; fi
}
bash_in() { jq -cn --arg c "$1" '{command:$c}'; }
fp() { jq -cn --arg p "$1" '{file_path:$p}'; }

echo "== file tools on the record and key =="
for tool in Read Write Edit; do
  blocks "$tool record" "$tool" "$(jq -cn --arg p "$REC" '{file_path:$p,content:"{}",old_string:"a",new_string:"b"}')"
  blocks "$tool key" "$tool" "$(jq -cn --arg p "$KEY" '{file_path:$p,content:"k",old_string:"a",new_string:"b"}')"
  blocks "$tool approvals dir file" "$tool" "$(jq -cn --arg p "$DIR/new.json" '{file_path:$p,content:"{}",old_string:"a",new_string:"b"}')"
done

echo "== Bash addressing the record and key =="
blocks "cat record" Bash "$(bash_in "cat $REC")"
blocks "cat key" Bash "$(bash_in "cat $KEY")"
blocks "redirect forged record" Bash "$(bash_in "echo '{}' > $REC")"
blocks "tee record" Bash "$(bash_in "echo '{}' | tee $REC")"
blocks "cp over key" Bash "$(bash_in "cp /tmp/x $KEY")"
blocks "rm record" Bash "$(bash_in "rm -f $REC")"
blocks "ls approvals dir" Bash "$(bash_in "ls $DIR")"
blocks "mv into approvals dir" Bash "$(bash_in "mv /tmp/f.json $DIR/f.json")"
blocks "cat key via absolute config path" Bash "$(bash_in "cat $CONSENT/protected-paths-approval.key")"

echo "== unrelated calls stay allowed =="
allows "Read unrelated file" Read "$(fp "$TMP/wt/README.md")"
allows "Bash echo mention in text" Bash "$(bash_in "echo protected-paths-approval.key is guarded")"
allows "Bash ls worktree" Bash "$(bash_in "ls $TMP/wt")"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; else echo "FAILED: $fails"; exit 1; fi

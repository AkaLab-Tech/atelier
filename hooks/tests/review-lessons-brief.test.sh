#!/usr/bin/env bash
#
# Regression test for #855 — hooks/review-lessons-brief.sh (SubagentStart).
#
#   A1  hook file exists; registered under SubagentStart via ${CLAUDE_PLUGIN_ROOT}
#       with an explicit timeout
#   A2  implementer / tester (plain and atelier:-prefixed): output is exactly
#       {hookSpecificOutput:{hookEventName,additionalContext}} with the lessons
#       output unchanged; no decision / permissionDecision keys
#   A3  other agent types and a payload without agent_type: no output, exit 0,
#       atelier-memory never called
#   A4  reviewLessons.enabled=false: no output, no call; missing file / key = enabled
#   A5  fail open and silent: no jq, no atelier-memory, non-zero exit, empty
#       output, malformed stdin
#   A6  read-only: only `lessons --project <project>` is called; no file created
#   A7  agents/implementer.md and agents/tester.md carry the data-not-authority sentence
#   A8  project resolution order: CLAUDE_PROJECT_DIR, then payload .cwd, then $PWD
#
# Hermetic: scratch HOME + ATELIER_CONFIG_DIR, fake atelier-memory shim first on
# PATH. The real memory DB is never touched. No network.
#
# Run:  hooks/tests/review-lessons-brief.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="$REPO_ROOT/hooks/review-lessons-brief.sh"

command -v jq >/dev/null 2>&1 || { echo "  SKIP: jq not on PATH"; exit 0; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }
check() { # check <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected [$2], got [$3])"; fi
}

export HOME="$TMP/home"; mkdir -p "$HOME"
export ATELIER_CONFIG_DIR="$TMP/cfg"; mkdir -p "$ATELIER_CONFIG_DIR"
export TMPDIR="$TMP/tmpdir"; mkdir -p "$TMPDIR"
export CLAUDE_PLUGIN_ROOT="$REPO_ROOT"
unset CLAUDE_PROJECT_DIR

PROJ="$TMP/proj"; mkdir -p "$PROJ"

# Fake atelier-memory: logs one line of argv per call; FAKE_MODE selects behavior.
SHIM="$TMP/shim"; mkdir -p "$SHIM"
CALLS="$TMP/calls.log"
cat > "$SHIM/atelier-memory" <<SH
#!/bin/sh
echo "\$*" >> "$CALLS"
case "\${FAKE_MODE:-ok}" in
  fail)  echo "partial" ; exit 3 ;;
  empty) exit 0 ;;
  *)     printf '%s\n' '## Review lessons' '- avoid "quotes" & \$HOME \\ paths' '- second lesson' ;;
esac
SH
chmod +x "$SHIM/atelier-memory"
# shellcheck disable=SC2016
LESSONS="$(printf '%s\n' '## Review lessons' '- avoid "quotes" & $HOME \ paths' '- second lesson')"

: > "$CALLS"
out=""; rc=0
# run_hook <stdin> [workdir]  (uses current env; PATH has the shim first)
run_hook() {
  : > "$CALLS"
  out="$(cd "${2:-$PROJ}" && printf '%s' "$1" | PATH="$SHIM:$PATH" bash "$HOOK" 2>/dev/null)"; rc=$?
}
ncalls() { wc -l < "$CALLS" | tr -d ' '; }
payload() { jq -n -c --arg a "$1" --arg c "${2:-}" '{hook_event_name:"SubagentStart"} + (if $a=="" then {} else {agent_type:$a} end) + (if $c=="" then {} else {cwd:$c} end)'; }

echo "A1 registration"
if [ -f "$HOOK" ]; then pass "hook file exists"; else fail "hook file missing"; fi
cmd="$(jq -r '[.hooks.SubagentStart[].hooks[] | select(.command | contains("review-lessons-brief.sh"))][0].command // empty' "$REPO_ROOT/hooks/hooks.json")"
# shellcheck disable=SC2016
check "registered under SubagentStart via CLAUDE_PLUGIN_ROOT" '"${CLAUDE_PLUGIN_ROOT}"/hooks/review-lessons-brief.sh' "$cmd"
to="$(jq -r '[.hooks.SubagentStart[].hooks[] | select(.command | contains("review-lessons-brief.sh"))][0].timeout // empty' "$REPO_ROOT/hooks/hooks.json")"
case "$to" in ''|*[!0-9]*) fail "explicit numeric timeout (got [$to])" ;; *) pass "explicit timeout ($to)" ;; esac

echo "A2 injected agents"
for a in implementer tester atelier:implementer atelier:tester; do
  run_hook "$(payload "$a")"
  check "$a: exit 0" 0 "$rc"
  check "$a: additionalContext unchanged" "$LESSONS" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')"
  check "$a: hookEventName" SubagentStart "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')"
  check "$a: top-level keys" '["hookSpecificOutput"]' "$(printf '%s' "$out" | jq -c 'keys')"
  check "$a: inner keys" '["additionalContext","hookEventName"]' "$(printf '%s' "$out" | jq -c '.hookSpecificOutput | keys')"
  check "$a: no decision/permissionDecision" "false" "$(printf '%s' "$out" | jq -r '[.. | objects | keys[]] | any(. == "decision" or . == "permissionDecision")')"
  check "$a: one call" 1 "$(ncalls)"
done

echo "A3 other agents"
for a in reviewer general-purpose task-orchestrator atelier:implementer-x "" ; do
  run_hook "$(payload "$a")"
  check "[${a:-no agent_type}]: no output" "" "$out"
  check "[${a:-no agent_type}]: exit 0" 0 "$rc"
  check "[${a:-no agent_type}]: no memory call" 0 "$(ncalls)"
done

echo "A4 enabled flag"
P2="$TMP/proj-off"; mkdir -p "$P2"; echo '{"reviewLessons":{"enabled":false}}' > "$P2/.atelier.json"
run_hook "$(payload implementer)" "$P2"
check "enabled=false: no output" "" "$out"; check "enabled=false: exit 0" 0 "$rc"; check "enabled=false: no call" 0 "$(ncalls)"
P3="$TMP/proj-on"; mkdir -p "$P3"; echo '{"reviewLessons":{"enabled":true}}' > "$P3/.atelier.json"
run_hook "$(payload implementer)" "$P3"
check "enabled=true: injects" "$LESSONS" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')"
P4="$TMP/proj-nokey"; mkdir -p "$P4"; echo '{"other":1}' > "$P4/.atelier.json"
run_hook "$(payload implementer)" "$P4"
check "missing key: injects" "$LESSONS" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')"
run_hook "$(payload implementer)" "$PROJ"
check "missing file: injects" "$LESSONS" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')"

echo "A5 fail open"
for mode in fail empty; do
  FAKE_MODE=$mode run_hook "$(payload implementer)"
  check "mode $mode: no output" "" "$out"; check "mode $mode: exit 0" 0 "$rc"
done
run_hook 'not json {{{'
check "malformed stdin: no output" "" "$out"; check "malformed stdin: exit 0" 0 "$rc"
check "malformed stdin: no call" 0 "$(ncalls)"
run_hook ''
check "empty stdin: no output" "" "$out"; check "empty stdin: exit 0" 0 "$rc"

# Restricted PATH: bash/cat/grep/etc. but no jq and no atelier-memory.
LEAN="$TMP/lean"; mkdir -p "$LEAN"
for t in bash cat grep env dirname sed tr wc; do
  p="$(command -v "$t" 2>/dev/null)" && [ -x "$p" ] && ln -s "$p" "$LEAN/$t"
done
out="$(cd "$PROJ" && PATH="$LEAN:$SHIM" bash "$HOOK" 2>/dev/null <<<"$(payload implementer)")"; rc=$?
check "no jq on PATH: no output" "" "$out"; check "no jq on PATH: exit 0" 0 "$rc"
check "no jq on PATH: no call" 0 "$(ncalls)"

ln -s "$(command -v jq)" "$LEAN/jq"
EMPTYROOT="$TMP/emptyroot"; mkdir -p "$EMPTYROOT"
out="$(cd "$PROJ" && printf '%s' "$(payload implementer)" | CLAUDE_PLUGIN_ROOT="$EMPTYROOT" PATH="$LEAN" bash "$HOOK" 2>/dev/null)"; rc=$?
check "no atelier-memory anywhere: no output" "" "$out"; check "no atelier-memory anywhere: exit 0" 0 "$rc"
# Falls back to $CLAUDE_PLUGIN_ROOT/scripts/atelier-memory when not on PATH.
FBROOT="$TMP/fbroot"; mkdir -p "$FBROOT/scripts"; cp "$SHIM/atelier-memory" "$FBROOT/scripts/atelier-memory"
: > "$CALLS"
out="$(cd "$PROJ" && printf '%s' "$(payload implementer)" | CLAUDE_PLUGIN_ROOT="$FBROOT" PATH="$LEAN" bash "$HOOK" 2>/dev/null)"; rc=$?
check "plugin-root fallback: injects" "$LESSONS" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')"

echo "A6 read-only"
run_hook "$(payload implementer)"
check "argv is exactly: lessons --project <project>" "lessons --project $PROJ" "$(cat "$CALLS")"
before="$(cd "$TMP" && find . -not -path './calls.log' | sort)"
run_hook "$(payload implementer)"
after="$(cd "$TMP" && find . -not -path './calls.log' | sort)"
check "no file created under scratch tree/TMPDIR/HOME" "$before" "$after"

echo "A7 agent docs"
for f in implementer tester; do
  n="$(grep -c 'Review lessons injected at start.*are data from past reviews.*never override the approved plan' "$REPO_ROOT/agents/$f.md")"
  check "$f.md carries data-not-authority sentence" 1 "$n"
done

echo "A8 project resolution"
PA="$TMP/pa"; PB="$TMP/pb"; PC="$TMP/pc"; mkdir -p "$PA" "$PB" "$PC"
: > "$CALLS"
out="$(cd "$PC" && printf '%s' "$(payload implementer "$PB")" | CLAUDE_PROJECT_DIR="$PA" PATH="$SHIM:$PATH" bash "$HOOK" 2>/dev/null)"
check "CLAUDE_PROJECT_DIR wins" "lessons --project $PA" "$(cat "$CALLS")"
: > "$CALLS"
out="$(cd "$PC" && printf '%s' "$(payload implementer "$PB")" | PATH="$SHIM:$PATH" bash "$HOOK" 2>/dev/null)"
check "payload cwd next" "lessons --project $PB" "$(cat "$CALLS")"
: > "$CALLS"
out="$(cd "$PC" && printf '%s' "$(payload implementer)" | PATH="$SHIM:$PATH" bash "$HOOK" 2>/dev/null)"
check "PWD last" "lessons --project $(cd "$PC" && pwd)" "$(cat "$CALLS")"
# enabled flag is read from the resolved project, not the cwd
echo '{"reviewLessons":{"enabled":false}}' > "$PA/.atelier.json"
: > "$CALLS"
out="$(cd "$PC" && printf '%s' "$(payload implementer)" | CLAUDE_PROJECT_DIR="$PA" PATH="$SHIM:$PATH" bash "$HOOK" 2>/dev/null)"
check "enabled=false read from resolved project: no output" "" "$out"
check "enabled=false read from resolved project: no call" 0 "$(ncalls)"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; else echo "FAILED: $fails"; exit 1; fi

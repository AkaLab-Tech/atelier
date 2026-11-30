# shellcheck shell=bash
#
# Shared driver for the #808 differential parts
# (hooks/tests/block-protected-push-differential-{base,hardening-a,hardening-b,
# hardening-c}.test.sh). Sourced, never run on its own, and deliberately not named
# *.test.sh so run-all.sh and CI never discover it.
#
# Differential test for #808 — hooks/block-protected-push.sh (this revision)
# versus a pinned pre-#808 baseline.
#
# The hardening only ever adds blocks: layer 1 is the baseline detection
# unchanged and layer 2 can only add. The parts pin that property over the whole
# existing corpus: each part runs one test file of the corpus (the #194 / #195 /
# #35 matrix, or one part of the #808 matrix) with BPP_HOOK pointing at a
# recording wrapper. For every command the test file feeds the hook (in the real
# cwd and repository state of that case) the wrapper runs BOTH the baseline hook
# and this revision's hook on the same payload and logs the two exit codes; the
# verdict the test file sees is this revision's.
#
# Asserted by every part over its corpus:
#   1. the test file still passes with this revision's verdicts;
#   2. no command the baseline blocks (exit 2) is allowed by this revision;
#   3. the corpus is non-trivial (the baseline blocks a real share of it, and
#      this revision blocks at least as many commands as the baseline does).
# The parts holding the #808 additions also assert that the hardening adds at
# least one block over the baseline.
#
# The baseline is the pre-#808 hook, committed as a fixture under
# hooks/tests/fixtures/block-protected-push-baseline/ (source commit recorded
# in the README there), or BPP_BASELINE_ROOT=<dir containing hooks/> when set.
# It never depends on a git ref, so it behaves the same in shallow and full
# clones. A missing fixture is a failure.
#
# Hermetic: no network, scratch dirs under mktemp -d.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

BASELINE_SHA="bb96cd11d20d93f12f816d3122c74ed27f35c9a0"
BASE_ROOT="${BPP_BASELINE_ROOT:-$REPO_ROOT/hooks/tests/fixtures/block-protected-push-baseline}"
DIFFLOG="$TMP/diff.log"

# --- locate the baseline hook tree -----------------------------------------------
bpp_diff_locate_baseline() { # $1 = 1 to run the fixture provenance check
  if [ ! -f "$BASE_ROOT/hooks/block-protected-push.sh" ] || [ ! -f "$BASE_ROOT/hooks/lib/log-decision.sh" ]; then
    fail "baseline hook fixture is missing under $BASE_ROOT"
    exit 1
  fi
  pass "baseline hook located"

  if [ "$1" = 1 ] && [ -z "${BPP_BASELINE_ROOT:-}" ]; then
    if git -C "$REPO_ROOT" cat-file -e "${BASELINE_SHA}^{commit}" 2>/dev/null; then
      if git -C "$REPO_ROOT" show "${BASELINE_SHA}:hooks/block-protected-push.sh" 2>/dev/null \
          | cmp -s - "$BASE_ROOT/hooks/block-protected-push.sh"; then
        pass "fixture is byte-identical to the hook at ${BASELINE_SHA:0:7}"
      else
        fail "fixture differs from the hook at ${BASELINE_SHA:0:7}"
      fi
    else
      echo "  NOTE: commit ${BASELINE_SHA:0:7} not present locally (shallow clone); fixture provenance check skipped"
    fi
  fi

  command -v jq >/dev/null 2>&1 || { fail "jq is required"; exit 1; }
}

# --- recording wrapper -----------------------------------------------------------
bpp_diff_make_wrapper() {
  : > "$DIFFLOG"
  cat > "$TMP/wrap.sh" <<'WRAP'
#!/usr/bin/env bash
# stdin = the hook payload. Runs the baseline and the head hook on it; records
# "<baseline rc> <head rc> <command, base64 of the first 200 bytes>"; exits with
# the head hook's code. stdout / stderr of the head hook are passed through.
payload="$(cat)"
base_rc=0; head_rc=0
CLAUDE_PLUGIN_ROOT="$BPP_BASE_ROOT" bash "$BPP_BASE_ROOT/hooks/block-protected-push.sh" \
  <<<"$payload" >/dev/null 2>&1 || base_rc=$?
CLAUDE_PLUGIN_ROOT="$BPP_HEAD_ROOT" bash "$BPP_HEAD_ROOT/hooks/block-protected-push.sh" \
  <<<"$payload" || head_rc=$?
cmd="$(printf '%s' "$payload" | jq -r '.tool_input.command // ""' 2>/dev/null | head -c 200 | base64 | tr -d '\n ')"
printf '%s %s %s\n' "$base_rc" "$head_rc" "$cmd" >> "$BPP_DIFF_LOG"
exit "$head_rc"
WRAP
  chmod +x "$TMP/wrap.sh"
}

bpp_diff_run_corpus() { # test-file → exit code of the file when run through the wrapper
  local f="$1" out rc
  out="$TMP/$(basename "$f").out"
  BPP_HOOK="$TMP/wrap.sh" BPP_NO_TIMING=1 BPP_BASE_ROOT="$BASE_ROOT" BPP_HEAD_ROOT="$REPO_ROOT" \
    BPP_DIFF_LOG="$DIFFLOG" bash "$f" >"$out" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "$(basename "$f") passes with this revision's verdicts through the wrapper"
  else
    fail "$(basename "$f") failed through the wrapper (rc=$rc); failing lines follow"
    grep 'FAIL' "$out" | head -20 | cut -c1-300
  fi
}

# --- analyse the log -------------------------------------------------------------
# $1 = minimum corpus size, $2 = minimum baseline blocks, $3 = 1 to require added >= 1
bpp_diff_analyse() {
  local min_total="$1" min_base="$2" require_added="$3"
  local total base_blocks head_blocks regress added errors
  total="$(wc -l < "$DIFFLOG" | tr -d ' ')"
  base_blocks="$(awk '$1 == 2 { n++ } END { print n + 0 }' "$DIFFLOG")"
  head_blocks="$(awk '$2 == 2 { n++ } END { print n + 0 }' "$DIFFLOG")"
  regress="$(awk '$1 == 2 && $2 != 2 { n++ } END { print n + 0 }' "$DIFFLOG")"
  added="$(awk '$1 != 2 && $2 == 2 { n++ } END { print n + 0 }' "$DIFFLOG")"
  errors="$(awk '($1 != 0 && $1 != 2) || ($2 != 0 && $2 != 2) { n++ } END { print n + 0 }' "$DIFFLOG")"

  printf '  corpus: %s commands; baseline blocks %s, this revision blocks %s (%s newly blocked)\n' \
    "$total" "$base_blocks" "$head_blocks" "$added"

  if [ "$total" -ge "$min_total" ]; then pass "corpus has $total commands (>= $min_total)"
  else fail "corpus too small: $total commands (expected >= $min_total)"; fi

  if [ "$base_blocks" -ge "$min_base" ]; then pass "baseline blocks $base_blocks of the corpus (>= $min_base)"
  else fail "baseline blocks only $base_blocks commands (expected >= $min_base); the baseline hook did not run as expected"; fi

  if [ "$regress" -eq 0 ]; then
    pass "every command the baseline blocks is also blocked by this revision (0 allowed by head)"
  else
    fail "$regress command(s) the baseline blocks are allowed by this revision:"
    awk '$1 == 2 && $2 != 2 { print $3 }' "$DIFFLOG" | head -20 | while read -r b; do
      printf '    %s\n' "$(printf '%s' "$b" | base64 -d 2>/dev/null | head -c 160)"
    done
  fi

  if [ "$head_blocks" -ge "$base_blocks" ]; then pass "this revision blocks at least as many commands as the baseline ($head_blocks >= $base_blocks)"
  else fail "this revision blocks fewer commands ($head_blocks) than the baseline ($base_blocks)"; fi

  if [ "$require_added" = 1 ]; then
    if [ "$added" -ge 1 ]; then pass "the hardening adds blocks over the baseline ($added newly blocked)"
    else fail "no command is newly blocked: the pinned pre-#808 baseline may have been altered or replaced"; fi
  fi

  if [ "$errors" -eq 0 ]; then pass "no hook run exited with a code other than 0 or 2"
  else
    fail "$errors hook run(s) exited with a code other than 0 or 2 (baseline rc, head rc, command):"
    awk '($1 != 0 && $1 != 2) || ($2 != 0 && $2 != 2) { print $1, $2, $3 }' "$DIFFLOG" | head -20 | while read -r b h c; do
      printf '    %s %s %s\n' "$b" "$h" "$(printf '%s' "$c" | base64 -d 2>/dev/null | head -c 160)"
    done
  fi
}

bpp_diff_finish() {
  echo
  if [ "$fails" -eq 0 ]; then
    echo "All #808 differential checks passed ($1)."
    exit 0
  else
    echo "$fails #808 differential check(s) FAILED ($1)."
    exit 1
  fi
}

#!/usr/bin/env bash
#
# Regression test for #868 — hooks/safe-commit.sh strip_message_payload()
# must stay linear on a long commit message. The strip removes each matched
# `-m`/`--message`/`-F`/`--file` flag+value pair from the command before the
# bypass-signature scan; the removal used `${out/"$m"/ }`, which is quadratic
# in bash 3.2 for a long literal pattern (same defect as #859 in
# block-protected-push.sh). The fix is prefix-and-slice. Asserts:
#
#   1. On a ~60 KB `git -C <wt> commit -m "<prose>"` whose prose repeats
#      bypass-flag spellings, the extracted strip leaves no bypass signature
#      (so the hook allows) within a tight CPU bound (SCM_STRIP_CPU_BOUND,
#      default 1.0 s; the old line alone costs several seconds, so going
#      back to it trips the bound). The whole hook is checked end to end on
#      a ~5 KB message (exit 0).
#   2. The same message followed by a real `--no-verify` outside it keeps
#      the signature (hook exit 2), bounded the same way.
#   3. Verdict equivalence with the pre-change strip: two `-m` messages,
#      glob characters in the message, `--message=` / `-F` / `--file=`
#      forms, and the attached-quote `-m"msg"` form (expectations are the
#      base-branch verdicts), each with and without a real bypass flag.
#
# The CPU bound is on the hook's user+sys time (bash `time`), not wall-clock,
# so overlapping shards do not make it flaky (#834); a 30 s wall-clock
# backstop still catches a hang. SCM_NO_TIMING=1 (a recording wrapper that
# runs more than one hook per payload) keeps the verdict checks and skips the
# time bounds. SCM_STRIP_HOOK overrides the hook under test (used to run this
# file against a copy holding the old line).
#
# Hermetic: throwaway git repos + a linked worktree, package managers shimmed
# on PATH as in safe-commit-bypass.test.sh. Requires git + jq.
#
# Run:  hooks/tests/safe-commit-message-strip.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/portable-timeout.sh
source "$REPO_ROOT/hooks/lib/portable-timeout.sh"
HOOK="${SCM_STRIP_HOOK:-$REPO_ROOT/hooks/safe-commit.sh}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

# --- package-manager shims (same as safe-commit-bypass.test.sh) -------------
SHIM_BIN="$TMP/bin"
mkdir -p "$SHIM_BIN"
for pm in pnpm npm yarn bun; do
  cat > "$SHIM_BIN/$pm" <<'SHIM'
#!/usr/bin/env bash
if [ "$1" = "run" ]; then
  script="$(jq -r --arg s "$2" '.scripts[$s] // empty' package.json 2>/dev/null)"
  [ -z "$script" ] && { echo "no script: $2" >&2; exit 1; }
  exec sh -c "$script"
fi
exit 0
SHIM
  chmod +x "$SHIM_BIN/$pm"
done
export PATH="$SHIM_BIN:$PATH"

# Main repo whose `typecheck` exits 0 (green gate), plus a pnpm lockfile.
make_project() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email t@t.t
  git -C "$dir" config user.name t
  cat > "$dir/package.json" <<'PKG'
{ "name": "fixture", "version": "0.0.0", "scripts": { "typecheck": "sh ./tc.sh" } }
PKG
  printf 'exit 0\n' > "$dir/tc.sh"
  : > "$dir/pnpm-lock.yaml"
  git -C "$dir" add -A
  git -C "$dir" commit -qm init
}

S="$TMP/s"; make_project "$S/main"
git -C "$S/main" worktree add -q -b task/strip "$S/wt"
printf 'console.log(1)\n' > "$S/wt/feature.js"
git -C "$S/wt" add -A
WT="$S/wt"

# Runs the hook on the command held in file $1 (payload JSON built with jq
# --rawfile so a 60 KB string never goes through argv). rc → "$1.rc",
# hook stderr → "$1.err".
rawfile_run() {
  local f="$1"
  jq -cn --rawfile c "$f" '{tool_name:"Bash", tool_input:{command:$c}}' > "$f.json"
  (
    cd "$S/main" || exit 99
    CLAUDE_PLUGIN_ROOT="$REPO_ROOT" CLAUDE_PROJECT_DIR="$TMP/logs" \
      atelier_timeout 40 bash "$HOOK" < "$f.json" >/dev/null 2>"$f.err"
    echo "$?" > "$f.rc"
  )
}

# verdict_case desc file want-rc  — verdict only (small commands).
verdict_case() {
  local desc="$1" f="$2" want="$3" code
  rawfile_run "$f"
  code="$(cat "$f.rc" 2>/dev/null)"
  if [ "$code" = "$want" ]; then
    pass "$desc → exit $code"
  else
    fail "$desc expected exit $want, got $code (stderr: $(head -n 3 "$f.err" 2>/dev/null | tr '\n' '|'))"
  fi
}

CPU_BOUND="${SCM_STRIP_CPU_BOUND:-1.0}"
WALL_BACKSTOP=30

echo "#868 — safe-commit.sh message strip is linear and verdict-preserving"

# --- 1/2. ~60 KB message, strip function timed in isolation ------------------
# The whole hook is NOT timed on 60 KB: its shell lexer (cf_collect, run before
# the strip) is itself superlinear and takes well over the per-file budget on
# that size, which would drown the strip's cost. The strip is therefore
# extracted verbatim from the hook under test and timed alone on the 60 KB
# command; the whole hook is exercised on a smaller message (case 1b/2b) for
# the end-to-end verdicts.
FN="$TMP/strip-fn.sh"
awk '/^strip_message_payload\(\) \{/ { on = 1 } on { print } on && /^\}/ { exit }' "$HOOK" > "$FN"
if grep -q '^strip_message_payload() {' "$FN" && grep -q '^}' "$FN"; then
  pass "strip_message_payload extracted from the hook under test ($(wc -l < "$FN" | tr -d ' ') lines)"
else
  fail "could not extract strip_message_payload from $HOOK"
fi

LINE='explain --no-verify, --git-dir=/x and ATELIER_SKIP_SAFE_COMMIT=1 in prose, also --work-tree here.'
make_big() { # file lines [suffix]
  {
    printf 'git -C %s commit -m "' "$WT"
    yes "$LINE" | head -n "$2"
    printf '"%s\n' "${3:-}"
  } > "$1" 2>/dev/null
}
make_big "$TMP/big1" 650
make_big "$TMP/big2" 650 ' --no-verify'
big_bytes="$(wc -c < "$TMP/big1" | tr -d ' ')"
if [ "$big_bytes" -ge 55000 ]; then
  pass "fixture message is ~60 KB (${big_bytes} bytes)"
else
  fail "fixture message too small: ${big_bytes} bytes"
fi

# strip_case desc file want-bypass(0|1) — runs the extracted strip on the file's
# command, applies the hook's own bypass greps to the result, bounds CPU.
strip_run() { # file → stripped text in "$1.out"
  ( bash -c 'source "$1"; strip_message_payload "$(cat "$2")"' _ "$FN" "$1" > "$1.out" 2>"$1.err" )
}
strip_case() {
  local desc="$1" f="$2" want="$3" t0 wall timing cpu load diag over=0 got=0
  t0=$SECONDS
  timing="$( { TIMEFORMAT='%U %S'; time strip_run "$f"; } 2>&1 )"
  wall=$((SECONDS - t0))
  cpu="$(awk '{ printf "%.2f", $1 + $2 }' <<<"$timing")"
  load="$(uptime | awk -F'load averages?: ' '{ print $2 }')"
  diag="wall ${wall}s, cpu ${cpu}s, load ${load}; stderr: $(head -n 3 "$f.err" 2>/dev/null | tr '\n' '|')"
  if grep -qE -- '--git-dir(=|[[:space:]])|--work-tree(=|[[:space:]])|(^|[;&|[:space:]])ATELIER_SKIP_SAFE_COMMIT[[:space:]]*=|(^|[[:space:]])--no-verify([[:space:]]|;|&|$)' "$f.out"; then
    got=1
  fi
  if [ -z "${SCM_NO_TIMING:-}" ]; then
    awk -v c="$cpu" -v b="$CPU_BOUND" 'BEGIN { exit !(c + 0 >= b + 0) }' && over=1
    [ "$wall" -ge "$WALL_BACKSTOP" ] && over=2
  fi
  if [ "$over" = 1 ]; then
    fail "$desc used ${cpu}s of CPU (bound ${CPU_BOUND}s, #868: the message strip must stay linear) — $diag"
  elif [ "$over" = 2 ]; then
    fail "$desc took ${wall}s of wall-clock (backstop ${WALL_BACKSTOP}s) — $diag"
  elif [ "$got" = "$want" ]; then
    pass "$desc → bypass signature left in stripped text: $got, ${cpu}s CPU, ${wall}s wall (bound ${CPU_BOUND}s CPU)"
  else
    fail "$desc expected bypass signature present=$want, got $got — $diag"
  fi
}
strip_case "60 KB message repeating bypass-flag spellings: strip leaves none" "$TMP/big1" 0
strip_case "60 KB message + real --no-verify outside it: strip keeps the flag" "$TMP/big2" 1

# 1b/2b. whole hook, end to end, on a message small enough that the lexer ahead
# of the strip stays cheap (verdicts only).
make_big "$TMP/mid1" 50
make_big "$TMP/mid2" 50 ' --no-verify'
verdict_case "whole hook: ~5 KB message repeating bypass-flag spellings (allowed)" "$TMP/mid1" 0
verdict_case "whole hook: ~5 KB message + real --no-verify outside it (blocked)" "$TMP/mid2" 2

# --- 3. equivalence set (verdicts of the pre-change strip) -------------------
case_cmd() { # file command…
  local f="$1"; shift
  printf '%s' "$*" > "$f"
}
MSGF="$TMP/msg.txt"; printf 'subject\n' > "$MSGF"

n=0
eq() { # desc want command
  n=$((n + 1))
  case_cmd "$TMP/eq$n" "$3"
  verdict_case "$1" "$TMP/eq$n" "$2"
}

eq "two -m messages naming bypass flags" 0 \
  "git -C $WT commit -m \"first --git-dir x\" -m \"second --no-verify y\""
eq "two -m messages + real --no-verify" 2 \
  "git -C $WT commit -m \"first\" -m \"second\" --no-verify"
eq "message with glob characters" 0 \
  "git -C $WT commit -m \"[core] *? (x) --no-verify\""
eq "message with glob characters + real --git-dir" 2 \
  "git -C $WT commit -m \"[core] *? (x)\" --git-dir=$WT/.git"
eq "--message= form naming bypass flags" 0 \
  "git -C $WT commit --message=\"explain --git-dir and --no-verify\""
eq "--message= form + real --no-verify" 2 \
  "git -C $WT commit --message=\"x\" --no-verify"
eq "-F file form" 0 \
  "git -C $WT commit -F $MSGF"
eq "-F file form + real --no-verify" 2 \
  "git -C $WT commit -F $MSGF --no-verify"
eq "--file= form" 0 \
  "git -C $WT commit --file=$MSGF"
eq "attached double-quote -m\"msg\" form naming bypass flags" 0 \
  "git -C $WT commit -m\"explain --no-verify and ATELIER_SKIP_SAFE_COMMIT=1\""
eq "attached single-quote -m'msg' form naming bypass flags" 0 \
  "git -C $WT commit -m'explain --work-tree here'"
eq "attached -m\"msg\" form + real --no-verify" 2 \
  "git -C $WT commit -m\"msg\" --no-verify"

if [ "$fails" -eq 0 ]; then
  echo "ALL PASS"
  exit 0
fi
echo "FAILED: $fails assertion(s)"
exit 1

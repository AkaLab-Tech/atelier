#!/usr/bin/env bash
#
# Regression test for #693 — hooks/tests/run-all.sh, the parallel runner for
# the hermetic hooks suite, honours its own contract.
#
# run-all.sh discovers tests from its own directory (HERE), so this test copies
# it into throwaway dirs holding only fake *.test.sh files. The real suite is
# never re-run (no recursion).
#
# Contract invariants asserted:
#   - all-pass: exit 0, "ALL PASS" and the summary line
#   - one failing file: exit non-zero, `::error file=<that file>::regression
#     failed`, FAILED line names it, passing siblings still run
#   - zero discovered tests: exit non-zero
#   - --only with no match: exit non-zero; --only with a match runs just that
#   - --serial and -j 4 give the same pass/fail set
#   - output is printed whole, in discovery (sorted) order, even when a later
#     file finishes first
#   - run-all.sh itself is not matched by the *.test.sh glob
#   - bad -j value / unknown flag exit 2
#   - -j / --only with no value or an empty value, -j abc, -jabc, -j 0: exit 2
#     at once with usage on stderr and no test run (never loops; #717)
#   - --shard K/N (#755): shards cover every file exactly once, carry
#     `shard: K/N discovered: T`, files: counts sum to T, a failure fails only
#     its own shard, --only filters before sharding, an empty shard exits 0,
#     malformed K/N exits 2, discovery order holds inside a shard
#   - failure keep (#834): a failing run copies each failing file's output and a
#     context.txt to ATELIER_TEST_KEEP_DIR (default $TMPDIR/atelier-test-failures)
#     /<timestamp>-<pid>[-shard-K-of-N]; `kept:` and up to 20 FAIL lines per failing
#     file follow FAILED:; a green run creates nothing
#   - wall budget (#834): one WARN line only when the wall exceeds
#     ATELIER_TEST_WALL_BUDGET (default 120); exit codes unchanged
#
# Hermetic: temp dirs only, no network, HOME redirected.
#
# Run:  hooks/tests/run-all.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

# shellcheck disable=SC2329,SC2016  # helpers are invoked indirectly through chk; bash -c bodies are literal
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="$HERE/run-all.sh"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME"
unset ATELIER_TEST_JOBS ATELIER_TEST_KEEP_DIR ATELIER_TEST_WALL_BUDGET
# failure keep (#834) writes under TMPDIR by default: keep it inside the sandbox
export TMPDIR="$TMP/tmpdir"
mkdir -p "$TMPDIR"

# mkdir_suite <name> -> echoes dir containing a copy of run-all.sh
mkdir_suite() {
  local d="$TMP/$1"
  mkdir -p "$d"
  cp "$RUNNER" "$d/run-all.sh"
  printf '%s' "$d"
}

# fake <dir> <basename> <exit-code> [sleep-seconds]
fake() {
  local d="$1" n="$2" rc="$3" s="${4:-0}"
  printf '#!/usr/bin/env bash\nsleep %s\necho "OUT-%s"\nexit %s\n' "$s" "$n" "$rc" >"$d/$n.test.sh"
}

# run <dir> [args...] -> sets OUTTXT and RC
run() {
  local d="$1"
  shift
  OUTTXT="$(bash "$d/run-all.sh" "$@" 2>&1)"
  RC=$?
}

# run_bounded <dir> [args...] -> sets RC, OUTTXT, ERRTXT. Portable watchdog
# (no timeout/gtimeout on macOS): kills the runner after ~10 s and sets RC=124.
run_bounded() {
  local d="$1" pid i=0
  shift
  bash "$d/run-all.sh" "$@" >"$TMP/rb.out" 2>"$TMP/rb.err" </dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    pkill -P "$pid" 2>/dev/null
    kill -9 "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    RC=124
  else
    wait "$pid" 2>/dev/null
    RC=$?
  fi
  OUTTXT="$(cat "$TMP/rb.out")"
  ERRTXT="$(cat "$TMP/rb.err")"
}

has() { grep -qF -e "$1" <<<"$OUTTXT"; }

nothas() { ! has "$1"; }

# chk <label> <command...> — passes when the command succeeds.
chk() {
  local label="$1"
  shift
  if "$@"; then pass "$label"; else fail "$label"; fi
}

n_errors() { printf '%s\n' "$OUTTXT" | grep -c '::error'; }
both() { has "$1" && has "$2"; }
ordered() { [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ "$1" -lt "$2" ] && [ "$2" -lt "$3" ]; }
failset_ok() { # <set>
  [ "$(grep -c '^::error' <<<"$1")" -eq 2 ] && grep -qF 'FAILED: b.test.sh d.test.sh' <<<"$1"
}

# Group 1 — all pass
D="$(mkdir_suite allpass)"
fake "$D" a 0; fake "$D" b 0; fake "$D" c 0
run "$D" -j 4
chk "all-pass exits 0 (got $RC)" [ "$RC" -eq 0 ]
chk "all-pass prints ALL PASS" has 'ALL PASS'
chk "all-pass summary counts 3 files, 3 passed, 0 failed" has 'files: 3  passed: 3  failed: 0'
chk "all-pass emits no ::error line" nothas '::error'

# Group 2 — one failing file
D="$(mkdir_suite onefail)"
fake "$D" a 0; fake "$D" b 3; fake "$D" c 0
run "$D" -j 4
chk "one failure exits non-zero (got $RC)" [ "$RC" -ne 0 ]
chk "failure emits ::error naming the failing file" has "::error file=$D/b.test.sh::regression failed"
chk "only one ::error line" [ "$(n_errors)" -eq 1 ]
chk "FAILED line names b.test.sh" has 'FAILED: b.test.sh'
chk "summary counts 2 passed, 1 failed" has 'files: 3  passed: 2  failed: 1'
chk "passing siblings still ran" both 'OUT-a' 'OUT-c'

# Group 3 — zero discovered
D="$(mkdir_suite empty)"
run "$D"
chk "zero tests exits non-zero (got $RC)" [ "$RC" -ne 0 ]
chk "zero tests says no tests discovered" has 'no tests discovered'

# Group 4 — --only
D="$(mkdir_suite only)"
fake "$D" alpha 0; fake "$D" beta 0
run "$D" --only 'nomatch*'
chk "--only with no match exits non-zero (got $RC)" [ "$RC" -ne 0 ]
run "$D" --only 'alp*'
chk "--only with a match exits 0 (got $RC)" [ "$RC" -eq 0 ]
chk "--only runs the matching file" has 'OUT-alpha'
chk "--only skips the non-matching file" nothas 'OUT-beta'

# Group 5 — --serial vs -j 4 same pass/fail set
D="$(mkdir_suite modes)"
fake "$D" a 0; fake "$D" b 1; fake "$D" c 0; fake "$D" d 2
run "$D" --serial
rc_s=$RC
set_s="$(printf '%s\n' "$OUTTXT" | grep -E '^(::error|FAILED:)' | sed "s#$D/##" | sort)"
run "$D" -j 4
rc_p=$RC
set_p="$(printf '%s\n' "$OUTTXT" | grep -E '^(::error|FAILED:)' | sed "s#$D/##" | sort)"
chk "--serial exits non-zero (got $rc_s)" [ "$rc_s" -ne 0 ]
chk "-j 4 exits non-zero (got $rc_p)" [ "$rc_p" -ne 0 ]
chk "--serial and -j 4 report the same failures" [ "$set_s" = "$set_p" ]
chk "failure set is exactly b and d" failset_ok "$set_p"

# Group 6 — discovery order, even when an earlier file finishes last
D="$(mkdir_suite order)"
fake "$D" a 0 1; fake "$D" b 0; fake "$D" c 0
run "$D" -j 4
pos() { printf '%s\n' "$OUTTXT" | grep -nF -e "$1" | head -1 | cut -d: -f1; }
pa="$(pos 'OUT-a')"; pb="$(pos 'OUT-b')"; pc="$(pos 'OUT-c')"
chk "slow a is printed before fast b and c (lines $pa/$pb/$pc)" ordered "$pa" "$pb" "$pc"

# Group 7 — runner is not matched by its own glob; arg validation
runner_name="$(basename "$RUNNER")"
case "$runner_name" in *.test.sh) m=1 ;; *) m=0 ;; esac
chk "run-all.sh does not match *.test.sh" [ "$m" -eq 0 ]
D="$(mkdir_suite args)"
fake "$D" a 0
run_bounded "$D" -j 0
chk "-j 0 exits 2 (got $RC)" [ "$RC" -eq 2 ]
run_bounded "$D" --bogus
chk "unknown flag exits 2 (got $RC)" [ "$RC" -eq 2 ]

# Group 8 — value flags fail fast (#717): never loop, never run, never fall back
errhas() { grep -qF -e "$1" <<<"$ERRTXT"; }
value_flag_rejected() { # <label> <args...>
  local label="$1"
  shift
  run_bounded "$D" "$@"
  chk "$label: no hang (got $RC)" [ "$RC" -ne 124 ]
  chk "$label: exits 2 (got $RC)" [ "$RC" -eq 2 ]
  chk "$label: usage on stderr" errhas "Usage:"
  chk "$label: no test run" nothas "OUT-a"
}
value_flag_rejected "-j (no value)" -j
value_flag_rejected "--only (no value)" --only
value_flag_rejected "-j abc" -j abc
value_flag_rejected "-jabc" -jabc
value_flag_rejected "-j ''" -j ""
value_flag_rejected "-j 0" -j 0
value_flag_rejected "--only ''" --only ""

# Group 9 — --shard K/N (#755)
# shard_files: the "files: N" count from the summary line.
shard_files() { printf '%s\n' "$OUTTXT" | sed -n 's/^files: \([0-9]*\) .*/\1/p' | head -1; }
# outs: the sorted OUT-<x> markers present in OUTTXT, space-joined.
outs() { printf '%s\n' "$OUTTXT" | grep -o '^OUT-[a-z0-9]*' | sort | tr '\n' ' '; }

# shard_cover <dir> <N> <total> <expected-all-outs> — runs shards 1..N and
# checks exact-once coverage, shard/discovered tags and the files: sum.
shard_cover() {
  local d="$1" n="$2" total="$3" want="$4" k sum=0 seen="" ok=1 f o
  for k in $(seq 1 "$n"); do
    run "$d" -j 4 --shard "$k/$n"
    [ "$RC" -eq 0 ] || ok=0
    has "shard: $k/$n discovered: $total" || ok=0
    has 'ALL PASS' || ok=0
    f="$(shard_files)"
    sum=$((sum + ${f:-0}))
    o="$(outs)"
    seen="$seen$o"
  done
  seen="$(printf '%s' "$seen" | tr ' ' '\n' | grep -v '^$' | sort | tr '\n' ' ')"
  [ "$ok" -eq 1 ] && [ "$sum" -eq "$total" ] && [ "$seen" = "$want" ]
}

D="$(mkdir_suite shard)"
for n in a b c d e f g; do fake "$D" "$n" 0; done
want7="OUT-a OUT-b OUT-c OUT-d OUT-e OUT-f OUT-g "
chk "--shard 1/2 + 2/2 cover all 7 files exactly once" shard_cover "$D" 2 7 "$want7"
chk "--shard 1/3 + 2/3 + 3/3 cover all 7 files exactly once" shard_cover "$D" 3 7 "$want7"

run "$D" -j 4 --shard 1/2
chk "shard 1/2 runs indices 0,2,4,6 (a c e g)" [ "$(outs)" = "OUT-a OUT-c OUT-e OUT-g " ]
chk "shard 1/2 summary: files 4, shard 1/2, discovered 7" has 'files: 4  passed: 4  failed: 0'
run "$D" -j 4 --shard 2/2
chk "shard 2/2 runs indices 1,3,5 (b d f)" [ "$(outs)" = "OUT-b OUT-d OUT-f " ]
chk "shard 2/2 summary carries shard: 2/2 discovered: 7" has 'shard: 2/2 discovered: 7'
run "$D" --serial --shard 3/3
chk "--serial --shard 3/3 runs indices 2,5 (c f)" [ "$(outs)" = "OUT-c OUT-f " ]

# A failing file fails only its own shard
D="$(mkdir_suite shardfail)"
fake "$D" a 0; fake "$D" b 0; fake "$D" c 3; fake "$D" d 0
run "$D" -j 4 --shard 1/2
chk "failing shard 1/2 exits 1 (got $RC)" [ "$RC" -eq 1 ]
chk "failing shard FAILED line names c.test.sh" has 'FAILED: c.test.sh'
chk "failing shard emits ::error for c" has "::error file=$D/c.test.sh::regression failed"
chk "failing shard summary: 2 files, 1 failed, shard 1/2 discovered 4" has 'failed: 1'
chk "failing shard tag present" has 'shard: 1/2 discovered: 4'
run "$D" -j 4 --shard 2/2
chk "sibling shard 2/2 exits 0 (got $RC)" [ "$RC" -eq 0 ]
chk "sibling shard has no ::error" nothas '::error'
chk "sibling shard does not run c" nothas 'OUT-c'

# --shard with --only shards the filtered list
D="$(mkdir_suite shardonly)"
fake "$D" alpha1 0; fake "$D" alpha2 0; fake "$D" alpha3 0; fake "$D" beta1 0
run "$D" -j 4 --only 'alpha*' --shard 2/2
chk "--only alpha* --shard 2/2 exits 0 (got $RC)" [ "$RC" -eq 0 ]
chk "--only + --shard runs just alpha2" [ "$(outs)" = "OUT-alpha2 " ]
chk "--only + --shard discovered reflects the filter (3)" has 'shard: 2/2 discovered: 3'
chk "--only + --shard never runs beta1" nothas 'OUT-beta1'
run "$D" -j 4 --only 'alpha*' --shard 1/2
chk "--only alpha* --shard 1/2 runs alpha1 and alpha3" [ "$(outs)" = "OUT-alpha1 OUT-alpha3 " ]

# Empty shard exits 0
D="$(mkdir_suite shardempty)"
fake "$D" a 0; fake "$D" b 0; fake "$D" c 0
run "$D" -j 4 --shard 5/5
chk "empty shard 5/5 over 3 files exits 0 (got $RC)" [ "$RC" -eq 0 ]
chk "empty shard prints ALL PASS (empty shard)" has 'ALL PASS (empty shard)'
chk "empty shard reports files: 0 and discovered: 3" has 'files: 0  shard: 5/5 discovered: 3'
chk "empty shard runs no test" nothas 'OUT-'

# Discovery order and whole-output printing hold inside a shard
D="$(mkdir_suite shardorder)"
fake "$D" a 0 1; fake "$D" b 0; fake "$D" c 0; fake "$D" d 0; fake "$D" e 0
run "$D" -j 4 --shard 1/2
pa="$(pos 'OUT-a')"; pc="$(pos 'OUT-c')"; pe="$(pos 'OUT-e')"
chk "shard keeps discovery order though slow a finishes last (lines $pa/$pc/$pe)" ordered "$pa" "$pc" "$pe"
chk "shard skips b and d" [ "$(printf '%s' "$OUTTXT" | grep -cE '^OUT-(b|d)$')" -eq 0 ]

# Bad --shard values fail fast: exit 2, usage on stderr, nothing runs
D="$(mkdir_suite shardargs)"
fake "$D" a 0; fake "$D" b 0
value_flag_rejected "--shard (no value)" --shard
value_flag_rejected "--shard ''" --shard ""
value_flag_rejected "--shard 0/2" --shard 0/2
value_flag_rejected "--shard 3/2" --shard 3/2
value_flag_rejected "--shard 2/0" --shard 2/0
value_flag_rejected "--shard a/b" --shard a/b
value_flag_rejected "--shard 2" --shard 2
value_flag_rejected "--shard 1/2/3" --shard 1/2/3

# Group — failure keep (#834): a failing run leaves its output and a context file,
# prints kept: and a FAIL excerpt after FAILED:; a green run creates nothing.
# failing <dir> <name> <n-fail-lines>: a test file that prints n FAIL lines and exits 1.
failing() {
  local d="$1" n="$2" k="$3" i
  { echo '#!/usr/bin/env bash'
    for ((i = 1; i <= k; i++)); do echo "echo '  FAIL: $n item $i'"; done
    echo 'exit 1'; } >"$d/$n.test.sh"
}
after_failed() { sed -n '/^FAILED:/,$p' <<<"$OUTTXT"; }
kept_path() { grep '^kept: ' <<<"$OUTTXT" | sed 's/^kept: //'; }

D="$(mkdir_suite keepfail)"
fake "$D" a 0; failing "$D" b 3
KEEP="$TMP/keep-custom"
export ATELIER_TEST_KEEP_DIR="$KEEP"
run "$D" -j 2
unset ATELIER_TEST_KEEP_DIR
kp="$(kept_path)"
chk "failing run keeps output: exit 1 (got $RC)" [ "$RC" -eq 1 ]
chk "ATELIER_TEST_KEEP_DIR is honoured (kept under the custom dir)" [ "${kp#"$KEEP"/}" != "$kp" ]
chk "kept dir holds the failing file's output" grep -qF 'FAIL: b item 2' "$kp/b.test.sh.out"
chk "kept dir does not hold the passing file's output" [ ! -e "$kp/a.test.sh.out" ]
chk "kept dir holds context.txt" [ -f "$kp/context.txt" ]
chk "context.txt records jobs, discovered and per-file durations" \
  bash -c 'grep -qF "jobs: 2" "$1" && grep -qF "discovered: 2" "$1" && grep -qF "b.test.sh" "$1" && grep -qF "uptime:" "$1"' _ "$kp/context.txt"
chk "kept: line comes after FAILED:" bash -c 'printf "%s\n" "$1" | sed -n "/^FAILED:/,\$p" | grep -q "^kept: "' _ "$OUTTXT"
chk "FAIL excerpt appears after FAILED:" bash -c 'printf "%s\n" "$1" | sed -n "/^FAILED:/,\$p" | grep -qF "FAIL: b item 3"' _ "$OUTTXT"
chk "no shard tag in a non-sharded kept dir name" bash -c 'case "${1##*/}" in *-shard-*) exit 1 ;; esac' _ "$kp"
chk "FAILED: line still names the file" has 'FAILED: b.test.sh'

# the excerpt is capped at 20 FAIL lines per failing file
D="$(mkdir_suite keepcap)"
failing "$D" big 25
export ATELIER_TEST_KEEP_DIR="$TMP/keep-cap"
run "$D" -j 2
unset ATELIER_TEST_KEEP_DIR
chk "excerpt shows exactly 20 of 25 FAIL lines" [ "$(after_failed | grep -c 'FAIL: big item')" -eq 20 ]

# the shard tag lands in the kept dir name
D="$(mkdir_suite keepshard)"
fake "$D" a 0; fake "$D" b 0; failing "$D" c 1; fake "$D" d 0
export ATELIER_TEST_KEEP_DIR="$TMP/keep-shard"
run "$D" -j 2 --shard 1/2
unset ATELIER_TEST_KEEP_DIR
kp="$(kept_path)"
chk "sharded failure: kept dir name ends -shard-1-of-2 ($kp)" [ "${kp%-shard-1-of-2}" != "$kp" ]
chk "sharded failure: output kept" [ -f "$kp/c.test.sh.out" ]
chk "sharded failure: context.txt names the shard" grep -qF 'shard: 1/2' "$kp/context.txt"

# default location: $TMPDIR/atelier-test-failures
mkdir -p "$TMP/tmpdir"
export TMPDIR="$TMP/tmpdir"
run "$D" -j 2 --shard 1/2
kp="$(kept_path)"
chk "default keep dir is under \$TMPDIR/atelier-test-failures ($kp)" [ "${kp#"$TMP"/tmpdir/atelier-test-failures/}" != "$kp" ]

# a green run creates nothing
D="$(mkdir_suite keepgreen)"
fake "$D" a 0; fake "$D" b 0
rm -rf "$TMP/tmpdir/atelier-test-failures"
export ATELIER_TEST_KEEP_DIR="$TMP/keep-green"
run "$D" -j 2
unset ATELIER_TEST_KEEP_DIR
chk "green run exits 0 (got $RC)" [ "$RC" -eq 0 ]
chk "green run prints no kept: line" nothas 'kept:'
chk "green run creates no keep dir (custom)" [ ! -e "$TMP/keep-green" ]
run "$D" -j 2
chk "green run creates no keep dir (default)" [ ! -e "$TMP/tmpdir/atelier-test-failures" ]
export TMPDIR="$TMP/tmpdir"

# Group — wall budget warning (#834): only above the budget, exit code unchanged.
D="$(mkdir_suite wallwarn)"
fake "$D" slow 0 2
export ATELIER_TEST_WALL_BUDGET=1
run "$D" -j 2
chk "wall over the budget prints one WARN line (got: $(grep -c 'WARN:' <<<"$OUTTXT"))" [ "$(grep -c '^WARN: wall [0-9]*s over the' <<<"$OUTTXT")" -eq 1 ]
chk "WARN names the budget" has 's over the 1 s shard budget'
chk "WARN does not change the exit code (got $RC)" [ "$RC" -eq 0 ]
chk "WARN does not replace ALL PASS" has 'ALL PASS'
export ATELIER_TEST_WALL_BUDGET=600
run "$D" -j 2
chk "wall under the budget prints no WARN" nothas 'WARN:'
unset ATELIER_TEST_WALL_BUDGET
run "$D" -j 2
chk "default budget (120 s) prints no WARN for a 2 s run" nothas 'WARN:'
fake "$D" bad 4
export ATELIER_TEST_WALL_BUDGET=1
export ATELIER_TEST_KEEP_DIR="$TMP/keep-warnfail"
run "$D" -j 2
unset ATELIER_TEST_WALL_BUDGET ATELIER_TEST_KEEP_DIR
chk "over budget and failing: exit stays 1 (got $RC)" [ "$RC" -eq 1 ]
chk "over budget and failing: both WARN and FAILED: present" both 'WARN: wall' 'FAILED: bad.test.sh'

echo ""
if [ "$fails" -eq 0 ]; then
  echo "run-all (#693): all assertions passed."
  exit 0
else
  echo "run-all (#693): $fails assertion(s) failed."
  exit 1
fi

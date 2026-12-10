#!/usr/bin/env bash
#
# Hermetic test for scripts/atelier-task-log-archive (#874): copy a task worktree's
# .task-log/ into $ATELIER_CONFIG_DIR/state/task-logs/<owner>/<name>/<id>/<UTC-ts>/
# before the worktree is removed.
#
# Every fixture is a temp git repo (origin is a github.com URL that is never contacted) with a
# temp ATELIER_CONFIG_DIR. No network, no gh, nothing outside $TMP is written.
#
# Groups:
#   1 copy set, exclusions, meta.json fields, perms 0700/0600
#   2 symlink refusal, per-file 1 MiB cap
#   3 skips: non-task branches, disabled config, no .task-log, nothing to copy, bad flags
#   4 archive key: origin parsing, _local fallback, same-second collisions, --branch lookup
#   5 retention by age and by size, new dir never pruned
#   6 path containment of pruning (nothing outside the archive root is deleted)
#
# Run:  hooks/tests/task-log-archive.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HELPER="$REPO_ROOT/scripts/atelier-task-log-archive"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }
eq() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected '$2', got '$3'"; fi
}
has() { # <label> <fixed-string> <blob>
  if grep -qF -- "$2" <<<"$3"; then pass "$1"; else fail "$1 — '$2' not found in: $3"; fi
}

command -v jq  >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "SKIP: git not installed"; exit 0; }
if [ ! -x "$HELPER" ]; then
  fail "scripts/atelier-task-log-archive missing or not executable"
  echo "task-log-archive (#874): $fails assertion(s) failed."
  exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/task-log-archive-test.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# new_fixture <name> [origin-url|none] [branch] — sets P (project), WT, CFG, ROOT (archive root).
new_fixture() {
  local base="$TMP/$1" origin="${2:-https://github.com/acme/widgets.git}" branch="${3:-task/874-archive}"
  P="$base/proj"; WT="$base/wt"; CFG="$base/cfg"; ROOT="$CFG/state/task-logs"
  mkdir -p "$P" "$CFG"
  git -C "$P" init -q -b main 2>/dev/null || { git -C "$P" init -q; git -C "$P" symbolic-ref HEAD refs/heads/main; }
  git -C "$P" config user.email "fixture@test"
  git -C "$P" config user.name "Fixture"
  printf 'x\n' > "$P/README.md"
  git -C "$P" add README.md
  git -C "$P" commit -qm init
  [ "$origin" = none ] || git -C "$P" remote add origin "$origin"
  git -C "$P" worktree add -q -b "$branch" "$WT"
}

# seed_log — a representative .task-log in $WT
seed_log() {
  local d="$WT/.task-log"
  mkdir -p "$d/tmp" "$d/screenshots"
  printf 'attempt 1\n' > "$d/20261201T000000Z-01.md"
  printf 'attempt 2\n' > "$d/20261201T010000Z-02.md"
  printf '{"kind":"auto-merge-held","guardrails":["size"]}\n' > "$d/decisions.jsonl"
  printf '{"event":"start","ts":1000}\n' > "$d/subagents.jsonl"
  printf '2\n' > "$d/attempt-count"
  printf '{"hook":"x"}\n' > "$d/hook-decisions.jsonl"
  printf 'scratch\n' > "$d/tmp/scratch.txt"
  printf 'png\n' > "$d/screenshots/a.png"
  printf 'pw\n' > "$d/playwright-output.txt"
  printf 'notes\n' > "$d/notes.txt"
  printf 'x\n' > "$d/summary.md"
}

# run_arch <args...> — sets OUT (stdout), ERR (stderr), EXIT
run_arch() {
  local ef="$TMP/err.$$"
  OUT="$(ATELIER_CONFIG_DIR="$CFG" bash "$HELPER" "$@" 2>"$ef")"; EXIT=$?
  ERR="$(cat "$ef")"; rm -f "$ef"
}

# dest_of_out — path after "archived -> "
dest_of_out() { printf '%s' "${OUT#archived -> }"; }

# ---------------------------------------------------------------------------
echo "Group 1 — copy set, exclusions, meta.json, perms"
# ---------------------------------------------------------------------------
new_fixture g1
seed_log
run_arch --project "$P" --worktree "$WT" --reason swept --pr 77
eq "1: exit 0" "0" "$EXIT"
case "$OUT" in "archived -> $ROOT/acme/widgets/874/"*) pass "1: archived under <owner>/<name>/<id>/<ts>" ;;
  *) fail "1: unexpected output: $OUT / $ERR" ;; esac
D="$(dest_of_out)"
eq "1: exactly the copy set plus meta.json" \
  "20261201T000000Z-01.md
20261201T010000Z-02.md
attempt-count
decisions.jsonl
hook-decisions.jsonl
meta.json
subagents.jsonl" "$(ls -1 "$D" 2>/dev/null)"
eq "1: copy is byte-identical" "$(cat "$WT/.task-log/decisions.jsonl")" "$(cat "$D/decisions.jsonl")"
[ ! -e "$D/tmp" ] && [ ! -e "$D/screenshots" ] && [ ! -e "$D/playwright-output.txt" ] \
  && pass "1: tmp/, screenshots/, playwright-output.txt not copied" || fail "1: an excluded path was copied"
[ ! -e "$D/notes.txt" ] && [ ! -e "$D/summary.md" ] && pass "1: unlisted files not copied" || fail "1: unlisted file copied"
M="$D/meta.json"
eq "1: meta id" "874" "$(jq -r .id "$M")"
eq "1: meta branch" "task/874-archive" "$(jq -r .branch "$M")"
eq "1: meta repo" "acme/widgets" "$(jq -r .repo "$M")"
eq "1: meta project_root" "$P" "$(jq -r .project_root "$M")"
eq "1: meta pr is a number" "77" "$(jq -r '.pr | if type == "number" then . else "notnum" end' "$M")"
eq "1: meta reason" "swept" "$(jq -r .reason "$M")"
eq "1: meta head_sha" "$(git -C "$WT" rev-parse HEAD)" "$(jq -r .head_sha "$M")"
eq "1: meta archived_at is an ISO UTC stamp" "1" "$(jq -r '.archived_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") | if . then 1 else 0 end' "$M")"
eq "1: meta copied lists the 6 files" "6" "$(jq -r '.copied | length' "$M")"
eq "1: meta skipped empty" "0" "$(jq -r '.skipped | length' "$M")"
eq "1: no meta.json.tmp left" "0" "$(find "$D" -name 'meta.json.tmp' | wc -l | tr -d ' ')"
eq "1: dest dir 0700" "700" "$(mode "$D")"
eq "1: id dir 0700" "700" "$(mode "$ROOT/acme/widgets/874")"
eq "1: project dir 0700" "700" "$(mode "$ROOT/acme/widgets")"
eq "1: owner dir 0700" "700" "$(mode "$ROOT/acme")"
eq "1: archive root 0700" "700" "$(mode "$ROOT")"
bad=0
for f in "$D"/*; do [ "$(mode "$f")" = "600" ] || { bad=$((bad + 1)); echo "    mode of $f: $(mode "$f")"; }; done
eq "1: every archived file is 0600" "0" "$bad"

# without --pr: pr is null; default reason merged
new_fixture g1b
seed_log
run_arch --project "$P" --worktree "$WT"
M="$(dest_of_out)/meta.json"
eq "1: no --pr -> pr null" "null" "$(jq -r '.pr' "$M")"
eq "1: default reason merged" "merged" "$(jq -r '.reason' "$M")"

# ---------------------------------------------------------------------------
echo "Group 2 — symlinks and the per-file cap"
# ---------------------------------------------------------------------------
new_fixture g2
seed_log
printf 'TOP-SECRET\n' > "$TMP/outside-secret.txt"
rm "$WT/.task-log/decisions.jsonl" "$WT/.task-log/20261201T010000Z-02.md"
ln -s "$TMP/outside-secret.txt" "$WT/.task-log/decisions.jsonl"
ln -s "$TMP/outside-secret.txt" "$WT/.task-log/20261201T010000Z-02.md"
head -c 1048577 /dev/zero > "$WT/.task-log/subagents.jsonl"      # 1 MiB + 1: over the cap
head -c 1048576 /dev/zero > "$WT/.task-log/hook-decisions.jsonl" # exactly 1 MiB: allowed
run_arch --project "$P" --worktree "$WT"
eq "2: exit 0" "0" "$EXIT"
D="$(dest_of_out)"
[ ! -e "$D/decisions.jsonl" ] && [ ! -L "$D/decisions.jsonl" ] && pass "2: symlinked decisions.jsonl not copied" || fail "2: symlink copied"
[ ! -e "$D/20261201T010000Z-02.md" ] && pass "2: symlinked attempt log not copied" || fail "2: symlinked attempt log copied"
if grep -rqF TOP-SECRET "$D"; then fail "2: symlink target content leaked into the archive"; else pass "2: symlink target content absent from the archive"; fi
[ ! -e "$D/subagents.jsonl" ] && pass "2: file over 1 MiB not copied" || fail "2: oversized file copied"
eq "2: file of exactly 1 MiB copied" "1048576" "$(wc -c < "$D/hook-decisions.jsonl" | tr -d ' ')"
M="$D/meta.json"
eq "2: meta lists symlinked decisions.jsonl as not a regular file" "not a regular file" \
  "$(jq -r '.skipped[] | select(.file == "decisions.jsonl") | .reason' "$M")"
eq "2: meta lists symlinked attempt log as not a regular file" "not a regular file" \
  "$(jq -r '.skipped[] | select(.file == "20261201T010000Z-02.md") | .reason' "$M")"
eq "2: meta lists the oversized file" "over 1 MiB cap" \
  "$(jq -r '.skipped[] | select(.file == "subagents.jsonl") | .reason' "$M")"
eq "2: meta skipped has 3 entries" "3" "$(jq -r '.skipped | length' "$M")"

# a symlinked .task-log directory is refused entirely
new_fixture g2b
mkdir -p "$TMP/elsewhere-log"
printf '1\n' > "$TMP/elsewhere-log/attempt-count"
ln -s "$TMP/elsewhere-log" "$WT/.task-log"
run_arch --project "$P" --worktree "$WT"
eq "2: symlinked .task-log -> exit 0" "0" "$EXIT"
has "2: symlinked .task-log -> skipped" "skipped — no .task-log" "$OUT"
[ ! -d "$ROOT" ] && pass "2: symlinked .task-log -> nothing archived" || fail "2: archive created from a symlinked .task-log"

# ---------------------------------------------------------------------------
echo "Group 3 — skips and usage errors"
# ---------------------------------------------------------------------------
for br in task/release-1.0 chore/pin-marketplace fix/874-thing task/x1-bad; do
  new_fixture "g3-${br//\//_}" https://github.com/acme/widgets.git "$br"
  seed_log
  run_arch --project "$P" --worktree "$WT"
  eq "3: $br exit 0" "0" "$EXIT"
  has "3: $br skipped" "skipped — " "$OUT"
  [ ! -d "$ROOT" ] && pass "3: $br wrote nothing" || fail "3: $br created $ROOT"
done

new_fixture g3-disabled
seed_log
printf '{"taskLogArchive":{"enabled":false}}\n' > "$P/.atelier.json"
run_arch --project "$P" --worktree "$WT"
eq "3: disabled exit 0" "0" "$EXIT"
eq "3: disabled output" "skipped — taskLogArchive.enabled is false" "$OUT"
[ ! -d "$ROOT" ] && pass "3: disabled wrote nothing" || fail "3: disabled still archived"

new_fixture g3-nolog
run_arch --project "$P" --worktree "$WT"
eq "3: no .task-log exit 0" "0" "$EXIT"
has "3: no .task-log skipped" "skipped — no .task-log" "$OUT"

new_fixture g3-nothing
mkdir -p "$WT/.task-log/tmp"
printf 'x\n' > "$WT/.task-log/tmp/a"
printf 'x\n' > "$WT/.task-log/playwright-output.txt"
run_arch --project "$P" --worktree "$WT"
eq "3: nothing to copy exit 0" "0" "$EXIT"
has "3: nothing to copy skipped" "skipped — nothing to archive" "$OUT"
eq "3: no id or archive dir left" "0" "$(find "$ROOT" -mindepth 3 -type d 2>/dev/null | wc -l | tr -d ' ')"

new_fixture g3-nowt
run_arch --project "$P" --branch task/999-nowhere
eq "3: unknown branch exit 0" "0" "$EXIT"
has "3: unknown branch skipped" "skipped — no worktree for branch task/999-nowhere" "$OUT"

new_fixture g3-usage
run_arch --worktree "$WT"
eq "3: missing --project exit 2" "2" "$EXIT"
run_arch --project "$P"
eq "3: missing --branch/--worktree exit 2" "2" "$EXIT"
run_arch --project "$P" --worktree "$WT" --reason bogus
eq "3: bad --reason exit 2" "2" "$EXIT"
run_arch --project "$P" --worktree "$WT" --pr 12x
eq "3: bad --pr exit 2" "2" "$EXIT"
run_arch --project "$TMP/does-not-exist" --worktree "$WT"
eq "3: missing project root exit 2" "2" "$EXIT"
has "3: failure goes to stderr as 'failed — '" "failed — " "$ERR"

# ---------------------------------------------------------------------------
echo "Group 4 — archive key, collisions, --branch lookup"
# ---------------------------------------------------------------------------
new_fixture g4-ssh git@github.com:Acme-Org/some.repo.git
seed_log
run_arch --project "$P" --worktree "$WT"
case "$OUT" in "archived -> $ROOT/Acme-Org/some.repo/874/"*) pass "4: scp-style origin parsed to Acme-Org/some.repo" ;;
  *) fail "4: scp-style origin key wrong: $OUT $ERR" ;; esac

new_fixture g4-local none
seed_log
run_arch --project "$P" --worktree "$WT"
case "$OUT" in "archived -> $ROOT/_local/proj/874/"*) pass "4: no origin -> _local/<basename>" ;;
  *) fail "4: _local fallback wrong: $OUT $ERR" ;; esac

new_fixture g4-path "$TMP/some/bare.git"
seed_log
run_arch --project "$P" --worktree "$WT"
case "$OUT" in "archived -> $ROOT/_local/proj/874/"*) pass "4: filesystem-path origin -> _local/<basename>" ;;
  *) fail "4: path origin should fall back to _local: $OUT $ERR" ;; esac

new_fixture g4-branch
seed_log
run_arch --project "$P" --branch task/874-archive
case "$OUT" in "archived -> $ROOT/acme/widgets/874/"*) pass "4: --branch resolves the worktree" ;;
  *) fail "4: --branch lookup failed: $OUT $ERR" ;; esac

new_fixture g4-letter https://github.com/acme/widgets.git task/874a-part
seed_log
run_arch --project "$P" --worktree "$WT"
case "$OUT" in "archived -> $ROOT/acme/widgets/874a/"*) pass "4: letter-suffixed id 874a archived under 874a" ;;
  *) fail "4: 874a id wrong: $OUT $ERR" ;; esac

new_fixture g4-coll
seed_log
run_arch --project "$P" --worktree "$WT"; d1="$(dest_of_out)"
run_arch --project "$P" --worktree "$WT"; d2="$(dest_of_out)"
run_arch --project "$P" --worktree "$WT"; d3="$(dest_of_out)"
if [ "$d1" != "$d2" ] && [ "$d2" != "$d3" ] && [ "$d1" != "$d3" ]; then pass "4: three rapid archives get three distinct dirs"; else fail "4: collision: $d1 $d2 $d3"; fi
eq "4: all three complete" "3" "$(ls -1 "$ROOT/acme/widgets/874"/*/meta.json | wc -l | tr -d ' ')"

# ---------------------------------------------------------------------------
echo "Group 5 — retention by age and by size"
# ---------------------------------------------------------------------------
# mk_old <dir> <touch-stamp> [kib] — a complete-looking old archive dir with its mtime set
mk_old() {
  mkdir -p "$1"
  printf '{}\n' > "$1/meta.json"
  [ -z "${3:-}" ] || head -c "$(( $3 * 1024 ))" /dev/zero > "$1/subagents.jsonl"
  touch -t "$2" "$1"
}

new_fixture g5-age
seed_log
S="$ROOT/acme/widgets"
mk_old "$S/874/20000101T000000Z" 200001010000
mk_old "$S/873/20000102T000000Z" 200001020000
mk_old "$ROOT/acme/other/55/20000101T000000Z" 200001010000      # another project: untouched
printf '{"taskLogArchive":{"retentionDays":30}}\n' > "$P/.atelier.json"
run_arch --project "$P" --worktree "$WT"
eq "5: age -> exit 0" "0" "$EXIT"
[ ! -d "$S/874/20000101T000000Z" ] && pass "5: old dir of the same id pruned" || fail "5: old dir kept"
[ ! -d "$S/873/20000102T000000Z" ] && pass "5: old dir of another id in the same project pruned" || fail "5: old dir of id 873 kept"
[ ! -e "$S/873" ] && pass "5: emptied id dir removed" || fail "5: empty id dir 873 left behind"
[ -d "$ROOT/acme/other/55/20000101T000000Z" ] && pass "5: other project's old dir untouched" || fail "5: other project's dir was pruned"
[ -f "$(dest_of_out)/meta.json" ] && pass "5: the new archive survives" || fail "5: new archive gone"

new_fixture g5-keep
seed_log
S="$ROOT/acme/widgets"
mk_old "$S/874/20000101T000000Z" 200001010000
# default config (90 days): a 2000 dir is still older than that
run_arch --project "$P" --worktree "$WT"
[ ! -d "$S/874/20000101T000000Z" ] && pass "5: default retention (90 days) prunes a 26-year-old dir" || fail "5: default retention kept an ancient dir"
# huge retention keeps it
new_fixture g5-keep2
seed_log
S="$ROOT/acme/widgets"
mk_old "$S/874/20000101T000000Z" 200001010000
printf '{"taskLogArchive":{"retentionDays":100000}}\n' > "$P/.atelier.json"
run_arch --project "$P" --worktree "$WT"
[ -d "$S/874/20000101T000000Z" ] && pass "5: retentionDays 100000 keeps the old dir" || fail "5: old dir pruned despite retentionDays 100000"

new_fixture g5-size
seed_log
S="$ROOT/acme/widgets"
mk_old "$S/874/20200101T000000Z" 202001010000 600
mk_old "$S/874/20210101T000000Z" 202101010000 600
mk_old "$S/874/20220101T000000Z" 202201010000 600
mk_old "$ROOT/acme/other/55/20190101T000000Z" 201901010000 600   # other project: untouched
printf '{"taskLogArchive":{"retentionDays":100000,"maxMiB":1}}\n' > "$P/.atelier.json"
run_arch --project "$P" --worktree "$WT"
eq "5: size -> exit 0" "0" "$EXIT"
[ ! -d "$S/874/20200101T000000Z" ] && pass "5: oldest dir pruned first" || fail "5: oldest dir kept"
[ ! -d "$S/874/20210101T000000Z" ] && pass "5: next oldest pruned until under the cap" || fail "5: second-oldest dir kept"
[ -d "$S/874/20220101T000000Z" ] && pass "5: newest old dir kept once under the cap" || fail "5: newest old dir wrongly pruned"
[ -f "$(dest_of_out)/meta.json" ] && pass "5: new archive kept" || fail "5: new archive gone"
[ -d "$ROOT/acme/other/55/20190101T000000Z" ] && pass "5: other project not counted or pruned" || fail "5: other project's dir pruned by size"

new_fixture g5-zero
seed_log
S="$ROOT/acme/widgets"
mk_old "$S/874/20200101T000000Z" 202001010000 10
printf '{"taskLogArchive":{"retentionDays":100000,"maxMiB":0}}\n' > "$P/.atelier.json"
run_arch --project "$P" --worktree "$WT"
eq "5: maxMiB 0 -> exit 0" "0" "$EXIT"
[ -f "$(dest_of_out)/meta.json" ] && pass "5: maxMiB 0 never prunes the new dir" || fail "5: maxMiB 0 pruned the new archive"
[ ! -d "$S/874/20200101T000000Z" ] && pass "5: maxMiB 0 prunes every older dir" || fail "5: older dir survived maxMiB 0"

# ---------------------------------------------------------------------------
echo "Group 6 — pruning never leaves the archive root"
# ---------------------------------------------------------------------------
new_fixture g6
seed_log
S="$ROOT/acme/widgets"
mkdir -p "$TMP/outside-dir/sub"
printf 'keep me\n' > "$TMP/outside-dir/sub/precious.txt"
touch -t 200001010000 "$TMP/outside-dir" "$TMP/outside-dir/sub"
mkdir -p "$S/874"
ln -s "$TMP/outside-dir" "$S/874/20000101T000000Z"               # old-looking symlink to a dir outside
mkdir -p "$S/mid"
ln -s "$TMP/outside-dir" "$S/mid/20000102T000000Z"
mk_old "$S/874/20000103T000000Z" 200001030000 10
printf '{"taskLogArchive":{"retentionDays":1,"maxMiB":0}}\n' > "$P/.atelier.json"
run_arch --project "$P" --worktree "$WT"
eq "6: exit 0 with symlinked dirs in the subtree" "0" "$EXIT"
[ -f "$TMP/outside-dir/sub/precious.txt" ] && pass "6: file behind a symlinked archive dir is intact" || fail "6: a file outside the archive root was deleted"
[ -d "$TMP/outside-dir" ] && pass "6: directory outside the archive root is intact" || fail "6: directory outside the archive root was deleted"
[ ! -d "$S/874/20000103T000000Z" ] && pass "6: genuine old dir beside the symlinks still pruned" || fail "6: genuine old dir not pruned"
[ -f "$(dest_of_out)/meta.json" ] && pass "6: new archive intact" || fail "6: new archive missing"

# a symlinked archive root: pruning resolves under the real root, outside data is never touched
new_fixture g6b
seed_log
mkdir -p "$TMP/real-root/acme/widgets/874/20000101T000000Z" "$CFG/state"
printf '{}\n' > "$TMP/real-root/acme/widgets/874/20000101T000000Z/meta.json"
touch -t 200001010000 "$TMP/real-root/acme/widgets/874/20000101T000000Z"
mkdir -p "$TMP/unrelated"
printf 'u\n' > "$TMP/unrelated/file"
ln -s "$TMP/real-root" "$ROOT"
printf '{"taskLogArchive":{"retentionDays":1}}\n' > "$P/.atelier.json"
run_arch --project "$P" --worktree "$WT"
[ -f "$TMP/unrelated/file" ] && pass "6: unrelated sibling dir untouched with a symlinked archive root" || fail "6: unrelated dir damaged"

echo
if [ "$fails" -eq 0 ]; then echo "task-log-archive (#874): all passed"; exit 0; else echo "task-log-archive (#874): $fails assertion(s) failed."; exit 1; fi

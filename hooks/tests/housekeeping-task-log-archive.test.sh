#!/usr/bin/env bash
#
# Regression test for #874 — atelier-housekeeping archives a task/* worktree's .task-log/
# (atelier-task-log-archive --reason swept) BEFORE `git worktree remove`, in execute mode only.
#
# Hermetic: every fixture is a temp repo whose `origin` fetch URL is a github.com URL (so the repo
# slug resolves) but whose PUSH URL is a local bare repo, so nothing reaches the network. `gh` is a
# shim (repo -> main, pr -> $GH_PR_STATE). Backend is `files` (no .roadmap.json). A wrapper named
# atelier-task-log-archive sits first on PATH: it records whether the worktree directory still
# existed when it was called, then runs the real helper (or fails on request). Never runs against
# a real project; ATELIER_CONFIG_DIR is a temp dir.
#
# Cases: (a) execute: archived first, then removed, (b) --report stays read-only, (c) a failing
# archive never blocks the removal, (d) taskLogArchive.enabled=false -> removed, nothing archived,
# (e) a merged non-task branch worktree never invokes the archiver.
#
# Run:  hooks/tests/housekeeping-task-log-archive.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOUSEKEEPING="$REPO_ROOT/scripts/atelier-housekeeping"
REAL_ARCHIVE="$REPO_ROOT/scripts/atelier-task-log-archive"

command -v jq  >/dev/null 2>&1 || { echo "  SKIP: jq not on PATH"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "  SKIP: git not on PATH"; exit 0; }

TMP="$(mktemp -d)"
TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected '$2', got '$3'"; fi; }

echo "housekeeping archives .task-log before removing a task worktree (#874)"

BIN="$TMP/bin"
mkdir -p "$BIN"
cat > "$BIN/gh" <<'GHSHIM'
#!/usr/bin/env bash
case "${1:-}" in
  repo) printf 'main\n' ;;
  pr)   printf '%s' "${GH_PR_STATE:-MERGED}" ;;
esac
exit 0
GHSHIM
chmod +x "$BIN/gh"

cat > "$BIN/atelier-task-log-archive" <<ARCHSHIM
#!/usr/bin/env bash
wt=""; prev=""
for a in "\$@"; do [ "\$prev" = "--worktree" ] && wt="\$a"; prev="\$a"; done
if [ -d "\$wt" ]; then here=present; else here=gone; fi
printf 'called worktree=%s %s args=%s\n' "\$wt" "\$here" "\$*" >> "\$ARCH_CALLS"
if [ -n "\${ARCH_FAIL:-}" ]; then echo "failed — simulated" >&2; exit 2; fi
exec bash "$REAL_ARCHIVE" "\$@"
ARCHSHIM
chmod +x "$BIN/atelier-task-log-archive"

# new_fixture <name> [branch] — sets REPO, CFG, BARE, WT, CALLS. A merged branch with a worktree
# whose .task-log holds one attempt log and a decisions file.
new_fixture() {
  local base="$TMP/$1" branch="${2:-task/874-archive-me}"
  REPO="$base/repo"; CFG="$base/cfg"; BARE="$base/remote.git"; WT="$base/wt"; CALLS="$base/calls.log"
  mkdir -p "$REPO" "$CFG"
  : > "$CALLS"
  git init -q --bare "$BARE"
  git -C "$REPO" init -q -b main 2>/dev/null \
    || { git -C "$REPO" init -q; git -C "$REPO" symbolic-ref HEAD refs/heads/main; }
  git -C "$REPO" config user.email "fixture@test"
  git -C "$REPO" config user.name  "Fixture"
  printf '.claude/\n.task-log/\n' > "$REPO/.gitignore"
  printf 'initial\n' > "$REPO/README.md"
  git -C "$REPO" add .gitignore README.md
  git -C "$REPO" commit -qm "init"
  git -C "$REPO" remote add origin https://github.com/fixture/x.git
  git -C "$REPO" remote set-url --push origin "$BARE"
  jq -n --arg p "$REPO" '{"projects":{($p):{"setupVersion":"99.0.0"}}}' > "$CFG/projects.json"
  git -C "$REPO" worktree add -q -b "$branch" "$WT"
  mkdir -p "$WT/.claude" "$WT/.task-log"
  printf '{}\n' > "$WT/.claude/settings.json"
  printf 'attempt\n' > "$WT/.task-log/20261201T000000Z-01.md"
  printf '{"kind":"auto-merge-held","guardrails":["size"]}\n' > "$WT/.task-log/decisions.jsonl"
}

# run_hk <extra args...> — sets OUT and EXIT.
run_hk() {
  OUT="$(PATH="$BIN:$REPO_ROOT/scripts:$PATH" ATELIER_CONFIG_DIR="$CFG" ARCH_CALLS="$CALLS" GH_PR_STATE=MERGED \
           bash "$HOUSEKEEPING" --project "$REPO" --no-stamp "$@" 2>&1)"
  EXIT=$?
}

check_exit() { eq "$1: exit 0" "0" "$EXIT"; }
archive_dirs() { find "$CFG/state/task-logs" -mindepth 4 -maxdepth 4 -type d 2>/dev/null | wc -l | tr -d ' '; }
calls() { wc -l < "$CALLS" | tr -d ' '; }

# ---- (a) execute: archived while the worktree still exists, then removed ----
new_fixture a
run_hk --yes
check_exit "(a)"
[ ! -d "$WT" ] && pass "(a): worktree removed" || fail "(a): worktree still present — output: $OUT"
eq "(a): archiver called once" "1" "$(calls)"
grep -q 'present' "$CALLS" && pass "(a): worktree still existed when the archiver ran (archive precedes removal)" \
  || fail "(a): archiver ran after removal: $(cat "$CALLS")"
grep -qF -- "--reason swept" "$CALLS" && pass "(a): --reason swept" || fail "(a): missing --reason swept: $(cat "$CALLS")"
grep -qF -- "--branch task/874-archive-me" "$CALLS" && pass "(a): --branch passed" || fail "(a): missing --branch: $(cat "$CALLS")"
grep -qF -- "--project $REPO" "$CALLS" && pass "(a): --project passed" || fail "(a): missing --project: $(cat "$CALLS")"
eq "(a): one archive written" "1" "$(archive_dirs)"
M="$(find "$CFG/state/task-logs" -name meta.json | head -n 1)"
eq "(a): archive meta reason" "swept" "$(jq -r .reason "$M" 2>/dev/null)"
eq "(a): archive meta branch" "task/874-archive-me" "$(jq -r .branch "$M" 2>/dev/null)"
eq "(a): archive holds the attempt log" "1" "$(find "$CFG/state/task-logs" -name '*-01.md' | wc -l | tr -d ' ')"
eq "(a): archive keyed fixture/x/874" "1" "$(find "$CFG/state/task-logs/fixture/x/874" -name meta.json 2>/dev/null | wc -l | tr -d ' ')"

# ---- (b) --report is read-only ----
new_fixture b
run_hk --report
check_exit "(b)"
[ -d "$WT" ] && pass "(b): worktree untouched" || fail "(b): --report removed the worktree"
eq "(b): archiver never called" "0" "$(calls)"
[ ! -e "$CFG/state/task-logs" ] && pass "(b): no archive state created" || fail "(b): --report wrote an archive"
[ -f "$WT/.task-log/decisions.jsonl" ] && pass "(b): .task-log untouched" || fail "(b): .task-log changed"

# ---- (c) a failing archive never blocks the removal ----
new_fixture c
ARCH_FAIL=1 run_hk --yes
check_exit "(c)"
eq "(c): archiver was attempted" "1" "$(calls)"
[ ! -d "$WT" ] && pass "(c): worktree removed despite the archive failure" || fail "(c): worktree kept after archive failure — output: $OUT"
if grep -qF -- "Archive:" <<<"$OUT"; then pass "(c): failure surfaced as a warning"; else fail "(c): no 'Archive:' warning — output: $OUT"; fi
eq "(c): nothing archived" "0" "$(archive_dirs)"

# ---- (d) taskLogArchive.enabled=false: removed, nothing archived ----
new_fixture d
printf '{"taskLogArchive":{"enabled":false}}\n' > "$REPO/.atelier.json"
run_hk --yes
check_exit "(d)"
[ ! -d "$WT" ] && pass "(d): worktree removed" || fail "(d): worktree still present — output: $OUT"
eq "(d): nothing archived" "0" "$(archive_dirs)"

# ---- (e) merged non-task branch: archiver never invoked ----
new_fixture e fix/874-not-a-task
run_hk --yes
check_exit "(e)"
eq "(e): archiver not called for a fix/* worktree" "0" "$(calls)"
eq "(e): nothing archived" "0" "$(archive_dirs)"

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; exit 0; else echo "$fails failure(s)"; exit 1; fi

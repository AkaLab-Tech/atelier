#!/usr/bin/env bash
#
# Regression test for task #414 — atelier-pr-size-check must
#   (#370) fail closed: any failed git/gh call or bad payload exits 2, never "0 / OK"
#   (#397) diff against origin/<base> when it exists (local base as a noted fallback)
#   (#361) keep exempt globs as globs (no pathname expansion against the cwd)
#   (#380) exempt generated/ and __generated__/ at any depth, root included
#   (#384) cap exempt-only PRs (prSize.maxExemptOnlyLines, default 400)
#   plus: additive config, root tracking files, gh run from --project, and a
#   a paginated (>100 files) PR file list, and a file list that does not match
#   changedFiles (or a failed gh api call) exits 2 (#920).
#
# Hermetic: temp git repos with a local bare origin, a gh shim on PATH that
# answers `pr view --json changedFiles` and the paginated
# `api --paginate repos/<R>/pulls/<NN>/files` call, no network. bash 3.2 safe.
#
# Run:  hooks/tests/pr-size-check-fail-closed.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/atelier-pr-size-check"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

command -v jq >/dev/null 2>&1 || { echo "  SKIP: jq not on PATH"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "  SKIP: git not on PATH"; exit 0; }

# ---------- assertion helpers ----------
assert_eq() { # name expected actual
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}
assert_contains() { # name haystack needle
  case "$2" in *"$3"*) pass "$1" ;; *) fail "$1 (missing '$3' in: $2)" ;; esac
}
assert_not_contains() { # name haystack needle
  case "$2" in *"$3"*) fail "$1 (unexpected '$3' in: $2)" ;; *) pass "$1" ;; esac
}
counted_line() { printf '%s\n' "$OUT" | grep '^Counted:' || true; }
exempt_line()  { printf '%s\n' "$OUT" | grep '^Exempt:' || true; }

# ---------- gh shim ----------
# GH_MODE=fail -> every call exits 1; GH_API_MODE=fail -> only `gh api` fails.
# `pr view` cats $GH_PAYLOAD; `api` cats $GH_FILES (the post-`--jq` TSV lines,
# as `gh api --paginate --jq` emits them across pages). Every call's argv is
# appended to $GH_ARGS_LOG; the physical cwd goes to $GH_CWD_LOG.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'SHIMEOF'
#!/usr/bin/env bash
pwd -P > "$GH_CWD_LOG"
printf '%s\n' "$*" >> "$GH_ARGS_LOG"
if [ "${GH_MODE:-ok}" = "fail" ]; then
  echo "gh: simulated failure" >&2
  exit 1
fi
case "$1" in
  api)
    if [ "${GH_API_MODE:-ok}" = "fail" ]; then
      echo "gh: simulated api failure" >&2
      exit 1
    fi
    cat "$GH_FILES"
    ;;
  *) cat "$GH_PAYLOAD" ;;
esac
SHIMEOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"
export GH_CWD_LOG="$TMP/gh.cwd"
export GH_ARGS_LOG="$TMP/gh.args"
export GH_PAYLOAD="$TMP/payload.json"
export GH_FILES="$TMP/files.tsv"
export GH_MODE=ok
export GH_API_MODE=ok
: > "$GH_ARGS_LOG"

# pr_payload <changedFiles> <path:add:del>...
pr_payload() {
  local changed="$1" spec p a d
  shift
  : > "$GH_FILES"
  for spec in "$@"; do
    IFS=: read -r p a d <<<"$spec"
    printf '%s\t%s\t%s\n' "$a" "$d" "$p" >> "$GH_FILES"
  done
  printf '{"changedFiles":%s}\n' "$changed" > "$GH_PAYLOAD"
}

# ---------- repo helpers ----------
N=0
R=""
mkrepo() {
  N=$((N + 1))
  R="$TMP/repo$N"
  local origin="$TMP/origin$N.git"
  mkdir -p "$R"
  git init -q --bare "$origin"
  git -C "$R" init -q
  git -C "$R" symbolic-ref HEAD refs/heads/main
  git -C "$R" config user.email t@example.com
  git -C "$R" config user.name t
  git -C "$R" config commit.gpgsign false
  echo base > "$R/README.md"
  git -C "$R" add -A
  git -C "$R" commit -q -m base
  git -C "$R" remote add origin "$origin"
  git -C "$R" push -q origin main
}
add_lines() { # path n  (relative to $R)
  mkdir -p "$(dirname "$R/$1")"
  seq 1 "$2" | sed 's/^/line /' > "$R/$1"
}
commit_all() {
  git -C "$R" add -A
  git -C "$R" commit -q -m "$1"
}
write_cfg() { printf '%s\n' "$1" > "$R/.atelier.json"; }

# run <cwd> <args...>  -> sets OUT, ERR, RC
run() {
  local cwd="$1"
  shift
  (cd "$cwd" && bash "$SCRIPT" "$@") >"$TMP/o" 2>"$TMP/e"
  RC=$?
  OUT="$(cat "$TMP/o")"
  ERR="$(cat "$TMP/e")"
}
assert_never_ok() { # name
  assert_not_contains "$1: no OK verdict" "$OUT" "Verdict:     OK"
  assert_not_contains "$1: no 0/0 counted line" "$OUT" "0 line(s) across 0 file(s)"
}

OTHER="$TMP/other"
mkdir -p "$OTHER"

# =============================================================================
echo "Fail closed (#370)"
mkrepo
git -C "$R" checkout -q -b feat
add_lines src/a.ts 5
commit_all feat

run "$OTHER" --branch feat --base nope --project "$R"
assert_eq "nonexistent base exits 2" 2 "$RC"
assert_contains "nonexistent base names the ref" "$ERR" "nope"
assert_never_ok "nonexistent base"

run "$OTHER" --branch ghost --project "$R"
assert_eq "nonexistent branch exits 2" 2 "$RC"
assert_contains "nonexistent branch names the ref" "$ERR" "ghost"
assert_never_ok "nonexistent branch"

pr_payload 1 "src/a.ts:5:0"
GH_MODE=fail run "$OTHER" --pr 7 --project "$R"
assert_eq "failing gh pr view exits 2" 2 "$RC"
assert_contains "failing gh pr view names the PR" "$ERR" "gh pr view 7"
assert_never_ok "failing gh"

pr_payload 1 "src/a.ts:5:0"
GH_API_MODE=fail run "$OTHER" --pr 7 --project "$R"
assert_eq "failing gh api exits 2" 2 "$RC"
assert_contains "failing gh api names the PR" "$ERR" "gh api pulls/7/files failed"
assert_never_ok "failing gh api"

printf 'this is not json\n' > "$GH_PAYLOAD"
run "$OTHER" --pr 8 --project "$R"
assert_eq "invalid gh JSON exits 2" 2 "$RC"
assert_contains "invalid gh JSON names the PR" "$ERR" "gh pr view 8"
assert_never_ok "invalid gh JSON"

printf '[]\n' > "$GH_PAYLOAD"
run "$OTHER" --pr 9 --project "$R"
assert_eq "wrong-shape gh JSON exits 2" 2 "$RC"
assert_never_ok "wrong-shape gh JSON"

# =============================================================================
echo "Diff against origin/<base> (#397)"
mkrepo
# main gets a large change, pushed; the feature branches from it; local main
# is then rewound so it is behind origin/main.
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do add_lines "big/f$i.ts" 30; done
commit_all big-base
git -C "$R" push -q origin main
git -C "$R" checkout -q -b feat
add_lines src/small.ts 3
commit_all small
git -C "$R" checkout -q main
git -C "$R" reset -q --hard HEAD~1

run "$OTHER" --branch feat --project "$R"
assert_eq "stale local base: exit 0" 0 "$RC"
assert_contains "stale local base: resolved ref printed" "$OUT" "Branch:      feat ... origin/main"
assert_eq "stale local base: only the feature file counted" \
  "Counted:     3 line(s) across 1 file(s)" "$(counted_line)"
assert_not_contains "stale local base: no spurious OVERSIZE" "$OUT" "OVERSIZE"

# Only a local base: origin/main removed.
git -C "$R" update-ref -d refs/remotes/origin/main
run "$OTHER" --branch feat --project "$R"
assert_contains "local-only base: note printed" "$OUT" "Base: main (local; origin/main not found)"
assert_contains "local-only base: resolved ref printed" "$OUT" "Branch:      feat ... main"
assert_eq "local-only base: diffs against local main" \
  "Counted:     363 line(s) across 13 file(s)" "$(counted_line)"
assert_eq "local-only base: OVERSIZE exit 1 (stale local base used)" 1 "$RC"

# Neither origin/main nor local main.
git -C "$R" checkout -q feat
git -C "$R" branch -q -D main
run "$OTHER" --branch feat --project "$R"
assert_eq "no base anywhere exits 2" 2 "$RC"
assert_contains "no base anywhere names the base" "$ERR" "main"
assert_never_ok "no base anywhere"

# =============================================================================
echo "Globs stay globs (#361)"
for variant in one several; do
  mkrepo
  git -C "$R" checkout -q -b feat
  add_lines src/x.stories.tsx 7
  add_lines src/y.ts 4
  add_lines src/z.spec.ts 6
  commit_all feat
  write_cfg '{"prSize":{"exempt":["**/*.spec.*","**/*.stories.*"]}}'
  # Untracked files in the project cwd that match the globs exactly.
  mkdir -p "$R/sub"
  : > "$R/sub/one.stories.tsx"
  : > "$R/sub/one.spec.ts"
  if [ "$variant" = "several" ]; then
    : > "$R/sub/two.stories.tsx"
    : > "$R/sub/three.stories.tsx"
    : > "$R/sub/two.spec.ts"
    : > "$R/sub/three.spec.ts"
  fi
  run "$R" --branch feat
  assert_eq "$variant match(es) in cwd: exit 0" 0 "$RC"
  assert_eq "$variant match(es) in cwd: counted" "Counted:     4 line(s) across 1 file(s)" "$(counted_line)"
  assert_eq "$variant match(es) in cwd: exempt" "Exempt:      13 line(s) across 2 file(s)" "$(exempt_line)"
done

echo "Palabrium regression: same figures from project root and unrelated cwd"
mkrepo
git -C "$R" checkout -q -b feat
add_lines src/a.ts 10
add_lines lib/c.ts 5
add_lines src/a.test.ts 20
add_lines tests/b.ts 8
add_lines db/migrations/001.sql 6
add_lines schema.sql 3
commit_all palabrium
write_cfg '{"prSize":{"exempt":["**/*.test.*","**/tests/**","**/migrations/**","**/*.sql"]}}'
# Files in the project root and in the unrelated cwd that match the globs.
mkdir -p "$R/pkg/tests" "$OTHER/pkg/tests" "$OTHER/m/migrations"
: > "$R/pkg/a.test.js"; : > "$R/pkg/tests/t.js"
: > "$OTHER/pkg/a.test.js"; : > "$OTHER/pkg/tests/t.js"; : > "$OTHER/m/migrations/1.sql"; : > "$OTHER/q.sql"

run "$R" --branch feat
root_counted="$(counted_line)"; root_exempt="$(exempt_line)"
assert_eq "palabrium root: counted" "Counted:     15 line(s) across 2 file(s)" "$root_counted"
assert_eq "palabrium root: exempt" "Exempt:      37 line(s) across 4 file(s)" "$root_exempt"
run "$OTHER" --branch feat --project "$R"
assert_eq "palabrium other cwd: counted identical" "$root_counted" "$(counted_line)"
assert_eq "palabrium other cwd: exempt identical" "$root_exempt" "$(exempt_line)"

# =============================================================================
echo "Additive config"
mkrepo
git -C "$R" checkout -q -b feat
add_lines docs/guide.md 9
add_lines pnpm-lock.yaml 11
add_lines src/a.ts 4
commit_all feat
write_cfg '{"prSize":{"exempt":["docs/**"]}}'
run "$OTHER" --branch feat --project "$R"
assert_eq "docs/** + defaults: counted" "Counted:     4 line(s) across 1 file(s)" "$(counted_line)"
assert_eq "docs/** + defaults: exempt" "Exempt:      20 line(s) across 2 file(s)" "$(exempt_line)"

write_cfg '{"prSize":{"maxLines":300}}'
run "$OTHER" --branch feat --project "$R"
assert_eq "missing exempt list = defaults only: counted" "Counted:     13 line(s) across 2 file(s)" "$(counted_line)"
assert_eq "missing exempt list = defaults only: exempt" "Exempt:      11 line(s) across 1 file(s)" "$(exempt_line)"

write_cfg '{"prSize":{"exempt":[]}}'
run "$OTHER" --branch feat --project "$R"
assert_eq "empty exempt list = defaults only: counted" "Counted:     13 line(s) across 2 file(s)" "$(counted_line)"
assert_eq "empty exempt list = defaults only: exempt" "Exempt:      11 line(s) across 1 file(s)" "$(exempt_line)"

# =============================================================================
echo "Generated dirs (#380)"
mkrepo
git -C "$R" checkout -q -b feat
add_lines generated/a.ts 2
add_lines __generated__/b.ts 3
add_lines src/generated/c.ts 4
add_lines a/b/__generated__/d.ts 5
add_lines src/real.ts 6
commit_all feat
run "$OTHER" --branch feat --project "$R"
assert_eq "generated dirs: counted" "Counted:     6 line(s) across 1 file(s)" "$(counted_line)"
assert_eq "generated dirs: exempt" "Exempt:      14 line(s) across 4 file(s)" "$(exempt_line)"

# =============================================================================
echo "Exempt-only cap (#384)"
exempt_only() { # lines -> sets up repo with one exempt file of N lines
  mkrepo
  git -C "$R" checkout -q -b feat
  add_lines tests/big.ts "$1"
  commit_all feat
}
exempt_only 401
run "$OTHER" --branch feat --project "$R"
assert_eq "exempt-only 401: OVERSIZE exit 1" 1 "$RC"
assert_contains "exempt-only 401: verdict" "$OUT" "Verdict:     OVERSIZE"
assert_contains "exempt-only 401: reason" "$OUT" "exempt-only PR"

exempt_only 400
run "$OTHER" --branch feat --project "$R"
assert_eq "exempt-only exactly 400: exit 0" 0 "$RC"
assert_contains "exempt-only exactly 400: OK" "$OUT" "Verdict:     OK"

exempt_only 399
run "$OTHER" --branch feat --project "$R"
assert_eq "exempt-only 399: exit 0" 0 "$RC"

exempt_only 11
write_cfg '{"prSize":{"maxExemptOnlyLines":10}}'
run "$OTHER" --branch feat --project "$R"
assert_eq "cap overridden to 10, 11 lines: exit 1" 1 "$RC"
assert_contains "cap overridden: reason" "$OUT" "exempt-only PR"
exempt_only 10
write_cfg '{"prSize":{"maxExemptOnlyLines":10}}'
run "$OTHER" --branch feat --project "$R"
assert_eq "cap overridden to 10, 10 lines: exit 0" 0 "$RC"

exempt_only 450
write_cfg '{"prSize":{"maxExemptOnlyLines":500}}'
run "$OTHER" --branch feat --project "$R"
assert_eq "cap raised to 500, 450 lines: exit 0" 0 "$RC"

for bad in '"x"' '-1' '1.5'; do
  write_cfg "{\"prSize\":{\"maxExemptOnlyLines\":$bad}}"
  run "$OTHER" --branch feat --project "$R"
  assert_eq "maxExemptOnlyLines=$bad exits 2" 2 "$RC"
  assert_contains "maxExemptOnlyLines=$bad names the key" "$ERR" "maxExemptOnlyLines"
  assert_never_ok "maxExemptOnlyLines=$bad"
done

# =============================================================================
echo "Tracking files: --branch before/after the tracking commit and --pr agree"
mkrepo
git -C "$R" checkout -q -b feat
add_lines src/a.ts 5
commit_all src
run "$OTHER" --branch feat --project "$R"
before_counted="$(counted_line)"
assert_eq "tracking: before-commit counted" "Counted:     5 line(s) across 1 file(s)" "$before_counted"

add_lines ROADMAP.md 12
add_lines IN_PROGRESS.md 3
add_lines HISTORY.md 4
commit_all tracking
run "$OTHER" --branch feat --project "$R"
assert_eq "tracking: after-commit counted unchanged" "$before_counted" "$(counted_line)"
assert_eq "tracking: after-commit exempt" "Exempt:      19 line(s) across 3 file(s)" "$(exempt_line)"
branch_exempt="$(exempt_line)"

pr_payload 4 "src/a.ts:5:0" "ROADMAP.md:12:0" "IN_PROGRESS.md:3:0" "HISTORY.md:4:0"
run "$OTHER" --pr 5 --project "$R"
assert_eq "tracking: --pr counted equals --branch" "$before_counted" "$(counted_line)"
assert_eq "tracking: --pr exempt equals --branch" "$branch_exempt" "$(exempt_line)"

# =============================================================================
echo "gh invocation"
mkrepo
pr_payload 1 "src/a.ts:5:0"
rm -f "$GH_CWD_LOG"
run "$OTHER" --pr 5 --project "$R"
assert_eq "--pr without --repo: exit 0" 0 "$RC"
assert_eq "--pr without --repo: gh ran from --project" "$(cd "$R" && pwd -P)" "$(cat "$GH_CWD_LOG" 2>/dev/null)"

pr_payload 5 "src/a.ts:5:0" "src/b.ts:5:0"
run "$OTHER" --pr 5 --project "$R"
assert_eq "listed < changedFiles exits 2" 2 "$RC"
assert_contains "listed < changedFiles message" "$ERR" "size cannot be evaluated"
assert_never_ok "listed < changedFiles"

pr_payload 1 "src/a.ts:5:0" "src/b.ts:5:0"
run "$OTHER" --pr 5 --project "$R"
assert_eq "listed > changedFiles exits 2" 2 "$RC"
assert_contains "listed > changedFiles message" "$ERR" "size cannot be evaluated"
assert_never_ok "listed > changedFiles"

# =============================================================================
echo "Paginated PR file list, more than 100 files (#920)"
mkrepo
# 150 files: 100 counted (src/fNNN.ts, 2 add + 1 del) and 50 exempt
# (tests/**, 3 add + 0 del). Emitted in pages of 100 + 50 like --paginate --jq.
specs=()
i=1
while [ "$i" -le 100 ]; do specs+=("src/f$i.ts:2:1"); i=$((i + 1)); done
i=1
while [ "$i" -le 50 ]; do specs+=("tests/t$i.ts:3:0"); i=$((i + 1)); done
pr_payload 150 "${specs[@]}"
write_cfg '{"prSize":{"maxLines":300,"maxFiles":200,"exempt":["tests/**"]}}'
: > "$GH_ARGS_LOG"
run "$OTHER" --pr 12 --project "$R"
assert_eq "150-file PR under limits: exit 0" 0 "$RC"
assert_eq "150-file PR: counted totals" "Counted:     300 line(s) across 100 file(s)" "$(counted_line)"
assert_eq "150-file PR: exempt totals" "Exempt:      150 line(s) across 50 file(s)" "$(exempt_line)"
assert_contains "150-file PR: OK verdict" "$OUT" "Verdict:     OK"

write_cfg '{"prSize":{"maxLines":299,"maxFiles":99,"exempt":["tests/**"]}}'
run "$OTHER" --pr 12 --project "$R"
assert_eq "150-file PR over both limits: exit 1" 1 "$RC"
assert_eq "150-file PR over limits: same counted totals" "Counted:     300 line(s) across 100 file(s)" "$(counted_line)"
assert_contains "150-file PR over limits: OVERSIZE" "$OUT" "Verdict:     OVERSIZE"

# 3000-file REST cap: changedFiles 3001, API lists 3000.
specs=()
i=1
while [ "$i" -le 3000 ]; do specs+=("src/g$i.ts:1:0"); i=$((i + 1)); done
pr_payload 3001 "${specs[@]}"
run "$OTHER" --pr 13 --project "$R"
assert_eq "3000 listed vs 3001 changed exits 2" 2 "$RC"
assert_contains "3000 listed vs 3001 changed message" "$ERR" "size cannot be evaluated"
assert_never_ok "3000 listed vs 3001 changed"

echo "gh api call shape (#920)"
pr_payload 1 "src/a.ts:5:0"
: > "$GH_ARGS_LOG"
run "$OTHER" --pr 21 --repo acme/widgets --project "$R"
assert_eq "--repo: exit 0" 0 "$RC"
args="$(cat "$GH_ARGS_LOG")"
assert_contains "--repo: pr view carries --repo" "$args" "pr view 21 --repo acme/widgets --json changedFiles"
assert_contains "--repo: api path uses the given repo" "$args" "api --paginate repos/acme/widgets/pulls/21/files?per_page=100"
assert_not_contains "--repo: no placeholder repo" "$args" "{owner}"

: > "$GH_ARGS_LOG"
run "$OTHER" --pr 22 --project "$R"
args="$(cat "$GH_ARGS_LOG")"
assert_contains "no --repo: api path uses {owner}/{repo}" "$args" "api --paginate repos/{owner}/{repo}/pulls/22/files?per_page=100"
assert_not_contains "no --repo: pr view has no --repo" "$args" "--repo"
assert_not_contains "no -X flag reaches gh" "$args" " -X"
assert_not_contains "no --method flag reaches gh" "$args" "--method"
assert_not_contains "no -f/-F field flag reaches gh" "$args" " -f"

echo ""
if [ "$fails" -eq 0 ]; then
  echo "pr-size-check-fail-closed (#414): all assertions passed."
  exit 0
else
  echo "pr-size-check-fail-closed (#414): $fails assertion(s) failed."
  exit 1
fi

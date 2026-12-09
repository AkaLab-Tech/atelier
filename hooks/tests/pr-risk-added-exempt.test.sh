#!/usr/bin/env bash
#
# Regression test for #878 — atelier-pr-risk `reviewRouting.highExemptIfAdded`.
#   - a file NEWLY ADDED under an exempt glob is not high even though a configured
#     `high` glob matches it; it is floored at `medium` (never low, even when a
#     low glob such as **/tests/** also matches) — --branch and --pr
#   - modified, deleted, renamed (both paths), copied, or missing/empty status stay high
#   - added then modified across two commits is a net add: exempt
#   - built-in high paths (package.json, .npmrc, ...) and non-exempt configured
#     high paths (hooks/foo.sh, hooks/hooks.json, hooks/patterns/x) are never exempt
#   - the key is read from the BASE ref only: present only on the PR head -> no effect
#   - mistyped key -> exit 2, `high` on line 1, reason on stderr
#   - missing key / routing off -> behaves as before
#   - --json output keeps its {class, enabled, files:[{path,class}], reason} shape
#
# Hermetic: temp git repos with a local bare origin remote, a gh shim on PATH,
# no network. bash 3.2 safe.
#
# Run:  hooks/tests/pr-risk-added-exempt.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/atelier-pr-risk"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

command -v jq >/dev/null 2>&1 || { echo "  SKIP: jq not on PATH"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "  SKIP: git not on PATH"; exit 0; }

assert_eq() { # name expected actual
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}
assert_contains() { # name haystack needle
  case "$2" in *"$3"*) pass "$1" ;; *) fail "$1 (missing '$3' in: $2)" ;; esac
}

# ---------- gh shim: `pr view` prints $GH_VIEW, `api` prints $GH_API (post --jq) ----------
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'SHIMEOF'
#!/usr/bin/env bash
case "$1" in
  pr) cat "$GH_VIEW" ;;
  api) cat "$GH_API" ;;
  *) exit 1 ;;
esac
SHIMEOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"
export GH_VIEW="$TMP/view.json"
export GH_API="$TMP/api.jsonl"

# gh_recs <f|p|s>...  -> one {f,p,s} record per spec; s may be empty
gh_recs() {
  local spec f rest p s n=$#
  printf '{"changedFiles":%s}\n' "$n" > "$GH_VIEW"
  : > "$GH_API"
  for spec in "$@"; do
    f="${spec%%|*}"; rest="${spec#*|}"
    p="${rest%%|*}"; s="${rest#*|}"
    jq -nc --arg f "$f" --arg p "$p" --arg s "$s" '{f:$f,p:$p,s:$s}' >> "$GH_API"
  done
}

# ---------- repo helpers ----------
CFG='{"reviewRouting":{"enabled":true,"high":["hooks/**"],"highExemptIfAdded":["hooks/tests/**"]}}'
N=0
R=""
B=0
# mkrepo [base-config-json]: base commit on main with a local bare origin; existing
# hooks/tests/x.test.sh, hooks/tests/old.test.sh and lib/src.sh (multi-line, rename-safe).
mkrepo() {
  N=$((N + 1))
  R="$TMP/repo$N"
  local origin="$TMP/origin$N.git" f
  mkdir -p "$R/hooks/tests" "$R/lib"
  git init -q --bare "$origin"
  git -C "$R" init -q
  git -C "$R" symbolic-ref HEAD refs/heads/main
  git -C "$R" config user.email t@example.com
  git -C "$R" config user.name t
  git -C "$R" config commit.gpgsign false
  echo base > "$R/README.md"
  for f in hooks/tests/x.test.sh hooks/tests/old.test.sh lib/src.sh; do
    printf 'line1\nline2\nline3\nline4\nline5\nline6\n' > "$R/$f"
  done
  if [ $# -ge 1 ]; then printf '%s\n' "$1" > "$R/.atelier.json"; fi
  git -C "$R" add -A
  git -C "$R" commit -q -m base
  git -C "$R" remote add origin "$origin"
}
put() { mkdir -p "$(dirname "$R/$1")"; echo "$2" > "$R/$1"; } # path content
commit_all() { git -C "$R" add -A; git -C "$R" commit -q -m "$1"; }
# newbranch: sets BR to a fresh branch cut from main
newbranch() { B=$((B + 1)); BR="b$B"; git -C "$R" checkout -q -b "$BR" main; }
back() { git -C "$R" checkout -q main; }

run() { # args... -> OUT ERR RC (cwd is neutral)
  (cd "$TMP" && bash "$SCRIPT" "$@") >"$TMP/o" 2>"$TMP/e"
  RC=$?
  OUT="$(cat "$TMP/o")"
  ERR="$(cat "$TMP/e")"
}
first() { printf '%s\n' "$OUT" | head -n 1; }
assert_line() { # name class path
  if grep -qxF -- "$(printf '%s\t%s' "$2" "$3")" <<<"$OUT"; then pass "$1"; else fail "$1 (no '$2<TAB>$3' in: $OUT)"; fi
}
assert_failed_closed() { # name
  assert_eq "$1: line 1 is high" "high" "$(first)"
  assert_eq "$1: exit 2" "2" "$RC"
}
branch_run() { run "$R" --base main --branch "$BR"; back; }
pr_run() { run "$R" --base main --pr 7; }

# =============================================================================
echo "added test under a configured high glob: medium floor (not low, not high)"
mkrepo "$CFG"
newbranch; put hooks/tests/new.test.sh a; commit_all add; branch_run
assert_eq "branch: overall is medium" "medium" "$(first)"
assert_line "branch: line-level medium" medium hooks/tests/new.test.sh
assert_eq "branch: not low" "0" "$(printf '%s\n' "$OUT" | grep -c '^low')"
gh_recs "hooks/tests/new.test.sh||added"; pr_run
assert_eq "pr: overall is medium" "medium" "$(first)"
assert_line "pr: line-level medium" medium hooks/tests/new.test.sh

# =============================================================================
echo "modified and deleted existing test stay high"
newbranch; put hooks/tests/x.test.sh changed; commit_all mod; branch_run
assert_eq "branch modified: high" "high" "$(first)"
assert_line "branch modified: line high" high hooks/tests/x.test.sh
newbranch; git -C "$R" rm -q hooks/tests/x.test.sh; commit_all del; branch_run
assert_eq "branch deleted: high" "high" "$(first)"
assert_line "branch deleted: line high" high hooks/tests/x.test.sh
gh_recs "hooks/tests/x.test.sh||modified"; pr_run
assert_eq "pr modified: high" "high" "$(first)"
gh_recs "hooks/tests/x.test.sh||removed"; pr_run
assert_eq "pr removed: high" "high" "$(first)"

# =============================================================================
echo "renames: into, out of, within hooks/tests"
newbranch; git -C "$R" mv lib/src.sh hooks/tests/moved.test.sh; commit_all into; branch_run
assert_eq "branch rename into: high" "high" "$(first)"
assert_line "branch rename into: new path high" high hooks/tests/moved.test.sh
newbranch; git -C "$R" mv hooks/tests/old.test.sh lib/old.sh; commit_all out; branch_run
assert_eq "branch rename out of: high" "high" "$(first)"
assert_line "branch rename out of: old path high" high hooks/tests/old.test.sh
newbranch; git -C "$R" mv hooks/tests/old.test.sh hooks/tests/renamed.test.sh; commit_all within; branch_run
assert_eq "branch rename within: high" "high" "$(first)"
assert_line "branch rename within: old path high" high hooks/tests/old.test.sh
assert_line "branch rename within: new path high" high hooks/tests/renamed.test.sh
gh_recs "hooks/tests/moved.test.sh|lib/src.sh|renamed"; pr_run
assert_line "pr rename into: new path high" high hooks/tests/moved.test.sh
assert_eq "pr rename into: high" "high" "$(first)"
gh_recs "lib/old.sh|hooks/tests/old.test.sh|renamed"; pr_run
assert_line "pr rename out of: old path high" high hooks/tests/old.test.sh
assert_eq "pr rename out of: high" "high" "$(first)"
gh_recs "hooks/tests/renamed.test.sh|hooks/tests/old.test.sh|renamed"; pr_run
assert_line "pr rename within: old path high" high hooks/tests/old.test.sh
assert_line "pr rename within: new path high" high hooks/tests/renamed.test.sh

# =============================================================================
echo "--pr: copied, and missing or empty status, are not added"
gh_recs "hooks/tests/copy.test.sh|hooks/tests/x.test.sh|copied"; pr_run
assert_eq "pr copied: high" "high" "$(first)"
assert_line "pr copied: new path high" high hooks/tests/copy.test.sh
gh_recs "hooks/tests/new.test.sh||"; pr_run
assert_eq "pr empty status: high (fail closed)" "high" "$(first)"
assert_line "pr empty status: line high" high hooks/tests/new.test.sh
printf '{"changedFiles":1}\n' > "$GH_VIEW"
printf '{"f":"hooks/tests/new.test.sh","p":""}\n' > "$GH_API"
pr_run
assert_eq "pr missing status: high (fail closed)" "high" "$(first)"
gh_recs "hooks/tests/new.test.sh|lib/src.sh|added"; pr_run
assert_line "pr added with previous_filename: high" high hooks/tests/new.test.sh

# =============================================================================
echo "added then modified across two commits: still a net add"
newbranch; put hooks/tests/two.test.sh one; commit_all add1; put hooks/tests/two.test.sh two; commit_all add2; branch_run
assert_eq "branch add+modify: medium" "medium" "$(first)"
assert_line "branch add+modify: line medium" medium hooks/tests/two.test.sh

# =============================================================================
echo "configured high paths outside the exempt glob stay high, added or modified"
for f in hooks/foo.sh hooks/hooks.json hooks/patterns/x; do
  newbranch; put "$f" a; commit_all add; branch_run
  assert_line "branch added $f: high" high "$f"
  gh_recs "$f||added"; pr_run
  assert_line "pr added $f: high" high "$f"
  assert_eq "pr added $f: overall high" "high" "$(first)"
  gh_recs "$f||modified"; pr_run
  assert_line "pr modified $f: high" high "$f"
done

# =============================================================================
echo "built-in high is never exempt"
for f in hooks/tests/package.json hooks/tests/.npmrc; do
  newbranch; put "$f" '{}'; commit_all add; branch_run
  assert_line "branch added $f: high" high "$f"
  assert_eq "branch added $f: overall high" "high" "$(first)"
  gh_recs "$f||added"; pr_run
  assert_line "pr added $f: high" high "$f"
done

# =============================================================================
echo "the key is read from the base ref only"
mkrepo '{"reviewRouting":{"enabled":true,"high":["hooks/**"]}}'
newbranch
put .atelier.json "$CFG"
put hooks/tests/new.test.sh a
commit_all "add test and key"; branch_run
assert_line "head-only key: added test stays high" high hooks/tests/new.test.sh
assert_eq "head-only key: overall high" "high" "$(first)"

# =============================================================================
echo "mistyped highExemptIfAdded on base fails closed"
for bad in '"hooks/tests/**"' '{"a":1}' '[1]' '["hooks/tests/**", null]' 'true'; do
  mkrepo "{\"reviewRouting\":{\"enabled\":true,\"high\":[\"hooks/**\"],\"highExemptIfAdded\":$bad}}"
  newbranch; put hooks/tests/new.test.sh a; commit_all add; branch_run
  assert_failed_closed "bad key $bad"
  assert_contains "bad key $bad: reason" "$ERR" "highExemptIfAdded must be an array of strings"
done

# =============================================================================
echo "missing key and routing off behave as before"
mkrepo '{"reviewRouting":{"enabled":true,"high":["hooks/**"]}}'
newbranch; put hooks/tests/new.test.sh a; commit_all add; branch_run
assert_eq "missing key: added test high" "high" "$(first)"
assert_line "missing key: line high" high hooks/tests/new.test.sh
mkrepo '{"reviewRouting":{"enabled":true,"high":["hooks/**"],"highExemptIfAdded":[]}}'
newbranch; put hooks/tests/new.test.sh a; commit_all add; branch_run
assert_eq "empty key: added test high" "high" "$(first)"
mkrepo '{"reviewRouting":{"enabled":true}}'
newbranch; put hooks/tests/new.test.sh a; commit_all add; branch_run
assert_eq "no high globs: added test low (built-in tests glob)" "low" "$(first)"
mkrepo '{"reviewRouting":{"enabled":false,"high":["hooks/**"],"highExemptIfAdded":["hooks/tests/**"]}}'
newbranch; put hooks/tests/new.test.sh a; commit_all add; branch_run
assert_eq "routing off: medium" "medium" "$(first)"
assert_eq "routing off: reason line" "routing: off" "$(printf '%s\n' "$OUT" | sed -n 2p)"
assert_eq "routing off: exit 0" "0" "$RC"

# =============================================================================
echo "--json shape is unchanged"
mkrepo "$CFG"
newbranch; put hooks/tests/new.test.sh a; put hooks/foo.sh b; commit_all add
run "$R" --base main --branch "$BR" --json; back
assert_eq "json: exit 0" "0" "$RC"
assert_eq "json: keys" '["class","enabled","files","reason"]' "$(printf '%s' "$OUT" | jq -c 'keys')"
assert_eq "json: class" "high" "$(printf '%s' "$OUT" | jq -r '.class')"
assert_eq "json: enabled" "true" "$(printf '%s' "$OUT" | jq -r '.enabled')"
assert_eq "json: reason" "static path rules" "$(printf '%s' "$OUT" | jq -r '.reason')"
assert_eq "json: files" '[{"path":"hooks/foo.sh","class":"high"},{"path":"hooks/tests/new.test.sh","class":"medium"}]' "$(printf '%s' "$OUT" | jq -c '.files')"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "FAILED: $fails"
exit 1

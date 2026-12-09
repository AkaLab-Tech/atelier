#!/usr/bin/env bash
#
# Regression test for #849 — atelier-pr-risk (static PR risk classifier).
#   - routing off (no file / no block / enabled:false) -> medium, exit 0, no diff fetched
#   - docs-only -> low; docs + source -> medium; any high path -> high
#   - config globs extend the defaults and cannot remove one (high beats low)
#   - config is read from the BASE ref only (a PR head cannot change its own class)
#   - renames out of a high path -> high (--branch and --pr via previous_filename)
#   - every error fails closed: `high` on line 1, reason on stderr, exit 2
#   - install.sh registers the helper; template block is valid and disabled
#
# Hermetic: temp git repos with a local bare origin remote, a gh shim on PATH,
# no network. bash 3.2 safe.
#
# Run:  hooks/tests/pr-risk-classifier.test.sh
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
REAL_GIT="$(command -v git)"

assert_eq() { # name expected actual
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}
assert_contains() { # name haystack needle
  case "$2" in *"$3"*) pass "$1" ;; *) fail "$1 (missing '$3' in: $2)" ;; esac
}
assert_not_contains() { # name haystack needle
  case "$2" in *"$3"*) fail "$1 (unexpected '$3' in: $2)" ;; *) pass "$1" ;; esac
}

# ---------- gh shim ----------
# Logs every call to $GH_LOG. `gh pr view` prints $GH_VIEW, `gh api` prints
# $GH_API (already post --jq: one {"f":..,"p":..} object per line).
# GH_VIEW_MODE / GH_API_MODE = fail -> exit 1.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'SHIMEOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$1" in
  pr)
    [ "${GH_VIEW_MODE:-ok}" = "fail" ] && { echo "gh: simulated failure" >&2; exit 1; }
    cat "$GH_VIEW" ;;
  api)
    [ "${GH_API_MODE:-ok}" = "fail" ] && { echo "gh: simulated failure" >&2; exit 1; }
    cat "$GH_API" ;;
  *) exit 1 ;;
esac
SHIMEOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"
export GH_LOG="$TMP/gh.log"
export GH_VIEW="$TMP/view.json"
export GH_API="$TMP/api.jsonl"
export GH_VIEW_MODE=ok GH_API_MODE=ok
: > "$GH_LOG"

# gh_files <changedFiles> <path[>previous]>...
gh_files() {
  local changed="$1" spec f p
  shift
  printf '{"changedFiles":%s}\n' "$changed" > "$GH_VIEW"
  : > "$GH_API"
  for spec in "$@"; do
    f="${spec%%>*}"
    p=""
    case "$spec" in *">"*) p="${spec#*>}" ;; esac
    jq -nc --arg f "$f" --arg p "$p" '{f:$f,p:$p}' >> "$GH_API"
  done
}

# ---------- repo helpers ----------
N=0
R=""
# mkrepo [base-config-json]: base commit on main, with a local bare origin remote.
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
  mkdir -p "$R/migrations"
  echo m > "$R/migrations/001.sql"
  if [ $# -ge 1 ]; then printf '%s\n' "$1" > "$R/.atelier.json"; fi
  git -C "$R" add -A
  git -C "$R" commit -q -m base
  git -C "$R" remote add origin "$origin"
}
put() { mkdir -p "$(dirname "$R/$1")"; echo "$2" > "$R/$1"; } # path content
commit_all() { git -C "$R" add -A; git -C "$R" commit -q -m "$1"; }
# feature <files...>: branch `feat` off main touching each file
feature() {
  git -C "$R" checkout -q -b feat main
  local f
  for f in "$@"; do put "$f" "x-$f"; done
  commit_all feat
}

run() { # args... -> OUT ERR RC (cwd is neutral)
  (cd "$TMP" && bash "$SCRIPT" "$@") >"$TMP/o" 2>"$TMP/e"
  RC=$?
  OUT="$(cat "$TMP/o")"
  ERR="$(cat "$TMP/e")"
}
first() { printf '%s\n' "$OUT" | head -n 1; }
has_line() { grep -qxF -- "$(printf '%s\t%s' "$1" "$2")" <<<"$OUT"; }
assert_line() { # name class path
  if has_line "$2" "$3"; then pass "$1"; else fail "$1 (no '$2<TAB>$3' in: $OUT)"; fi
}
assert_failed_closed() { # name
  assert_eq "$1: line 1 is high" "high" "$(first)"
  assert_eq "$1: exit 2" "2" "$RC"
  case "$ERR" in *atelier-pr-risk:*) pass "$1: reason on stderr" ;; *) fail "$1: reason on stderr (got '$ERR')" ;; esac
}

ON='{"reviewRouting":{"enabled":true}}'

# =============================================================================
echo "Routing off -> medium, exit 0, no diff fetched"
: > "$GH_LOG"
mkrepo
feature docs/a.md
run "$R" --base main --branch feat
assert_eq "no .atelier.json: medium" "medium" "$(first)"
assert_contains "no .atelier.json: routing off" "$OUT" "routing: off"
assert_eq "no .atelier.json: exit 0" "0" "$RC"
assert_not_contains "no .atelier.json: no path lines" "$OUT" "docs/a.md"

mkrepo '{"prSize":{"maxLines":5}}'
feature docs/a.md
run "$R" --base main --branch feat
assert_eq "no reviewRouting block: medium" "medium" "$(first)"
assert_contains "no reviewRouting block: routing off" "$OUT" "routing: off"
assert_eq "no reviewRouting block: exit 0" "0" "$RC"

mkrepo '{"reviewRouting":{"enabled":false,"high":["src/**"],"low":["**"]}}'
feature .github/workflows/ci.yml
run "$R" --base main --branch feat
assert_eq "enabled:false: medium" "medium" "$(first)"
assert_eq "enabled:false: exit 0" "0" "$RC"

gh_files 1 package.json
run "$R" --base main --pr 7
assert_eq "enabled:false --pr: medium" "medium" "$(first)"
assert_eq "enabled:false --pr: exit 0" "0" "$RC"
assert_eq "enabled:false --pr: gh shim never called" "0" "$(wc -l < "$GH_LOG" | tr -d ' ')"

run "$R" --base main --branch feat --json
assert_eq "off --json: class" "medium" "$(printf '%s' "$OUT" | jq -r .class)"
assert_eq "off --json: enabled" "false" "$(printf '%s' "$OUT" | jq -r .enabled)"
assert_eq "off --json: reason" "routing: off" "$(printf '%s' "$OUT" | jq -r .reason)"

# =============================================================================
echo "Classification"
mkrepo "$ON"
feature docs/guide.md README.md src/a.test.ts
run "$R" --base main --branch feat
assert_eq "docs/readme/tests only: low" "low" "$(first)"
assert_eq "docs only: exit 0" "0" "$RC"
assert_line "docs path is low" low docs/guide.md
assert_line "root README is low" low README.md
assert_line "test file is low" low src/a.test.ts

mkrepo "$ON"
feature docs/guide.md src/app.ts
run "$R" --base main --branch feat
assert_eq "docs + source: medium" "medium" "$(first)"
assert_line "source is medium" medium src/app.ts
assert_line "docs stays low" low docs/guide.md

mkrepo "$ON"
feature docs/guide.md src/app.ts package.json
run "$R" --base main --branch feat
assert_eq "docs + source + package.json: high" "high" "$(first)"
assert_eq "high is a classification, exit 0" "0" "$RC"
assert_line "package.json high line" high package.json

for hp in .github/workflows/ci.yml Dockerfile services/api/Dockerfile.dev docker-compose.yml \
  pnpm-lock.yaml sub/yarn.lock .npmrc .atelier.json .roadmap.json .claude/settings.json \
  db/migrations/002.sql; do
  mkrepo "$ON"
  feature "$hp" docs/x.md
  run "$R" --base main --branch feat
  assert_eq "default high $hp: high" "high" "$(first)"
  assert_line "default high $hp: line" high "$hp"
done

mkrepo "$ON"
feature docs/guide.md src/app.ts
run "$R" --base main --branch feat --json
assert_eq "--json class" "medium" "$(printf '%s' "$OUT" | jq -r .class)"
assert_eq "--json enabled" "true" "$(printf '%s' "$OUT" | jq -r .enabled)"
assert_eq "--json files" '[{"path":"docs/guide.md","class":"low"},{"path":"src/app.ts","class":"medium"}]' \
  "$(printf '%s' "$OUT" | jq -c .files)"

# =============================================================================
echo "Config globs extend defaults, never remove one"
mkrepo '{"reviewRouting":{"enabled":true,"high":["src/auth/**"],"low":["src/generated/**"]}}'
feature src/auth/login.ts
run "$R" --base main --branch feat
assert_eq "config high glob: high" "high" "$(first)"
assert_line "config high glob line" high src/auth/login.ts

mkrepo '{"reviewRouting":{"enabled":true,"high":["src/auth/**"],"low":["src/generated/**"]}}'
feature src/generated/x.ts
run "$R" --base main --branch feat
assert_eq "config low glob: low" "low" "$(first)"

mkrepo '{"reviewRouting":{"enabled":true,"low":["**"]}}'
feature package.json docs/x.md
run "$R" --base main --branch feat
assert_eq "low:[**] cannot demote package.json: high" "high" "$(first)"
assert_line "package.json still high" high package.json

mkrepo '{"reviewRouting":{"enabled":true,"high":["docs/**"]}}'
feature docs/x.md
run "$R" --base main --branch feat
assert_eq "config high beats default low: high" "high" "$(first)"

mkrepo '{"reviewRouting":{"enabled":true,"high":["src/**"],"low":["src/**"]}}'
feature src/a.ts
run "$R" --base main --branch feat
assert_eq "same glob in high and low: high wins" "high" "$(first)"

mkrepo '{"reviewRouting":{"enabled":true,"high":[],"low":[]}}'
feature docs/x.md
run "$R" --base main --branch feat
assert_eq "empty arrays keep defaults: low" "low" "$(first)"

# =============================================================================
echo "Config read from the base only"
mkrepo "$ON"
git -C "$R" checkout -q -b feat main
printf '%s\n' '{"reviewRouting":{"enabled":false}}' > "$R/.atelier.json"
put src/app.ts x
commit_all "head disables routing"
run "$R" --base main --branch feat
assert_eq "head enabled:false changes nothing: high (.atelier.json edit)" "high" "$(first)"
assert_line "head .atelier.json is high" high .atelier.json
assert_line "head source is medium" medium src/app.ts

mkrepo "$ON"
git -C "$R" checkout -q -b feat main
printf '%s\n' '{"reviewRouting":{"enabled":true,"low":["**"]}}' > "$R/.atelier.json"
put src/app.ts x
commit_all "head sets low **"
run "$R" --base main --branch feat
assert_eq "head low:[**] changes nothing: high" "high" "$(first)"
assert_line "src/app.ts not demoted" medium src/app.ts

mkrepo
git -C "$R" checkout -q -b feat main
printf '%s\n' '{"reviewRouting":{"enabled":true}}' > "$R/.atelier.json"
put docs/x.md x
commit_all "head turns routing on"
run "$R" --base main --branch feat
assert_eq "head enabling routing is ignored (base has none): medium" "medium" "$(first)"
assert_contains "head enabling routing: routing off" "$OUT" "routing: off"

mkrepo "$ON"
feature docs/x.md
printf '%s\n' '{"reviewRouting":{"enabled":false}}' > "$R/.atelier.json"   # uncommitted working-tree edit
run "$R" --base main --branch feat
assert_eq "working-tree config ignored: low" "low" "$(first)"

# =============================================================================
echo "Renames classify both paths"
mkrepo "$ON"
git -C "$R" checkout -q -b feat main
mkdir -p "$R/docs"
git -C "$R" mv migrations/001.sql docs/001.md
commit_all "rename out of migrations"
run "$R" --base main --branch feat
assert_eq "--branch rename out of high path: high" "high" "$(first)"
assert_line "rename old path is high" high migrations/001.sql
assert_line "rename new path is low" low docs/001.md

: > "$GH_LOG"
gh_files 1 "docs/001.md>migrations/001.sql"
run "$R" --base main --pr 12 --repo o/n
assert_eq "--pr rename via previous_filename: high" "high" "$(first)"
assert_line "--pr previous path high" high migrations/001.sql
assert_line "--pr new path low" low docs/001.md
assert_eq "--pr rename: exit 0" "0" "$RC"
assert_contains "gh pr view got --repo" "$(cat "$GH_LOG")" "pr view 12 --repo o/n"
assert_contains "gh api uses the repo and PR" "$(cat "$GH_LOG")" "repos/o/n/pulls/12/files"

gh_files 2 docs/a.md src/b.ts
run "$R" --base main --pr 12
assert_eq "--pr docs + source: medium" "medium" "$(first)"
gh_files 1 docs/a.md
run "$R" --base main --pr 12 --json
assert_eq "--pr --json class" "low" "$(printf '%s' "$OUT" | jq -r .class)"

# =============================================================================
echo "Fail closed (exit 2, high)"
mkrepo "$ON"
feature src/a.ts
run "$R" --base nope --branch feat
assert_failed_closed "unresolvable base"
assert_contains "unresolvable base: reason" "$ERR" "cannot resolve base ref nope"

run "$R" --base main --branch nope
assert_failed_closed "unresolvable branch"

run "$R" --base main --branch feat --bogus
assert_failed_closed "unknown flag"

run "$R" --base main
assert_failed_closed "neither --pr nor --branch"

run "$R" --base main --branch feat --pr 3
assert_failed_closed "both --pr and --branch"

run "$R" --branch feat
assert_failed_closed "missing --base"

run "$R" --base main --pr abc
assert_failed_closed "non-numeric --pr"

mkrepo '{ not json'
feature src/a.ts
run "$R" --base main --branch feat
assert_failed_closed "unparseable base .atelier.json"
assert_contains "unparseable: reason" "$ERR" "not valid JSON"

mkrepo '[1,2]'
feature src/a.ts
run "$R" --base main --branch feat
assert_failed_closed "base .atelier.json not an object"

for cfg in \
  '{"reviewRouting":"yes"}' \
  '{"reviewRouting":[]}' \
  '{"reviewRouting":{"enabled":true,"high":"src/**"}}' \
  '{"reviewRouting":{"enabled":true,"high":[1]}}' \
  '{"reviewRouting":{"enabled":true,"low":{"a":"b"}}}' \
  '{"reviewRouting":{"enabled":true,"low":["ok",null]}}'; do
  mkrepo "$cfg"
  feature src/a.ts
  run "$R" --base main --branch feat
  assert_failed_closed "wrong types $cfg"
done

# failed git diff: base and branch resolve, but `git diff` itself fails
mkrepo "$ON"
feature src/a.ts
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/git" <<GITEOF
#!/usr/bin/env bash
for a in "\$@"; do [ "\$a" = diff ] && { echo "git: simulated diff failure" >&2; exit 1; }; done
exec "$REAL_GIT" "\$@"
GITEOF
chmod +x "$TMP/fakebin/git"
OLDPATH="$PATH"
PATH="$TMP/fakebin:$PATH"
run "$R" --base main --branch feat
PATH="$OLDPATH"
assert_failed_closed "failed git diff"
assert_contains "failed git diff: reason" "$ERR" "git diff"

# empty file list while enabled
mkrepo "$ON"
git -C "$R" checkout -q -b feat main
run "$R" --base main --branch feat
assert_failed_closed "empty branch diff while enabled"
assert_contains "empty branch diff: reason" "$ERR" "no changed files"

gh_files 0
run "$R" --base main --pr 5
assert_failed_closed "empty gh list while enabled"

# failed gh calls
gh_files 1 src/a.ts
GH_VIEW_MODE=fail run "$R" --base main --pr 5
assert_failed_closed "failed gh pr view"
GH_API_MODE=fail run "$R" --base main --pr 5
assert_failed_closed "failed gh api"

# unexpected gh payloads
echo '{"changedFiles":"many"}' > "$GH_VIEW"
run "$R" --base main --pr 5
assert_failed_closed "changedFiles not a number"
echo '{"title":"x"}' > "$GH_VIEW"
run "$R" --base main --pr 5
assert_failed_closed "changedFiles missing"
echo 'garbage' > "$GH_VIEW"
run "$R" --base main --pr 5
assert_failed_closed "gh pr view not JSON"
gh_files 1 src/a.ts
echo 'not json at all' > "$GH_API"
run "$R" --base main --pr 5
assert_failed_closed "gh api payload not JSON"

# truncated list
gh_files 3000 docs/a.md docs/b.md
run "$R" --base main --pr 5
assert_failed_closed "truncated gh list"
assert_contains "truncated: reason" "$ERR" "only 2 were listed"
assert_not_contains "truncated: never low" "$OUT" "low"

# =============================================================================
echo "--help"
run --help
assert_eq "--help exit 0" "0" "$RC"
assert_contains "--help shows usage" "$OUT" "atelier-pr-risk"

# =============================================================================
echo "Registration"
assert_contains "install.sh symlinks the helper" "$(cat "$REPO_ROOT/install.sh")" "_phase_c_1_symlink_helper atelier-pr-risk"
tpl="$REPO_ROOT/templates/atelier.template.json"
if jq -e . "$tpl" >/dev/null 2>&1; then pass "template is valid JSON"; else fail "template is valid JSON"; fi
assert_eq "template reviewRouting.enabled is false" "false" "$(jq -r '.reviewRouting.enabled' "$tpl")"
assert_eq "template reviewRouting.high is []" "[]" "$(jq -c '.reviewRouting.high' "$tpl")"
assert_eq "template reviewRouting.low is []" "[]" "$(jq -c '.reviewRouting.low' "$tpl")"
assert_eq "template reviewRouting.highExemptIfAdded is []" "[]" "$(jq -c '.reviewRouting.highExemptIfAdded' "$tpl")"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "FAILED: $fails"
exit 1

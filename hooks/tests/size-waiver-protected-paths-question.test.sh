#!/usr/bin/env bash
#
# Tests for #885 (883b) — scripts/atelier-size-waiver --question --kind protected-paths:
# the question payload listing every held path, the opt-out (autoMerge.protectedPathsSelector
# read from origin/<base>:.atelier.json only), and the exit-2 fail-closed paths.
#
# Hermetic: `gh` and `atelier-pr-risk` are PATH shims serving fixtures from $FIX
#   - `gh pr view` returns $FIX/pr.json (headRefOid, baseRefName, files, changedFiles in one call);
#     $FIX/prfail makes it fail; $FIX/fail makes every gh call fail.
#   - `gh api` serves the package.json version-only check from $FIX/pkg.base / $FIX/pkg.head.
#   - `atelier-pr-risk` prints $FIX/risk.out and exits $FIX/risk.rc; its argv goes to $FIX/risk.args.
# The project is a throwaway git repo whose refs/remotes/origin/main is the "base" read by the helper.
#
# Run:  hooks/tests/size-waiver-protected-paths-question.test.sh
# Exit: 0 = all passed, 1 = at least one failed.

set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HELPER="$ROOT/scripts/atelier-size-waiver"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FIX="$TMP/fix"; mkdir -p "$TMP/bin" "$FIX" "$TMP/cfg/gh/author" "$TMP/cfg/gh/reviewer"

PASS=0; FAILN=0
pass() { PASS=$((PASS+1)); echo "  PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "  FAIL: $1"; }

cat > "$TMP/bin/gh" << 'SHIMEOF'
#!/usr/bin/env bash
[ -f "$FIX/fail" ] && { echo "gh: boom" >&2; exit 1; }
case "$1 $2" in
  "api user")
    case "${GH_CONFIG_DIR:-}" in
      */gh/author) echo author-bot ;;
      */gh/reviewer) echo reviewer-bot ;;
      *) exit 1 ;;
    esac ;;
  "pr view") [ -f "$FIX/prfail" ] && exit 1; cat "$FIX/pr.json" ;;
  "api --paginate") [ -f "$FIX/filesfail" ] && exit 1; printf '%s\n' "$*" >> "$FIX/files.args"; jq -r '.files[]?.path' "$FIX/pr.json" ;;
  api\ repos/*/pulls/*) [ -f "$FIX/pkgfail" ] && exit 1; printf 'basesha\theadsha\n' ;;
  api\ repos/*/compare/*) echo mbsha ;;
  api\ repos/*/contents/package.json*)
    case "$2" in *ref=mbsha) cat "$FIX/pkg.base" ;; *) cat "$FIX/pkg.head" ;; esac ;;
  *) echo "gh-stub: unexpected: $*" >&2; exit 1 ;;
esac
SHIMEOF
cat > "$TMP/bin/atelier-pr-risk" << 'SHIMEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$FIX/risk.args"
cat "$FIX/risk.out" 2>/dev/null
exit "$(cat "$FIX/risk.rc" 2>/dev/null || echo 0)"
SHIMEOF
chmod +x "$TMP/bin/gh" "$TMP/bin/atelier-pr-risk"
export FIX PATH="$TMP/bin:$PATH" ATELIER_CONFIG_DIR="$TMP/cfg" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

H="1111111111111111111111111111111111111111"

# prj <path>...: PR 7 on base main at head $H touching exactly these files.
prj() {
  printf '%s\n' "$@" | jq -R -s --arg h "$H" \
    '(split("\n") | map(select(length > 0))) as $f
     | {author:{login:"carol"},headRefOid:$h,baseRefName:"main",url:"https://github.com/o/r/pull/7",reviews:[],
        changedFiles:($f|length),files:($f|map({path:.}))}' > "$FIX/pr.json"
}
# risk <class> [high-path...]: classifier output; a medium file is always present.
risk() {
  local c="$1"; shift
  printf '%s\n' "$@" | jq -R -s --arg c "$c" \
    '(split("\n") | map(select(length > 0))) as $f
     | {class:$c,reason:"touches the release surface",files:([{path:"docs/medium.md",class:"medium"}] + ($f|map({path:.,class:"high"})))}' > "$FIX/risk.out"
  echo 0 > "$FIX/risk.rc"
}
P="$TMP/proj"; mkdir -p "$P"
git -C "$P" init -q -b main
# shellcheck disable=SC2120
# setbase [<.atelier.json text>]: new origin/main commit; no argument = no .atelier.json there.
setbase() {
  rm -f "$P/.atelier.json"
  [ $# -gt 0 ] && printf '%s' "$1" > "$P/.atelier.json"
  git -C "$P" add -A
  git -C "$P" -c user.name=t -c user.email=t@e -c commit.gpgsign=false commit -q --allow-empty -m base
  git -C "$P" update-ref refs/remotes/origin/main HEAD
}
run() { OUT="$(bash "$HELPER" "$@" 2>/dev/null)"; RC=$?; }
expect() { # label want rc args...
  local label="$1" want="$2" rc="$3"; shift 3
  run "$@"
  if [ "$OUT" = "$want" ] && [ "$RC" = "$rc" ]; then pass "$label"; else fail "$label — got '$OUT' rc=$RC, want '$want' rc=$rc"; fi
}
reset() { rm -f "$FIX"/fail "$FIX"/prfail "$FIX"/pkgfail "$FIX"/risk.args; setbase; printf '{"name":"x","version":"1.0.0"}' > "$FIX/pkg.base"; cp "$FIX/pkg.base" "$FIX/pkg.head"; }

# shellcheck source=/dev/null
source "$ROOT/hooks/lib/protected-paths-record.sh"

reset
echo "== question payload =="
prj pnpm-lock.yaml src/a.js; risk low
run --question --kind protected-paths o/r 7 --project "$P"
WANT="$(ppr_question o/r 7 "$H" en pnpm-lock.yaml)"
if [ "$RC" = 0 ] && [ "$OUT" = "$WANT" ]; then pass "static lockfile only -> canonical payload, exit 0"; else fail "static lockfile — got '$OUT' rc=$RC"; fi
DG="$(ppr_digest pnpm-lock.yaml)"
[ "$(printf '%s' "$OUT" | jq -r '.[0].question | contains("[atelier protected-paths o/r#7 @'"$H"' paths:'"$DG"' n=1]")')" = true ] \
  && pass "payload carries the marker with live sha, digest and count" || fail "marker missing: $OUT"
[ "$(cat "$FIX/risk.args")" = "$P --base origin/main --pr 7 --repo o/r --json" ] \
  && pass "classifier runs against origin/<base> for this PR" || fail "risk argv: $(cat "$FIX/risk.args")"

# Every static family, a risk-high path that duplicates a static one, a distinct risk-high path.
prj .github/workflows/ci.yml Dockerfile Dockerfile.dev sub/app.Dockerfile docker-compose.yml docker-compose.override.yml \
  package-lock.json yarn.lock pnpm-lock.yaml src/ok.js
risk high pnpm-lock.yaml scripts/release.sh
run --question --kind protected-paths o/r 7 --project "$P"
HELD=(.github/workflows/ci.yml Dockerfile Dockerfile.dev docker-compose.override.yml docker-compose.yml package-lock.json pnpm-lock.yaml scripts/release.sh sub/app.Dockerfile yarn.lock)
if [ "$RC" = 0 ] && [ "$OUT" = "$(ppr_question o/r 7 "$H" en "${HELD[@]}")" ]; then pass "every static family + risk paths, deduplicated and sorted"; else fail "full list — got '$OUT' rc=$RC"; fi
case "$OUT" in *src/ok.js*|*docs/medium.md*) fail "non-held or medium path leaked into the question" ;; *) pass "non-held and risk-medium paths are not listed" ;; esac
[ "$(printf '%s' "$OUT" | jq -r '.[0].question' | grep -c '^- ')" = 10 ] && pass "each held path is one line, 10 in total" || fail "line count"

run --question --kind protected-paths o/r 7 --project "$P" --lang es
if [ "$RC" = 0 ] && [ "$OUT" = "$(ppr_question o/r 7 "$H" es "${HELD[@]}")" ] \
  && [ "$(printf '%s' "$OUT" | jq -r '.[0].options[0].label')" = "Sí, apruebo estos archivos protegidos" ]; then
  pass "--lang es -> Spanish affirmative label first"; else fail "--lang es — got '$OUT' rc=$RC"; fi
run --question --kind protected-paths o/r 7 --project "$P" --lang fr
[ "$RC" = 2 ] && pass "--lang fr -> exit 2" || fail "--lang fr rc=$RC"
run --question --kind protected-paths o/r 7
[ "$RC" = 2 ] && pass "no --project -> exit 2" || fail "no --project rc=$RC"

echo "== risk-only paths and no paths =="
prj src/a.js; risk high scripts/release.sh
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 0 ] && [ "$OUT" = "$(ppr_question o/r 7 "$H" en scripts/release.sh)" ] && pass "risk-high path alone is listed" || fail "risk-only — got '$OUT' rc=$RC"

prj src/a.js; printf '%s' '{"class":"high","reason":"hook change","files":[]}' > "$FIX/risk.out"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 0 ] && [ "$OUT" = "$(ppr_question o/r 7 "$H" en '(risk: high — hook change)')" ] && pass "high class with no high file -> synthetic (risk: high — reason) entry" || fail "synthetic — got '$OUT' rc=$RC"

prj src/a.js docs/x.md; risk low
expect "nothing held -> question=none, exit 1" "question=none (no protected paths held)" 1 --question --kind protected-paths o/r 7 --project "$P"
prj src/a.js; risk medium
expect "medium class without high files -> question=none" "question=none (no protected paths held)" 1 --question --kind protected-paths o/r 7 --project "$P"

echo "== package.json version-only exemption =="
risk low
prj package.json src/a.js
printf '{"name":"x","version":"1.0.1"}' > "$FIX/pkg.head"
expect "package.json with only version changed -> not held" "question=none (no protected paths held)" 1 --question --kind protected-paths o/r 7 --project "$P"
printf '{"name":"x","version":"1.0.1","dependencies":{"a":"1"}}' > "$FIX/pkg.head"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 0 ] && [ "$OUT" = "$(ppr_question o/r 7 "$H" en package.json)" ] && pass "package.json with a dependency change -> held" || fail "pkg changed — got '$OUT' rc=$RC"
touch "$FIX/pkgfail"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "package.json check error -> exit 2" || fail "pkg error — got '$OUT' rc=$RC"
rm -f "$FIX/pkgfail"
prj src/a.js; printf '{"name":"x","version":"9"}' > "$FIX/pkg.head"
expect "package.json untouched by the PR is never consulted" "question=none (no protected paths held)" 1 --question --kind protected-paths o/r 7 --project "$P"
cp "$FIX/pkg.base" "$FIX/pkg.head"

echo "== opt-out (origin/<base>:.atelier.json only) =="
prj pnpm-lock.yaml; risk low
PQ="$(ppr_question o/r 7 "$H" en pnpm-lock.yaml)"
for v in '{"autoMerge":{"protectedPathsSelector":"all"}}' '{"autoMerge":{}}' '{"other":1}'; do
  setbase "$v"; run --question --kind protected-paths o/r 7 --project "$P"
  [ "$RC" = 0 ] && [ "$OUT" = "$PQ" ] && pass "allowed: $v" || fail "allowed $v — got '$OUT' rc=$RC"
done
setbase; run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 0 ] && [ "$OUT" = "$PQ" ] && pass "no .atelier.json on base -> all" || fail "absent file — got '$OUT' rc=$RC"
setbase '{"autoMerge":{"protectedPathsSelector":"off"}}'
expect "off -> disabled" "question=none (selector disabled: protectedPathsSelector=off)" 1 --question --kind protected-paths o/r 7 --project "$P"
for v in '{"autoMerge":{"protectedPathsSelector":"maybe"}}' '{"autoMerge":{"protectedPathsSelector":true}}' '{"autoMerge":{"protectedPathsSelector":null}}' '{"autoMerge":{"protectedPathsSelector":""}}'; do
  setbase "$v"
  expect "unknown value $v -> off" "question=none (selector disabled: protectedPathsSelector has an unknown value)" 1 --question --kind protected-paths o/r 7 --project "$P"
done
setbase '{not json'
expect "malformed base file -> off" "question=none (selector disabled: origin/main:.atelier.json unreadable)" 1 --question --kind protected-paths o/r 7 --project "$P"
setbase '{"autoMerge":"x"}'
expect "autoMerge of the wrong type -> off" "question=none (selector disabled: origin/main:.atelier.json unreadable)" 1 --question --kind protected-paths o/r 7 --project "$P"

setbase '{"autoMerge":{"protectedPathsSelector":"risk-only"}}'
expect "risk-only with a static path held -> disabled" "question=none (selector disabled: risk-only and static paths held)" 1 --question --kind protected-paths o/r 7 --project "$P"
prj src/a.js; risk high scripts/release.sh
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 0 ] && [ "$OUT" = "$(ppr_question o/r 7 "$H" en scripts/release.sh)" ] && pass "risk-only with only risk paths -> question offered" || fail "risk-only risk path — got '$OUT' rc=$RC"
prj pnpm-lock.yaml; risk high scripts/release.sh
expect "risk-only with static AND risk paths -> disabled" "question=none (selector disabled: risk-only and static paths held)" 1 --question --kind protected-paths o/r 7 --project "$P"
prj src/a.js; risk low
expect "risk-only with nothing held -> no protected paths" "question=none (no protected paths held)" 1 --question --kind protected-paths o/r 7 --project "$P"

# The PR head / working tree never decides: only the origin/<base> commit counts.
setbase '{"autoMerge":{"protectedPathsSelector":"all"}}'
printf '%s' '{"autoMerge":{"protectedPathsSelector":"off"}}' > "$P/.atelier.json"
git -C "$P" add -A; git -C "$P" -c user.name=t -c user.email=t@e -c commit.gpgsign=false commit -q -m "head only"
prj pnpm-lock.yaml; risk low
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 0 ] && [ "$OUT" = "$PQ" ] && pass "off on the PR head + all on origin/main -> allowed" || fail "head file leaked — got '$OUT' rc=$RC"
setbase '{"autoMerge":{"protectedPathsSelector":"off"}}'
git -C "$P" -c user.name=t -c user.email=t@e -c commit.gpgsign=false commit -q --allow-empty -m x
printf '%s' '{"autoMerge":{"protectedPathsSelector":"all"}}' > "$P/.atelier.json"
git -C "$P" add -A; git -C "$P" -c user.name=t -c user.email=t@e -c commit.gpgsign=false commit -q -m "head only 2"
expect "all on the PR head + off on origin/main -> disabled" "question=none (selector disabled: protectedPathsSelector=off)" 1 --question --kind protected-paths o/r 7 --project "$P"

echo "== exit 2 =="
setbase
prj pnpm-lock.yaml; risk low
git -C "$P" update-ref -d refs/remotes/origin/main
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "origin/<base> missing -> exit 2 (helper never fetches)" || fail "missing ref — got '$OUT' rc=$RC"
setbase
git -C "$P" update-ref refs/remotes/origin/develop HEAD
jq '.baseRefName="release"' "$FIX/pr.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/pr.json"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "base is read from the PR, a different origin branch does not substitute" || fail "other base — got '$OUT' rc=$RC"
prj pnpm-lock.yaml
printf '1\n' > "$FIX/risk.rc"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "classifier exit 1 -> exit 2" || fail "classifier error — got '$OUT' rc=$RC"
risk low; printf 'garbage' > "$FIX/risk.out"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "unparsable classifier output -> exit 2" || fail "garbage risk — got '$OUT' rc=$RC"
printf '%s' '{"class":"urgent","files":[]}' > "$FIX/risk.out"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "unknown risk class -> exit 2" || fail "bad class — got '$OUT' rc=$RC"
risk low
jq '.changedFiles=5' "$FIX/pr.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/pr.json"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "files list shorter than changedFiles -> exit 2" || fail "truncated files — got '$OUT' rc=$RC"
prj pnpm-lock.yaml; touch "$FIX/prfail"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "gh pr view failure -> exit 2" || fail "pr view failure — got '$OUT' rc=$RC"
rm -f "$FIX/prfail"
jq 'del(.headRefOid)' "$FIX/pr.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/pr.json"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "PR without head sha -> exit 2" || fail "no head — got '$OUT' rc=$RC"
run --question --kind bogus o/r 7 --project "$P"
[ "$RC" = 2 ] && pass "unknown kind -> exit 2" || fail "unknown kind rc=$RC"

echo "== more than 100 files (#920) =="
many() { # many <n> <path>...: PR whose file list is n filler files plus these paths (list past gh's 100-entry cap)
  local n="$1" i=1; shift
  { while [ "$i" -le "$n" ]; do printf 'src/filler%s.js\n' "$i"; i=$((i + 1)); done; printf '%s\n' "$@"; } > "$FIX/many.txt"
  # shellcheck disable=SC2046
  prj $(cat "$FIX/many.txt")
}
risk high scripts/release.sh
many 120 pnpm-lock.yaml scripts/release.sh
rm -f "$FIX/files.args"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 0 ] && [ "$OUT" = "$(ppr_question o/r 7 "$H" en pnpm-lock.yaml scripts/release.sh)" ] \
  && pass "120-file PR: held paths past entry 100 reach the question payload" || fail "120 files — got '$OUT' rc=$RC"
[ "$(cat "$FIX/files.args")" = "api --paginate repos/o/r/pulls/7/files?per_page=100 --jq .[].filename" ] \
  && pass "files come from the paginated GET endpoint, no method flag" || fail "files argv: $(cat "$FIX/files.args")"
jq '.changedFiles=123' "$FIX/pr.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/pr.json"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "122 listed of 123 changed -> exit 2" || fail "incomplete 122/123 — got '$OUT' rc=$RC"
many 120 pnpm-lock.yaml; touch "$FIX/filesfail"
run --question --kind protected-paths o/r 7 --project "$P"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "gh api files failure -> exit 2" || fail "files api failure — got '$OUT' rc=$RC"
rm -f "$FIX/filesfail"

echo "== missing library =="
mkdir -p "$TMP/iso/scripts"; cp "$HELPER" "$TMP/iso/scripts/atelier-size-waiver"
prj pnpm-lock.yaml
OUT="$(ATELIER_PLUGIN_ROOT="$TMP/nowhere" bash "$TMP/iso/scripts/atelier-size-waiver" --question --kind protected-paths o/r 7 --project "$P" 2>"$TMP/err")"; RC=$?
[ "$RC" = 2 ] && [ -z "$OUT" ] && grep -q 'library not found' "$TMP/err" && pass "missing record library -> exit 2 with a reason" || fail "missing lib — got '$OUT' rc=$RC"

echo
echo "Results: $PASS passed, $FAILN failed"
[ "$FAILN" -eq 0 ]

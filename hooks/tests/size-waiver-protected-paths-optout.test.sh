#!/usr/bin/env bash
#
# Tests for #885 (883b) — scripts/atelier-size-waiver --kind protected-paths --project, opt-out: the
# autoMerge.protectedPathsSelector (all | risk-only | off | unknown | unreadable) read from
# origin/<base>:.atelier.json only, never the PR head, applied to a record that is otherwise
# valid.
#
# Hermetic: same `gh` / `atelier-pr-risk` PATH shims and throwaway project repo as
# size-waiver-protected-paths-question.test.sh (see its header); records are written with the
# library's own ppr_write under a test config dir.
#
# Run:  hooks/tests/size-waiver-protected-paths-optout.test.sh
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
  "api --paginate") [ -f "$FIX/filesfail" ] && exit 1; jq -r '.files[]?.path' "$FIX/pr.json" ;;
  api\ repos/*/collaborators/*/permission) cat "$FIX/perm.alice" ;;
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
CONSENT="$TMP/cfg/state/consent"
KEY="$CONSENT/protected-paths-approval.key"
SID=sess-1; TS=2026-10-20T09:00:00Z; ANS="Yes, approve these protected paths"
SEL=(--kind protected-paths o/r 7 --project "$P")
clear_recs() { rm -rf "$CONSENT/protected-paths-approvals" "$CONSENT/size-waivers"; return 0; }
# rec <sha> <n> <digest>: signed record for o/r#7 at the canonical path
rec() { clear_recs; ppr_write o/r 7 "$1" "$3" "$2" "Q?" "$ANS" "$SID" "$TS"; }
# recheld <sha> <path>...: record whose digest and count describe exactly this list
recheld() { local s="$1"; shift; rec "$s" "$#" "$(ppr_digest "$@")"; }
valid_line() { # <csv> [sha]
  printf 'waiver=valid kind=protected-paths source=selector sha=%s by=%s at=%s review=selector reason=%s paths=%s' "${2:-$H}" "$SID" "$TS" "$ANS" "$1"
}
UNT() { printf 'waiver=untrusted by=selector (%s) source=selector' "$1"; }

reset
prj pnpm-lock.yaml scripts/release.sh; risk high scripts/release.sh
recheld "$H" pnpm-lock.yaml scripts/release.sh
[ -s "$KEY" ] && pass "protected-paths key created by the library writer" || fail "key missing"
V="$(valid_line pnpm-lock.yaml,scripts/release.sh)"

prj pnpm-lock.yaml scripts/release.sh
risk high scripts/release.sh
echo "== opt-out =="
recheld "$H" pnpm-lock.yaml scripts/release.sh
for v in '{"autoMerge":{"protectedPathsSelector":"all"}}' '{"autoMerge":{}}' '{"x":1}'; do
  setbase "$v"; expect "allowed: $v" "$V" 0 "${SEL[@]}"
done
setbase
expect "no .atelier.json on base -> all" "$V" 0 "${SEL[@]}"
setbase '{"autoMerge":{"protectedPathsSelector":"off"}}'
expect "off -> record never validates" "waiver=none source=selector" 1 "${SEL[@]}"
for v in '{"autoMerge":{"protectedPathsSelector":"nope"}}' '{"autoMerge":{"protectedPathsSelector":false}}' '{broken'; do
  setbase "$v"; expect "unknown/unreadable $v -> treated as off" "waiver=none source=selector" 1 "${SEL[@]}"
done
setbase '{"autoMerge":{"protectedPathsSelector":"risk-only"}}'
expect "risk-only with a static path held -> no valid record" "waiver=none source=selector" 1 "${SEL[@]}"
prj src/a.js; risk high scripts/release.sh
recheld "$H" scripts/release.sh
expect "risk-only with only a risk path -> valid" "$(valid_line scripts/release.sh)" 0 "${SEL[@]}"
setbase '{"autoMerge":{"protectedPathsSelector":"all"}}'
printf '%s' '{"autoMerge":{"protectedPathsSelector":"off"}}' > "$P/.atelier.json"
git -C "$P" add -A; git -C "$P" -c user.name=t -c user.email=t@e -c commit.gpgsign=false commit -q -m "head only"
expect "off only on the PR head, all on origin/main -> valid" "$(valid_line scripts/release.sh)" 0 "${SEL[@]}"
setbase
prj pnpm-lock.yaml scripts/release.sh; risk high scripts/release.sh


echo
echo "Results: $PASS passed, $FAILN failed"
[ "$FAILN" -eq 0 ]

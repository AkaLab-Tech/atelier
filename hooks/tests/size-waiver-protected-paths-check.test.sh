#!/usr/bin/env bash
#
# Tests for #885 (883b) — scripts/atelier-size-waiver --kind protected-paths --project: the
# selector check that validates the record hooks/lib/protected-paths-record.sh wrote after the
# operator answered the protected-paths question: valid, stale (push or changed held list),
# the opt-out values, and exit 2 on a missing ref / classifier error. The fail-closed shapes
# live in size-waiver-protected-paths-failclosed.test.sh.
#
# Hermetic: same `gh` / `atelier-pr-risk` PATH shims and throwaway project repo as
# size-waiver-protected-paths-question.test.sh (see its header); records are written with the
# library's own ppr_write under a test config dir.
#
# Run:  hooks/tests/size-waiver-protected-paths-check.test.sh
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
OLD="2222222222222222222222222222222222222222"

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
REC="$(ppr_record_path o/r 7)"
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

echo "== valid =="
expect "matching sha and held list -> valid via selector" "$V" 0 "${SEL[@]}"
expect "--project in any position" "$V" 0 --project "$P" --kind protected-paths o/r 7
expect "no --project -> record ignored, review line" "waiver=none source=review" 1 --kind protected-paths o/r 7
[ -z "$(find "$KEY" -newer "$REC" 2>/dev/null)" ] && pass "key not rewritten by the check" || fail "key rewritten"

echo "== no record / stale =="
clear_recs
expect "no record -> review line (none)" "waiver=none source=review" 1 "${SEL[@]}"
recheld "$OLD" pnpm-lock.yaml scripts/release.sh
expect "record on an older head (a later commit) -> stale" "waiver=stale sha=$OLD source=selector" 1 "${SEL[@]}"

recheld "$H" pnpm-lock.yaml scripts/release.sh
prj pnpm-lock.yaml scripts/release.sh yarn.lock
expect "a new held path appeared -> stale" "waiver=stale sha=$H source=selector" 1 "${SEL[@]}"
prj pnpm-lock.yaml scripts/release.sh
risk high scripts/release.sh scripts/other.sh
expect "a new risk-high path appeared -> stale" "waiver=stale sha=$H source=selector" 1 "${SEL[@]}"
risk high scripts/release.sh
prj pnpm-lock.yaml
risk low
expect "a held path disappeared -> stale" "waiver=stale sha=$H source=selector" 1 "${SEL[@]}"
prj pnpm-lock.yaml yarn.lock; risk high scripts/release.sh
expect "same count, different path -> stale" "waiver=stale sha=$H source=selector" 1 "${SEL[@]}"
prj pnpm-lock.yaml scripts/release.sh; risk high scripts/release.sh
rec "$H" 3 "$(ppr_digest pnpm-lock.yaml scripts/release.sh)"
expect "right digest but signed count differs from the live count -> stale" "waiver=stale sha=$H source=selector" 1 "${SEL[@]}"
recheld "$H" pnpm-lock.yaml scripts/release.sh
prj pnpm-lock.yaml scripts/release.sh; risk high scripts/release.sh
expect "restored list validates again" "$V" 0 "${SEL[@]}"

echo "== held list empty now =="
prj src/a.js; risk low
expect "nothing held any more -> none via selector" "waiver=none source=selector" 1 "${SEL[@]}"
prj pnpm-lock.yaml scripts/release.sh; risk high scripts/release.sh

echo "== package.json exemption feeds the digest =="
prj package.json; risk low
printf '{"name":"x","version":"2.0.0"}' > "$FIX/pkg.head"
recheld "$H" package.json
expect "version-only package.json is not held -> record over it is none" "waiver=none source=selector" 1 "${SEL[@]}"
printf '{"name":"x","version":"2.0.0","scripts":{"a":"b"}}' > "$FIX/pkg.head"
expect "changed package.json is held -> valid" "$(valid_line package.json)" 0 "${SEL[@]}"
cp "$FIX/pkg.base" "$FIX/pkg.head"
prj pnpm-lock.yaml scripts/release.sh; risk high scripts/release.sh

echo "== exit 2 =="
clear_recs; recheld "$H" pnpm-lock.yaml scripts/release.sh
git -C "$P" update-ref -d refs/remotes/origin/main
run "${SEL[@]}"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "origin/<base> missing -> exit 2" || fail "missing ref — got '$OUT' rc=$RC"
setbase
printf '1\n' > "$FIX/risk.rc"
run "${SEL[@]}"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "classifier error -> exit 2, never a pass" || fail "classifier error — got '$OUT' rc=$RC"
echo 0 > "$FIX/risk.rc"
jq '.changedFiles=9' "$FIX/pr.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/pr.json"
run "${SEL[@]}"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "incomplete file list -> exit 2" || fail "incomplete files — got '$OUT' rc=$RC"
prj pnpm-lock.yaml scripts/release.sh
expect "back to normal" "$V" 0 "${SEL[@]}"

echo "== more than 100 files (#920) =="
many() { # many <n> <path>...: PR whose file list is n filler files plus these paths (list past gh's 100-entry cap)
  local n="$1" i=1; shift
  { while [ "$i" -le "$n" ]; do printf 'src/filler%s.js\n' "$i"; i=$((i + 1)); done; printf '%s\n' "$@"; } > "$FIX/many.txt"
  # shellcheck disable=SC2046
  prj $(cat "$FIX/many.txt")
}
many 120 pnpm-lock.yaml scripts/release.sh
rm -f "$FIX/files.args"
expect "120-file PR (held paths past entry 100) -> valid via selector" "$V" 0 "${SEL[@]}"
[ "$(cat "$FIX/files.args")" = "api --paginate repos/o/r/pulls/7/files?per_page=100 --jq .[].filename" ] \
  && pass "files come from the paginated GET endpoint, no method flag" || fail "files argv: $(cat "$FIX/files.args")"
jq '.changedFiles=123' "$FIX/pr.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/pr.json"
run "${SEL[@]}"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "122 listed of 123 changed -> exit 2" || fail "incomplete 122/123 — got '$OUT' rc=$RC"
many 120 pnpm-lock.yaml scripts/release.sh; touch "$FIX/filesfail"
run "${SEL[@]}"
[ "$RC" = 2 ] && [ -z "$OUT" ] && pass "gh api files failure -> exit 2" || fail "files api failure — got '$OUT' rc=$RC"
rm -f "$FIX/filesfail"
prj pnpm-lock.yaml scripts/release.sh

echo "== missing library =="
mkdir -p "$TMP/iso/scripts"; cp "$HELPER" "$TMP/iso/scripts/atelier-size-waiver"
OUT="$(ATELIER_PLUGIN_ROOT="$TMP/nowhere" bash "$TMP/iso/scripts/atelier-size-waiver" "${SEL[@]}" 2>"$TMP/err")"; RC=$?
[ "$RC" = 2 ] && [ -z "$OUT" ] && grep -q 'library not found' "$TMP/err" && pass "missing library -> selector path exit 2" || fail "missing lib — got '$OUT' rc=$RC"
OUT="$(ATELIER_PLUGIN_ROOT="$TMP/nowhere" bash "$TMP/iso/scripts/atelier-size-waiver" --kind protected-paths o/r 7 2>/dev/null)"; RC=$?
[ "$RC" = 1 ] && [ "$OUT" = "waiver=none source=review" ] && pass "missing library without --project: review path unaffected" || fail "no project — got '$OUT' rc=$RC"

echo
echo "Results: $PASS passed, $FAILN failed"
[ "$FAILN" -eq 0 ]

#!/usr/bin/env bash
#
# Tests for #885 (883b) — scripts/atelier-size-waiver --kind protected-paths --project, the
# fail-closed side of the selector check: the review form is evaluated first and unchanged,
# every untrusted shape (symlink, malformed, missing key, MAC mismatch, repo/PR mismatch) and
# the separation between size-waiver and protected-paths records.
#
# Hermetic: same `gh` / `atelier-pr-risk` PATH shims and throwaway project repo as
# size-waiver-protected-paths-question.test.sh (see its header); records are written with the
# library's own ppr_write under a test config dir.
#
# Run:  hooks/tests/size-waiver-protected-paths-failclosed.test.sh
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

echo "== review form first and unchanged =="
prj pnpm-lock.yaml scripts/release.sh
jq --arg h "$H" '.reviews=[{author:{login:"alice"},state:"COMMENTED",commit:{oid:$h},submittedAt:"2026-10-14T10:00:00Z",body:"approve protected paths: release reviewed",url:"https://x/r/1"}]' "$FIX/pr.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/pr.json"
printf '%s\n' '{"role_name":"admin","permission":"admin"}' > "$FIX/perm.alice"
expect "valid review wins over a valid record (source=review)" \
  "waiver=valid kind=protected-paths source=review sha=$H by=alice at=2026-10-14T10:00:00Z review=https://x/r/1 reason=release reviewed" 0 "${SEL[@]}"
# untrusted review (PR author) falls through to the record
jq '.author.login="alice"' "$FIX/pr.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/pr.json"
expect "untrusted review + valid record -> valid via selector" "$V" 0 "${SEL[@]}"
clear_recs
expect "untrusted review + no record -> the review line is reported" "waiver=untrusted by=alice (PR author) source=review" 1 "${SEL[@]}"
prj pnpm-lock.yaml scripts/release.sh   # reviews back to []

echo "== untrusted (fail closed) =="
recheld "$H" pnpm-lock.yaml scripts/release.sh
jq '.hmac="0000000000000000000000000000000000000000000000000000000000000000"' "$REC" > "$REC.t" && mv "$REC.t" "$REC"
expect "bad MAC" "$(UNT 'MAC does not verify')" 1 "${SEL[@]}"
recheld "$H" pnpm-lock.yaml scripts/release.sh
jq '.paths_digest="000000000000"' "$REC" > "$REC.t" && mv "$REC.t" "$REC"
expect "tampered digest (MAC no longer matches)" "$(UNT 'MAC does not verify')" 1 "${SEL[@]}"
recheld "$H" pnpm-lock.yaml scripts/release.sh
jq --arg o "$OLD" '.head_sha=$o' "$REC" > "$REC.t" && mv "$REC.t" "$REC"
expect "tampered head sha (MAC no longer matches)" "$(UNT 'MAC does not verify')" 1 "${SEL[@]}"
recheld "$H" pnpm-lock.yaml scripts/release.sh
jq 'del(.hmac)' "$REC" > "$REC.t" && mv "$REC.t" "$REC"
expect "no MAC" "$(UNT 'record has no MAC')" 1 "${SEL[@]}"
recheld "$H" pnpm-lock.yaml scripts/release.sh
mv "$KEY" "$KEY.bak"
expect "missing key" "$(UNT 'signing key missing')" 1 "${SEL[@]}"
[ ! -e "$KEY" ] && pass "helper never creates the key" || fail "helper created the key"
: > "$KEY"
expect "empty key file" "$(UNT 'signing key missing')" 1 "${SEL[@]}"
rm -f "$KEY"; mv "$KEY.bak" "$KEY"
recheld "$H" pnpm-lock.yaml scripts/release.sh
printf 'not json' > "$REC"
expect "malformed JSON" "$(UNT 'malformed record')" 1 "${SEL[@]}"
: > "$REC"
expect "empty record file" "$(UNT 'malformed record')" 1 "${SEL[@]}"
rm -f "$REC"
mkdir -p "$TMP/elsewhere"
recheld "$H" pnpm-lock.yaml scripts/release.sh; cp "$REC" "$TMP/elsewhere/real.json"; rm -f "$REC"
ln -s "$TMP/elsewhere/real.json" "$REC"
expect "symlink to a valid record at the canonical path" "$(UNT 'record is not a regular file')" 1 "${SEL[@]}"
rm -f "$REC"; mkdir "$REC"
expect "directory at the canonical path" "$(UNT 'record is not a regular file')" 1 "${SEL[@]}"
rmdir "$REC"; ln -s "$TMP/nowhere.json" "$REC"
expect "dangling symlink at the canonical path" "$(UNT 'record is not a regular file')" 1 "${SEL[@]}"
rm -f "$REC"
# non-canonical copy is never read
recheld "$H" pnpm-lock.yaml scripts/release.sh; cp "$REC" "$P/o__r__7.json"; rm -f "$REC"
expect "valid record only at a non-canonical path -> none" "waiver=none source=review" 1 "${SEL[@]}"
rm -f "$P/o__r__7.json"
# records for another PR / repo copied onto this PR's canonical path
clear_recs; ppr_write o/r 8 "$H" "$(ppr_digest pnpm-lock.yaml scripts/release.sh)" 2 "Q?" "$ANS" "$SID" "$TS"
mkdir -p "${REC%/*}"; cp "$(ppr_record_path o/r 8)" "$REC"
expect "record of another PR -> repo/PR mismatch" "$(UNT 'record repo/PR mismatch')" 1 "${SEL[@]}"
clear_recs; ppr_write other/r 7 "$H" "$(ppr_digest pnpm-lock.yaml scripts/release.sh)" 2 "Q?" "$ANS" "$SID" "$TS"
mkdir -p "${REC%/*}"; cp "$(ppr_record_path other/r 7)" "$REC"
expect "record of another repo -> repo/PR mismatch" "$(UNT 'record repo/PR mismatch')" 1 "${SEL[@]}"
rec "$H" 2 ""
expect "signed record with an empty digest -> fields invalid" "$(UNT 'record fields invalid')" 1 "${SEL[@]}"
clear_recs
# a decisions.jsonl entry alone grants nothing
printf '%s\n' '{"repo":"o/r","pr":7,"head_sha":"'"$H"'","answer":"'"$ANS"'","kind":"protected-paths"}' > "$CONSENT/decisions.jsonl"
expect "decisions.jsonl entry only -> none" "waiver=none source=review" 1 "${SEL[@]}"
rm -f "$CONSENT/decisions.jsonl"

echo "== size and protected-paths records never cross =="
source "$ROOT/hooks/lib/size-waiver-record.sh"
clear_recs; swr_write o/r 7 "$H" 300 12 "Q?" "Yes, waive the size limit" "$SID" "$TS"
mkdir -p "${REC%/*}"; cp "$(swr_record_path o/r 7)" "$REC"
expect "size record copied onto the protected-paths path -> MAC does not verify" "$(UNT 'MAC does not verify')" 1 "${SEL[@]}"
clear_recs; swr_write o/r 7 "$H" 300 12 "Q?" "Yes, waive the size limit" "$SID" "$TS"
expect "size record alone never validates protected-paths" "waiver=none source=review" 1 "${SEL[@]}"
recheld "$H" pnpm-lock.yaml scripts/release.sh
mkdir -p "$CONSENT/size-waivers"; cp "$REC" "$(swr_record_path o/r 7)"
cat > "$TMP/bin/atelier-pr-size-check" << 'SHIMEOF'
#!/usr/bin/env bash
printf 'Counted:     300 line(s) across 12 file(s)\n'; exit 1
SHIMEOF
chmod +x "$TMP/bin/atelier-pr-size-check"
expect "protected-paths record copied onto the size path -> size selector rejects it" \
  "waiver=untrusted by=selector (MAC does not verify) source=selector" 1 o/r 7 --project "$P"
expect "size kind default (no --kind) never reads the protected-paths record" \
  "waiver=untrusted by=selector (MAC does not verify) source=selector" 1 o/r 7 --project "$P"

echo
echo "Results: $PASS passed, $FAILN failed"
[ "$FAILN" -eq 0 ]

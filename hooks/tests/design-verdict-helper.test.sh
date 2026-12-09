#!/usr/bin/env bash
#
# Tests for #847a — `atelier-review-verdict --design` (design verdict contract).
# Hermetic: `gh` is a PATH shim serving fixtures from $FIX. No network.
#
# Run:  hooks/tests/design-verdict-helper.test.sh
# Exit: 0 = all passed, 1 = at least one failed.

set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HELPER="$ROOT/scripts/atelier-review-verdict"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FIX="$TMP/fix"; mkdir -p "$TMP/bin" "$FIX"

PASS=0; FAILN=0
pass() { PASS=$((PASS+1)); echo "  PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "  FAIL: $1"; }

cat > "$TMP/bin/gh" << 'SHIMEOF'
#!/usr/bin/env bash
case "$1 $2" in
  "api user") case "${GH_CONFIG_DIR:-}" in */gh/reviewer) cat "$FIX/login" ;; *) exit 1 ;; esac ;;
  "pr view") cat "$FIX/pr.json" ;;
  *) echo "gh-stub: unexpected: $*" >&2; exit 1 ;;
esac
SHIMEOF
chmod +x "$TMP/bin/gh"
export FIX PATH="$TMP/bin:$PATH" ATELIER_CONFIG_DIR="$TMP/cfg"
printf 'reviewer-bot\n' > "$FIX/login"

OLD="1111111111111111111111111111111111111111"
NEW="3333333333333333333333333333333333333333"
DMARK='<!-- atelier-design-verdict/v1 -->'
CMARK='<!-- atelier-reviewer-verdict/v1 -->'

# review <marker> <login> <state> <commit> <submittedAt> <decision> <head>
review() {
  local body="$1
\`\`\`
Decision: $6
Head: $7
Auto-merge: no — blockers
\`\`\`"
  jq -n --arg l "$2" --arg s "$3" --arg c "$4" --arg t "$5" --arg b "$body" \
    '{author:{login:$l},state:$s,commit:{oid:$c},submittedAt:$t,body:$b}'
}
setup() { # <headRefOid> <reviewDecision|""> <reviews-json-array> [prAuthor]
  jq -n --arg h "$1" --arg d "$2" --argjson r "$3" --arg a "${4:-author}" \
    '{author:{login:$a},headRefOid:$h,reviewDecision:(if $d=="" then null else $d end),reviews:$r}' > "$FIX/pr.json"
}
expect() { # label want-out want-rc [flag]
  local out rc
  out="$(bash "$HELPER" o/r 7 ${4:+"$4"} 2>/dev/null)"; rc=$?
  if [ "$out" = "$2" ] && [ "$rc" = "$3" ]; then pass "$1"; else fail "$1 — got '$out' rc=$rc, want '$2' rc=$3"; fi
}
dexpect() { expect "$1" "$2" "$3" --design; }

D_APP_NEW="$(review "$DMARK" reviewer-bot COMMENTED $NEW 2026-10-14T12:00:00Z approve $NEW)"
D_RC_NEW="$(review "$DMARK" reviewer-bot COMMENTED $NEW 2026-10-14T13:00:00Z request-changes $NEW)"
D_APP_OLD="$(review "$DMARK" reviewer-bot COMMENTED $OLD 2026-10-14T10:00:00Z approve $OLD)"
C_APP_NEW="$(review "$CMARK" reviewer-bot COMMENTED $NEW 2026-10-14T14:00:00Z approve $NEW)"

echo "== design verdict =="
setup $NEW "" "[$D_APP_NEW]";                     dexpect "1. design approve on head -> approve (0)" "verdict=approve sha=$NEW" 0
setup $NEW "" "[$D_RC_NEW]";                      dexpect "2. design request-changes -> request-changes (1)" "verdict=request-changes" 1
setup $NEW "" "[$D_APP_OLD]";                     dexpect "3. design verdict for older head -> stale (1)" "verdict=stale sha=$OLD" 1
setup $NEW "" "[]";                               dexpect "4. no reviews -> none (1)" "verdict=none" 1
setup $NEW "" "[$D_APP_NEW,$D_RC_NEW]";           dexpect "5. newer request-changes supersedes approve" "verdict=request-changes" 1
setup $NEW "" "[$D_RC_NEW,$D_APP_NEW]";           dexpect "5b. order in array does not matter" "verdict=request-changes" 1
setup $NEW "" "[$D_APP_OLD,$D_APP_NEW]";          dexpect "6. newer on-head approve supersedes older stale" "verdict=approve sha=$NEW" 0

echo "== validity =="
setup $NEW "" "[$(review "$DMARK" other-user COMMENTED $NEW 2026-10-14T12:00:00Z approve $NEW)]"
dexpect "7. non-reviewer author -> none" "verdict=none" 1
setup $NEW "" "[$D_APP_NEW]" reviewer-bot
dexpect "8. reviewer is the PR author -> none" "verdict=none" 1
setup $NEW "" "[$(review "$DMARK" reviewer-bot APPROVED $NEW 2026-10-14T12:00:00Z approve $NEW)]"
dexpect "9. APPROVED state (not COMMENTED) -> none" "verdict=none" 1
setup $NEW "" "[$(review "$DMARK" reviewer-bot COMMENTED $NEW 2026-10-14T12:00:00Z approve $OLD)]"
dexpect "10. Head != commit.oid -> none" "verdict=none" 1
setup $NEW "" "[$(review "$DMARK" reviewer-bot COMMENTED $NEW 2026-10-14T12:00:00Z maybe $NEW)]"
dexpect "11. unknown decision -> none" "verdict=none" 1

echo "== isolation from correctness verdicts =="
setup $NEW "" "[$C_APP_NEW]";                     dexpect "12. --design ignores correctness v1 review -> none" "verdict=none" 1
setup $NEW "APPROVED" "[$C_APP_NEW]";             dexpect "12b. --design ignores reviewDecision APPROVED -> none" "verdict=none" 1
setup $NEW "" "[$C_APP_NEW,$D_RC_NEW]"
dexpect "13. --design picks the design review among both" "verdict=request-changes" 1
expect  "14. plain mode ignores the later design review" "verdict=approve sha=$NEW" 0
setup $NEW "" "[$D_APP_NEW]";                     expect "15. plain mode with only a design review -> none" "verdict=none" 1

echo "== template =="
TPL="$ROOT/templates/atelier.template.json"
if jq -e . "$TPL" >/dev/null 2>&1; then pass "16. template is valid JSON"; else fail "16. template is valid JSON"; fi
got="$(jq -r '.autoMerge.designReview' "$TPL" 2>/dev/null)"
if [ "$got" = "off" ]; then pass "17. template ships autoMerge.designReview = off"; else fail "17. template designReview — got '$got', want 'off'"; fi

echo
echo "passed=$PASS failed=$FAILN"
[ "$FAILN" -eq 0 ]

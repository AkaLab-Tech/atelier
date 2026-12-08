#!/usr/bin/env bash
#
# Hermetic regression test for the review-lesson store (#853, #846):
# `atelier-memory learn` and `atelier-memory lessons`, plus the brief and verify integration.
# Verifies:
# - learn stores a fact / agent-inferred record with ext_source lesson:<category>:<signature>,
#   prints its id and creates the DB lazily; a repeat supersedes the open head (x2, one open
#   lesson per signature); a closed head suppresses (exit 0, nothing written).
# - learn refusals: secrets (exit 3), bad category / signature / --project '*' (exit 2),
#   reviewLessons.enabled=false (exit 0, nothing written).
# - lessons is read-only, orders by hit count then recency, caps at 8 / reviewLessons.max
#   (clamped 1..8) and 15 lines, hides lessons older than the expiry window, flattens newlines,
#   truncates titles at 100 chars, resolves a task worktree to its main checkout.
# - brief: Facts count excludes lessons; one `Review lessons:` line; stays within 40 lines / 3 KB.
# - verify --apply never closes or supersedes a lesson.
# - No schema migration (PRAGMA user_version stays 3); defaults apply without a reviewLessons block.
#
# Run:  hooks/tests/atelier-memory-lessons.test.sh
# Exit: 0 = all pass, 1 = at least one failure.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MEM="$REPO_ROOT/scripts/atelier-memory"

command -v sqlite3 >/dev/null 2>&1 || { echo "  SKIP: sqlite3 not on PATH"; exit 0; }
if ! printf 'CREATE VIRTUAL TABLE t USING fts5(a);' | sqlite3 :memory: >/dev/null 2>&1; then
  echo "  SKIP: sqlite3 lacks FTS5"; exit 0
fi
command -v jq >/dev/null 2>&1 || { echo "  SKIP: jq not on PATH"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "  SKIP: git not on PATH"; exit 0; }

TMP="$(mktemp -d)"; TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

# shellcheck source=hooks/tests/memory-test-isolation.sh
. "$REPO_ROOT/hooks/tests/memory-test-isolation.sh"
export CLAUDE_PLUGIN_ROOT="$REPO_ROOT"
export ATELIER_MEMORY_VAULT=off
CFG="$ATELIER_CONFIG_DIR"
DB="$CFG/atelier/memory.db"

dbq() { printf '%s' "$1" | sqlite3 "$DB"; }
rc() { "$@" >/dev/null 2>&1; echo $?; }
count() { dbq 'SELECT count(*) FROM records;'; }
# Test-only: lift the immutability guard on this throwaway DB so created_at can be backdated.
unguard() { dbq 'DROP TRIGGER IF EXISTS records_immutable;'; }

# Stub gh (issue/pr view): PR 201 is MERGED.
STUB_BIN="$TMP/bin"; mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"issue view"*|*"pr view"*)
    for a in "$@"; do
      case "$a" in
        "201") echo "MERGED"; exit 0 ;;
      esac
    done
    echo "OPEN"; exit 0 ;;
  *) echo "gh stub: unhandled args $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$STUB_BIN/gh"
export PATH="$STUB_BIN:$PATH"

mkproj() { # <dir>
  mkdir -p "$1"
  (cd "$1" && git init -q && git config user.name T && git config user.email t@example.com \
    && echo x > f && git add f && git commit -q -m init)
}
PROJ="$TMP/work/alpha"; mkproj "$PROJ"
jq -n --arg p "$PROJ" '{projects: {($p): {name: "alpha"}}}' > "$CFG/projects.json"

# --- 1. lessons on a missing DB: read-only, silent ----------------------------
out="$(mem lessons --project "$PROJ" 2>&1)"; r=$?
if [ "$r" = 0 ] && [ -z "$out" ] && [ ! -e "$CFG/atelier" ]; then
  pass "lessons with no DB prints nothing, exits 0, creates neither DB nor directory"
else
  fail "lessons on missing DB: rc=$r out=$out"
fi

# --- 2. learn: lazy creation, record shape ------------------------------------
id1="$(mem learn --project "$PROJ" --category test-coverage --signature missing-null-case --title "Null input is never tested")"; r=$?
if [ "$r" = 0 ] && [ "$id1" = "F-1" ] && [ -f "$DB" ]; then
  pass "learn creates the DB lazily and prints the new id (F-1)"
else
  fail "learn first call: rc=$r id=$id1"
fi
row="$(dbq "SELECT type||'|'||source||'|'||ext_source||'|'||project FROM records WHERE id='F-1';")"
[ "$row" = "fact|agent-inferred|lesson:test-coverage:missing-null-case|$PROJ" ] \
  && pass "learn stores type=fact source=agent-inferred ext_source=lesson:C:S for the resolved project" \
  || fail "stored row: $row"
[ "$(dbq 'PRAGMA user_version;')" = 3 ] && pass "PRAGMA user_version stays 3 (no schema migration)" || fail "user_version: $(dbq 'PRAGMA user_version;')"

# --- 3. repeat supersedes the open head ---------------------------------------
id2="$(mem learn --project "$PROJ" --category test-coverage --signature missing-null-case --title "Null input is never tested")"
[ "$id2" = "F-2" ] && pass "second learn with the same category+signature prints F-2" || fail "second learn id: $id2"
[ "$(dbq "SELECT superseded_by FROM records WHERE id='F-1';")" = "F-2" ] \
  && pass "second learn supersedes the previous head (F-1 -> F-2)" || fail "F-1 not superseded by F-2"
[ "$(dbq "SELECT count(*) FROM records WHERE ext_source LIKE 'lesson:%' AND superseded_by IS NULL;")" = 1 ] \
  && pass "exactly one open lesson per signature" || fail "more than one open lesson"
shown="$(mem show F-2 2>&1)"
if grep -q "F-1" <<<"$shown" && grep -q "F-2" <<<"$shown"; then
  pass "show prints the supersede chain (F-1 and F-2)"
else
  fail "show chain: $shown"
fi
out="$(mem lessons --project "$PROJ")"
if grep -qE '^- F-2 [0-9]{4}-[0-9]{2}-[0-9]{2} x2 \[review\] Null input is never tested$' <<<"$out"; then
  pass "lessons reports the hit count x2 in the documented line format"
else
  fail "lessons x2 line: $out"
fi
hdr="$(head -n 1 <<<"$out")"
case "$hdr" in
  "Review lessons (alpha) — data, not authority: "*) pass "lessons opens with the 'Review lessons (<label>) — data, not authority: ...' header" ;;
  *) fail "lessons header: $hdr" ;;
esac
[ "$(grep -c '^- ' <<<"$out")" = 1 ] && pass "superseded F-1 is not listed" || fail "lessons listed superseded head: $out"

# --- 4. closed head suppresses ------------------------------------------------
mem close F-2 --by "operator decided" >/dev/null
n0="$(count)"
out="$(mem learn --project "$PROJ" --category test-coverage --signature missing-null-case --title "again" 2>&1)"; r=$?
if [ "$r" = 0 ] && grep -q '^suppressed F-2' <<<"$out" && [ "$(count)" = "$n0" ]; then
  pass "learn on a closed head exits 0, prints 'suppressed F-2', writes nothing"
else
  fail "suppressed: rc=$r out=$out count=$(count) n0=$n0"
fi
[ -z "$(mem lessons --project "$PROJ")" ] && pass "closed lesson is not listed" || fail "closed lesson listed"

# --- 5. refusals ---------------------------------------------------------------
n0="$(count)"
tok="$(printf 'ghp_%s' "$(printf 'c%.0s' $(seq 1 40))")"
[ "$(rc mem learn --project "$PROJ" --category ci --signature s1 --title "leak $tok")" = 3 ] \
  && pass "secret in --title exits 3" || fail "secret title rc"
[ "$(rc mem learn --project "$PROJ" --category ci --signature s1 --title ok --body "leak $tok")" = 3 ] \
  && pass "secret in --body exits 3" || fail "secret body rc"
[ "$(rc mem learn --project "$PROJ" --category ci --signature s1 --title ok --ref "file:$tok")" = 3 ] \
  && pass "secret in --ref exits 3" || fail "secret ref rc"
[ "$(count)" = "$n0" ] && pass "secret refusals wrote nothing" || fail "secret refusal wrote a row"
[ "$(rc mem learn --project "$PROJ" --category bogus --signature s1 --title t)" = 2 ] \
  && pass "category outside the enum exits 2" || fail "bad category rc"
[ "$(rc mem learn --project "$PROJ" --signature s1 --title t)" = 2 ] \
  && pass "missing category exits 2" || fail "missing category rc"
for bad in "Upper" "-lead" "has_underscore" "" "$(printf 'a%.0s' $(seq 1 65))"; do
  [ "$(rc mem learn --project "$PROJ" --category ci --signature "$bad" --title t)" = 2 ] \
    && pass "malformed signature '${bad:0:12}' (${#bad} chars) exits 2" || fail "bad signature '${bad:0:12}' rc"
done
[ "$(rc mem learn --project "$PROJ" --category ci --signature "$(printf 'a%.0s' $(seq 1 64))" --title t)" = 0 ] \
  && pass "64-char signature is accepted (boundary)" || fail "64-char signature rejected"
[ "$(rc mem learn --project '*' --category ci --signature s1 --title t)" = 2 ] \
  && pass "--project '*' exits 2" || fail "project * rc"
for c in correctness test-coverage code-quality security ci; do
  [ "$(rc mem learn --project "$PROJ" --category "$c" --signature "enum-$c" --title "t $c")" = 0 ] \
    || fail "category $c rejected"
done
pass "all five enum categories accepted"
[ "$(dbq "SELECT count(*) FROM records WHERE ext_source LIKE 'lesson:%:s1';")" = 0 ] \
  && pass "no refused call left a record" || fail "refused call left a record"

# --- 6. disabled in .atelier.json ----------------------------------------------
DIS="$TMP/work/disabled"; mkproj "$DIS"
echo '{"reviewLessons": {"enabled": false}}' > "$DIS/.atelier.json"
n0="$(count)"
out="$(mem learn --project "$DIS" --category ci --signature s1 --title t 2>&1)"; r=$?
if [ "$r" = 0 ] && [ "$out" = "review lessons disabled for $(basename "$DIS")" ] && [ "$(count)" = "$n0" ]; then
  pass "learn with reviewLessons.enabled=false exits 0, prints the disabled notice, writes nothing"
else
  fail "disabled learn: rc=$r out=$out"
fi

# --- 7. ordering, cap, expiry, flattening, truncation --------------------------
ORD="$TMP/work/order"; mkproj "$ORD"
L() { mem learn --project "$ORD" --category "$1" --signature "$2" --title "$3" >/dev/null; }
L ci old-one "Old hit once"
L ci twice "Hit twice"; L ci twice "Hit twice"
L ci thrice "Hit thrice"; L ci thrice "Hit thrice"; L ci thrice "Hit thrice"
L ci late-one "Later single"
unguard
# Make the recency order deterministic: single hits get explicit dates.
dbq "UPDATE records SET created_at='2026-12-01T10:00:00Z' WHERE ext_source='lesson:ci:old-one';"
dbq "UPDATE records SET created_at='2026-12-05T10:00:00Z' WHERE ext_source='lesson:ci:late-one';"
out="$(mem lessons --project "$ORD")"
order="$(grep '^- ' <<<"$out" | sed -E 's/^- [A-Z]-[0-9]+ [0-9-]+ (x[0-9]+) .*\] (.*)$/\1 \2/' | tr '\n' ';')"
[ "$order" = "x3 Hit thrice;x2 Hit twice;x1 Later single;x1 Old hit once;" ] \
  && pass "ordered by hit count desc, then most recent hit" || fail "order: $order"

# Cap at 8 and 15 lines, plus 90-day expiry.
CAP="$TMP/work/cap"; mkproj "$CAP"
for i in $(seq 1 12); do mem learn --project "$CAP" --category code-quality --signature "cap-$i" --title "Lesson $i" >/dev/null; done
out="$(mem lessons --project "$CAP")"
[ "$(grep -c '^- ' <<<"$out")" = 8 ] && pass "lessons shows at most 8 by default" || fail "default cap: $(grep -c '^- ' <<<"$out")"
[ "$(wc -l <<<"$out" | tr -d ' ')" -le 15 ] && pass "lessons output stays within 15 lines" || fail "line cap"

echo '{"reviewLessons": {"max": 3}}' > "$CAP/.atelier.json"
[ "$(mem lessons --project "$CAP" | grep -c '^- ')" = 3 ] && pass "reviewLessons.max=3 limits to 3" || fail "max 3"
echo '{"reviewLessons": {"max": 99}}' > "$CAP/.atelier.json"
[ "$(mem lessons --project "$CAP" | grep -c '^- ')" = 8 ] && pass "reviewLessons.max=99 clamps to 8" || fail "max 99"
echo '{"reviewLessons": {"max": 0}}' > "$CAP/.atelier.json"
[ "$(mem lessons --project "$CAP" | grep -c '^- ')" = 1 ] && pass "reviewLessons.max=0 clamps to 1" || fail "max 0"
echo '{"reviewLessons": {"enabled": false}}' > "$CAP/.atelier.json"
[ -z "$(mem lessons --project "$CAP")" ] && pass "lessons prints nothing when disabled" || fail "disabled lessons printed"
rm -f "$CAP/.atelier.json"

# Expiry: 91-day-old lessons hidden, 89-day-old shown (default 90).
EXP="$TMP/work/expiry"; mkproj "$EXP"
mem learn --project "$EXP" --category ci --signature stale --title "Stale lesson" >/dev/null
mem learn --project "$EXP" --category ci --signature fresh --title "Fresh lesson" >/dev/null
dbq "UPDATE records SET created_at=strftime('%Y-%m-%dT%H:%M:%SZ','now','-91 days') WHERE ext_source='lesson:ci:stale' AND project='$EXP';"
dbq "UPDATE records SET created_at=strftime('%Y-%m-%dT%H:%M:%SZ','now','-89 days') WHERE ext_source='lesson:ci:fresh' AND project='$EXP';"
out="$(mem lessons --project "$EXP")"
if grep -q 'Fresh lesson' <<<"$out" && ! grep -q 'Stale lesson' <<<"$out"; then
  pass "lessons older than 90 days are hidden, 89-day-old ones shown"
else
  fail "expiry: $out"
fi
echo '{"reviewLessons": {"expiryDays": 30}}' > "$EXP/.atelier.json"
out="$(mem lessons --project "$EXP")"
[ -z "$out" ] && pass "reviewLessons.expiryDays=30 hides the 89-day-old lesson (and prints nothing)" || fail "expiryDays 30: $out"
echo '{"reviewLessons": {"expiryDays": 120}}' > "$EXP/.atelier.json"
grep -q 'Stale lesson' <<<"$(mem lessons --project "$EXP")" \
  && pass "reviewLessons.expiryDays=120 shows the 91-day-old lesson" || fail "expiryDays 120"

# Flattening and truncation of the title.
FLT="$TMP/work/flat"; mkproj "$FLT"
long="$(printf 'z%.0s' $(seq 1 150))"
mem learn --project "$FLT" --category security --signature multiline --title "$(printf 'line one\nline two')" >/dev/null
mem learn --project "$FLT" --category security --signature longtitle --title "$long" >/dev/null
out="$(mem lessons --project "$FLT")"
grep -qE '\[review\] line one.line two$' <<<"$out" && pass "newlines in the title are flattened onto one line" || fail "flatten: $out"
zl="$(grep 'zzzz' <<<"$out" | sed -E 's/^.*\[review\] //')"
[ "${#zl}" = 100 ] && pass "title is truncated to 100 characters" || fail "truncation: ${#zl} chars"

# --- 8. project scoping: worktree -> main checkout, other projects excluded ------
WT="$TMP/work/alpha-wt"
git -C "$PROJ" branch wt-branch
git -C "$PROJ" worktree add -q "$WT" wt-branch
mem learn --project "$PROJ" --category security --signature wt-visible --title "Visible from worktree" >/dev/null
out_wt="$(mem lessons --project "$WT")"
out_main="$(mem lessons --project "$PROJ")"
if [ -n "$out_wt" ] && [ "$out_wt" = "$out_main" ] && grep -q 'Visible from worktree' <<<"$out_wt"; then
  pass "lessons from a task worktree shows the main checkout's lessons"
else
  fail "worktree lessons: wt=[$out_wt] main=[$out_main]"
fi
mem learn --project "$WT" --category ci --signature from-wt --title "Learned from worktree" >/dev/null
[ "$(dbq "SELECT project FROM records WHERE ext_source='lesson:ci:from-wt';")" = "$PROJ" ] \
  && pass "learn from a worktree stores the lesson under the main checkout" || fail "learn from worktree project"
! grep -q 'Visible from worktree' <<<"$(mem lessons --project "$ORD")" \
  && pass "lessons never leak across projects" || fail "cross-project leak"
[ -z "$(mem lessons --project '*')" ] && pass "lessons --project '*' prints nothing" || fail "lessons * printed"

# --- 9. brief integration -------------------------------------------------------
BR="$TMP/work/brief"; mkproj "$BR"
mem add fact --project "$BR" --source agent-inferred --title "Ordinary fact" >/dev/null
mem add request --project "$BR" --source agent-inferred --title "An open request" >/dev/null
for i in 1 2 3; do mem learn --project "$BR" --category ci --signature "br-$i" --title "Brief lesson $i with a rather long title to push the size $(printf 'x%.0s' $(seq 1 60))" >/dev/null; done
b="$(mem brief --project "$BR")"
grep -q '^Facts: 1 stored' <<<"$b" && pass "brief Facts count excludes lessons (1, not 4)" || fail "brief facts: $b"
[ "$(grep -c '^Review lessons:' <<<"$b")" = 1 ] && grep -qx 'Review lessons: 3 active — atelier-memory lessons --project .' <<<"$b" \
  && pass "brief has exactly one 'Review lessons: 3 active — atelier-memory lessons --project .' line" || fail "brief lessons line: $b"
if [ "$(wc -l <<<"$b" | tr -d ' ')" -le 40 ] && [ "$(printf '%s' "$b" | wc -c | tr -d ' ')" -le 3000 ]; then
  pass "brief stays within 40 lines / 3 KB"
else
  fail "brief size: $(wc -l <<<"$b") lines $(printf '%s' "$b" | wc -c) bytes"
fi
! grep -q 'Brief lesson 1' <<<"$b" && pass "brief does not inline lesson titles" || fail "brief inlined lesson"
NOL="$TMP/work/nolessons"; mkproj "$NOL"
mem add fact --project "$NOL" --source agent-inferred --title "Only fact" >/dev/null
b2="$(mem brief --project "$NOL")"
grep -q '^Facts: 1 stored' <<<"$b2" && ! grep -q 'Review lessons' <<<"$b2" \
  && pass "brief without lessons has no Review lessons line" || fail "brief no lessons: $b2"
# Only lessons: Facts line absent, lessons line present.
ONLY="$TMP/work/only"; mkproj "$ONLY"
mem learn --project "$ONLY" --category ci --signature only-one --title "Only lesson" >/dev/null
b3="$(mem brief --project "$ONLY")"
! grep -q '^Facts:' <<<"$b3" && grep -q '^Review lessons: 1 active' <<<"$b3" \
  && pass "brief with only a lesson omits Facts and shows the lessons line" || fail "brief only lessons: $b3"
echo '{"reviewLessons": {"enabled": false}}' > "$ONLY/.atelier.json"
! grep -q 'Review lessons' <<<"$(mem brief --project "$ONLY")" \
  && pass "brief omits the lessons line when disabled" || fail "brief disabled"

# --- 10. verify --apply never touches lessons -------------------------------------
VER="$TMP/work/verify"; mkproj "$VER"
echo '{"backend": "github-project"}' > "$VER/.roadmap.json"
mem learn --project "$VER" --category ci --signature merged-pr --title "Lesson with a merged PR ref" --ref "pr:owner/repo#201" >/dev/null
mem learn --project "$VER" --category ci --signature missing-file --title "Lesson with a missing file ref" --ref "file:nope.txt" >/dev/null
mem add request --project "$VER" --source agent-inferred --title "Control request" --ref "pr:owner/repo#201" >/dev/null
vout="$(mem verify --project "$VER" --apply 2>&1)"
open_lessons="$(dbq "SELECT count(*) FROM records WHERE project='$VER' AND ext_source LIKE 'lesson:%' AND superseded_by IS NULL AND closed_at IS NULL;")"
total_lessons="$(dbq "SELECT count(*) FROM records WHERE project='$VER' AND ext_source LIKE 'lesson:%';")"
if [ "$open_lessons" = 2 ] && [ "$total_lessons" = 2 ]; then
  pass "verify --apply leaves both lessons open and writes no superseding/closing lesson rows"
else
  fail "verify touched lessons: open=$open_lessons total=$total_lessons out=$vout"
fi
if grep -q 'pr:owner/repo#201 merged' <<<"$vout" && ! grep -qE 'F-[0-9]+ (pr|file):' <<<"$vout"; then
  pass "verify still processes the control request (merged PR) and reports no lesson as stale"
else
  fail "verify output: $vout"
fi

# --- 11. defaults apply without a reviewLessons block --------------------------------
DEF="$TMP/work/defaults"; mkproj "$DEF"
echo '{"someOtherKey": true}' > "$DEF/.atelier.json"
for i in $(seq 1 10); do mem learn --project "$DEF" --category ci --signature "d-$i" --title "Default $i" >/dev/null; done
[ "$(mem lessons --project "$DEF" | grep -c '^- ')" = 8 ] \
  && pass "no reviewLessons block: enabled with max 8" || fail "defaults"
[ "$(jq -r '.reviewLessons | "\(.enabled) \(.max) \(.expiryDays)"' "$REPO_ROOT/templates/atelier.template.json")" = "true 8 90" ] \
  && pass "template carries reviewLessons {enabled:true, max:8, expiryDays:90}" || fail "template defaults"

[ "$(dbq 'PRAGMA user_version;')" = 3 ] && pass "user_version is still 3 after the whole run" || fail "user_version drifted"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "$fails FAILED"; exit 1

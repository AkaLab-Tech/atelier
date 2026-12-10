#!/usr/bin/env bash
#
# Hermetic test for the archived-task-log reader in scripts/atelier-loop-metrics (#874):
# merged task/* PRs pick up attempts / reset, claim->PR-open time and the recorded hold from the
# latest complete archive under --archive-dir (written by atelier-task-log-archive).
#
# A stub `gh` (script file on PATH) serves fixture JSON for `gh pr list` and logs every call.
# Archives are hand-built temp dirs. No network, no real gh, nothing outside $TMP is written.
#
# Groups:
#   1 archived merged PRs: claim->PR median, attempts avg / reset, recorded vs inferred holds
#   2 archive selection: meta.pr match preferred, incomplete dir (no meta.json) ignored
#   3 text rendering with an archive (lines 2-4)
#   4 empty / missing / unrelated archive: output identical to the no-archive run
#   5 read-only: no file written, exactly one `gh pr list`, no other gh call
#   6 --archive-dir default comes from $ATELIER_CONFIG_DIR/state/task-logs
#
# Run:  hooks/tests/loop-metrics-archive.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HELPER="$REPO_ROOT/scripts/atelier-loop-metrics"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }
eq() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected '$2', got '$3'"; fi
}
has() { # <label> <fixed-string> <blob>
  if grep -qF -- "$2" <<<"$3"; then pass "$1"; else fail "$1 — '$2' not found in: $3"; fi
}
lacks() { # <label> <fixed-string> <blob>
  if grep -qF -- "$2" <<<"$3"; then fail "$1 — '$2' unexpectedly in: $3"; else pass "$1"; fi
}

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
if [ ! -x "$HELPER" ]; then
  fail "scripts/atelier-loop-metrics missing or not executable"
  echo "loop-metrics-archive (#874): $fails assertion(s) failed."
  exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/loop-metrics-archive-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

STUBBIN="$TMP/stubbin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/gh" <<'STUB_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
case "$1 ${2:-}" in
  "pr list") cat "$STUB_PRS" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
STUB_EOF
chmod +x "$STUBBIN/gh"

export STUB_LOG="$TMP/gh.log"
export STUB_PRS="$TMP/prs.json"
: > "$STUB_LOG"

# Fixture PRs (author bot-a, reviewer bot-r). createdAt is 2026-12-01T10:00:00Z for all.
#   10 operator-merged, archived (4 attempts, claim 1h before PR, recorded hold forbidden)
#   11 operator-merged, archived (1 attempt, claim 2h before PR, recorded hold review)
#   12 auto-merged, archived (2 attempts, no subagents.jsonl)
#   13 operator-merged, NOT archived (inferred unknown)
cat > "$STUB_PRS" <<'JSON_EOF'
[
 {"number":10,"headRefName":"task/10-a","author":{"login":"bot-a"},"createdAt":"2026-12-01T10:00:00Z","mergedAt":"2026-12-01T11:00:00Z","mergedBy":{"login":"human"},"reviews":[],"comments":[]},
 {"number":11,"headRefName":"task/11-b","author":{"login":"bot-a"},"createdAt":"2026-12-01T10:00:00Z","mergedAt":"2026-12-01T12:00:00Z","mergedBy":{"login":"human"},"reviews":[],"comments":[]},
 {"number":12,"headRefName":"task/12-c","author":{"login":"bot-a"},"createdAt":"2026-12-01T10:00:00Z","mergedAt":"2026-12-01T13:00:00Z","mergedBy":{"login":"bot-a"},
  "reviews":[{"author":{"login":"bot-r"},"state":"APPROVED","body":"ok","submittedAt":"2026-12-01T10:30:00Z"}],"comments":[]},
 {"number":13,"headRefName":"task/13-d","author":{"login":"bot-a"},"createdAt":"2026-12-01T10:00:00Z","mergedAt":"2026-12-01T14:00:00Z","mergedBy":{"login":"human"},"reviews":[],"comments":[]}
]
JSON_EOF
CREATED_EPOCH="$(jq -rn '"2026-12-01T10:00:00Z" | fromdateiso8601')"

# mk_arch <dir> <attempts> <pr|""> [claim-ts|""] [with-meta: yes|no]
mk_arch() {
  local d="$1" n="$2" pr="$3" claim="${4:-}" meta="${5:-yes}" i
  mkdir -p "$d"
  for ((i = 1; i <= n; i++)); do printf 'a\n' > "$d/20261201T0$i""0000Z-0$i.md"; done
  [ -z "$claim" ] || printf '{"event":"start","ts":%s}\n{"event":"stop","ts":%s}\n' "$claim" "$((claim + 50))" > "$d/subagents.jsonl"
  if [ "$meta" = yes ]; then
    jq -n --arg pr "$pr" '{id: "x", pr: (if $pr == "" then null else ($pr | tonumber) end)}' > "$d/meta.json"
  fi
}

A="$TMP/archive"
R="$A/acme/widgets"
mk_arch "$R/10/20261201T120000Z" 4 10 "$((CREATED_EPOCH - 3600))"
printf 'not json\n{"kind":"auto-merge-held","guardrails":["size"]}\n{"kind":"other"}\n{"kind":"auto-merge-held","guardrails":["forbidden"]}\n' > "$R/10/20261201T120000Z/decisions.jsonl"
mk_arch "$R/11/20261201T110000Z" 3 11 "$((CREATED_EPOCH - 100))"     # stale archive for PR 11 (older name)
mk_arch "$R/11/20261201T130000Z" 1 11 "$((CREATED_EPOCH - 7200))"    # latest complete archive for PR 11
printf '{"kind":"auto-merge-held","guardrails":["review"]}\n' > "$R/11/20261201T130000Z/decisions.jsonl"
mk_arch "$R/11/20261201T090000Z" 5 "" "$((CREATED_EPOCH - 9999))"    # pr null: fallback only
mk_arch "$R/11/20261201T080000Z" 6 999 "$((CREATED_EPOCH - 8888))"   # other PR: never used
mk_arch "$R/11/20261201T140000Z" 6 "" "$((CREATED_EPOCH - 5))" no    # newest but incomplete (no meta.json)
mk_arch "$R/12/20261201T150000Z" 2 12
printf '{"kind":"auto-merge-held","guardrails":["size"]}\n' > "$R/12/20261201T150000Z/decisions.jsonl"

run() { PATH="$STUBBIN:$PATH" ATELIER_CONFIG_DIR="$TMP/cfg" bash "$HELPER" --repo acme/widgets --author bot-a --reviewer bot-r "$@"; }

# ---------------------------------------------------------------------------
echo "Group 1 — archived merged PRs"
# ---------------------------------------------------------------------------
J="$(run --archive-dir "$A" --format json 2>&1)"; rc=$?
eq "1: exit 0" "0" "$rc"
eq "1: 4 task PRs" "4" "$(jq -r .prs <<<"$J")"
eq "1: archived count (10, 11, 12)" "3" "$(jq -r .archived <<<"$J")"
eq "1: claim->PR sample count (PR 12 has no subagents.jsonl)" "2" "$(jq -r .claim_to_pr_n <<<"$J")"
eq "1: claim->PR median of 3600 and 7200 = 5400" "5400" "$(jq -r .claim_to_pr_median_secs <<<"$J")"
eq "1: attempts sample count" "3" "$(jq -r .attempts_n <<<"$J")"
eq "1: attempts avg (4 + 1 + 2) / 3 = 2.3" "2.3" "$(jq -r .attempts_avg <<<"$J")"
eq "1: reset count (only PR 10 has > 3 attempts)" "1" "$(jq -r .attempts_reset <<<"$J")"
eq "1: recorded holds (PR 10, 11; PR 12 is auto)" "2" "$(jq -r .holds_recorded <<<"$J")"
eq "1: forbidden maps to protected" "1" "$(jq -r .holds.protected <<<"$J")"
eq "1: review maps to reviewer" "1" "$(jq -r .holds.reviewer <<<"$J")"
eq "1: un-archived operator PR stays inferred unknown" "1" "$(jq -r .holds.unknown <<<"$J")"
eq "1: auto PR contributes no hold" "null" "$(jq -r '.holds.size' <<<"$J")"
eq "1: auto/operator split unchanged" "1/3" "$(jq -r '"\(.auto)/\(.operator)"' <<<"$J")"

# ---------------------------------------------------------------------------
echo "Group 2 — archive selection"
# ---------------------------------------------------------------------------
# PR 11 must use 20261201T130000Z (pr match, complete, 1 attempt): not the stale 3-attempt one,
# not the pr-null fallback (5), not the other-PR one (6), not the incomplete newest (6).
one="$TMP/one"; mkdir -p "$one/acme/widgets"
cp -R "$R/11" "$one/acme/widgets/11"
J1="$(run --archive-dir "$one" --format json)"
eq "2: PR 11 picks its own latest complete archive (1 attempt)" "1" "$(jq -r .attempts_avg <<<"$J1")"
eq "2: PR 11 claim->PR from the chosen archive (7200)" "7200" "$(jq -r .claim_to_pr_median_secs <<<"$J1")"
rm -rf "$one/acme/widgets/11/20261201T130000Z" "$one/acme/widgets/11/20261201T110000Z"
J1b="$(run --archive-dir "$one" --format json)"
eq "2: no matching archive left -> falls back to the pr-null one (5 attempts)" "5" "$(jq -r .attempts_avg <<<"$J1b")"
rm -rf "$one/acme/widgets/11/20261201T090000Z"
J1c="$(run --archive-dir "$one" --format json)"
eq "2: only other-PR and incomplete archives left -> PR 11 counts as not archived" "0" "$(jq -r .archived <<<"$J1c")"
eq "2: not archived -> attempts_n 0" "0" "$(jq -r .attempts_n <<<"$J1c")"

# ---------------------------------------------------------------------------
echo "Group 3 — text rendering with an archive"
# ---------------------------------------------------------------------------
T="$(run --archive-dir "$A")"
has "3: line 2 gains claim->PR median and archived share" "· claim→PR median 1h30m (2/4 archived)" "$T"
has "3: line 3 shows recorded vs inferred" "(2 recorded, 1 inferred)" "$T"
has "3: line 3 hold breakdown" "protected 1, reviewer 1, unknown 1" "$T"
has "3: line 4 gains retries" "· retries: 2.3 avg attempts, 1 reset" "$T"
lacks "3: archived text no longer says plain '(inferred)'" "(inferred)" "$T"
if [ "$(wc -l <<<"$T" | tr -d ' ')" -le 5 ]; then pass "3: still at most 5 lines"; else fail "3: more than 5 lines: $T"; fi

# ---------------------------------------------------------------------------
echo "Group 4 — empty / missing / unrelated archive == no archive"
# ---------------------------------------------------------------------------
BASE_T="$(run --archive-dir "$TMP/does-not-exist")"
BASE_J="$(run --archive-dir "$TMP/does-not-exist" --format json)"
mkdir -p "$TMP/empty/acme/widgets"
eq "4: empty repo archive dir: text byte-identical" "$BASE_T" "$(run --archive-dir "$TMP/empty")"
eq "4: empty repo archive dir: json identical" "$BASE_J" "$(run --archive-dir "$TMP/empty" --format json)"
mkdir -p "$TMP/unrel/acme/widgets/99/20261201T000000Z" "$TMP/unrel/acme/widgets/10/20261201T000000Z"
mk_arch "$TMP/unrel/acme/widgets/99/20261201T000000Z" 2 99 100        # id 99 matches no merged PR
mk_arch "$TMP/unrel/acme/widgets/10/20261201T000000Z" 2 "" 100 no     # incomplete only
eq "4: unrelated / incomplete archives: text byte-identical" "$BASE_T" "$(run --archive-dir "$TMP/unrel")"
mkdir -p "$TMP/otherrepo/acme/gadgets"
mk_arch "$TMP/otherrepo/acme/gadgets/10/20261201T000000Z" 4 10 100
eq "4: archive of another repo ignored" "$BASE_T" "$(run --archive-dir "$TMP/otherrepo")"
lacks "4: no-archive text has no claim->PR segment" "claim→PR" "$BASE_T"
lacks "4: no-archive text has no recorded/inferred split" "recorded" "$BASE_T"
has "4: no-archive text keeps '(inferred)'" "(inferred)" "$BASE_T"
lacks "4: no-archive text has no retries segment" "retries:" "$BASE_T"
eq "4: json archived 0" "0" "$(jq -r .archived <<<"$BASE_J")"
eq "4: json claim_to_pr_median_secs null" "null" "$(jq -r .claim_to_pr_median_secs <<<"$BASE_J")"
eq "4: json attempts_avg null" "null" "$(jq -r .attempts_avg <<<"$BASE_J")"
eq "4: json holds_recorded 0" "0" "$(jq -r .holds_recorded <<<"$BASE_J")"

# ---------------------------------------------------------------------------
echo "Group 5 — read-only, one gh call"
# ---------------------------------------------------------------------------
snap() { (cd "$TMP" && find archive cfg -print 2>/dev/null | LC_ALL=C sort | while IFS= read -r p; do
  if [ -f "$p" ]; then printf '%s %s\n' "$p" "$(cksum < "$p")"; else printf '%s\n' "$p"; fi; done); }
before="$(snap)"; mtime_before="$(find "$A" -type f -exec stat -c %Y {} + 2>/dev/null || find "$A" -type f -exec stat -f %m {} +)"
: > "$STUB_LOG"
run --archive-dir "$A" >/dev/null
run --archive-dir "$A" --format json >/dev/null
after="$(snap)"; mtime_after="$(find "$A" -type f -exec stat -c %Y {} + 2>/dev/null || find "$A" -type f -exec stat -f %m {} +)"
eq "5: archive tree unchanged (names and checksums)" "$before" "$after"
eq "5: archive file mtimes unchanged" "$mtime_before" "$mtime_after"
[ ! -e "$TMP/cfg" ] && pass "5: the config dir was not created" || fail "5: the helper wrote under ATELIER_CONFIG_DIR"
eq "5: two runs -> two gh calls in total" "2" "$(wc -l < "$STUB_LOG" | tr -d ' ')"
eq "5: every gh call is a 'pr list'" "2" "$(grep -c '^pr list ' "$STUB_LOG")"
: > "$STUB_LOG"
run --archive-dir "$A" >/dev/null
eq "5: one run -> exactly one gh call" "1" "$(wc -l < "$STUB_LOG" | tr -d ' ')"
has "5: that call is gh pr list" "pr list --repo acme/widgets --state merged" "$(cat "$STUB_LOG")"

# ---------------------------------------------------------------------------
echo "Group 6 — default archive dir"
# ---------------------------------------------------------------------------
CFGD="$TMP/cfg2"
mkdir -p "$CFGD/state"
cp -R "$A" "$CFGD/state/task-logs"
JD="$(PATH="$STUBBIN:$PATH" ATELIER_CONFIG_DIR="$CFGD" bash "$HELPER" --repo acme/widgets --author bot-a --reviewer bot-r --format json)"
eq "6: default dir is \$ATELIER_CONFIG_DIR/state/task-logs" "3" "$(jq -r .archived <<<"$JD")"

echo
if [ "$fails" -eq 0 ]; then echo "loop-metrics-archive (#874): all passed"; exit 0; else echo "loop-metrics-archive (#874): $fails assertion(s) failed."; exit 1; fi

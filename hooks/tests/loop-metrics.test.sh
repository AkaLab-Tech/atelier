#!/usr/bin/env bash
#
# Hermetic test for scripts/atelier-loop-metrics (#848): per-loop throughput
# metrics for /atelier:status.
#
# A stub `gh` (a script file on PATH) serves fixture JSON for `gh pr list`,
# `gh api user` and `gh repo view`, logs every invocation, and fails the test
# if it is ever invoked with `project` or `item-list`. No network, no real gh.
#
# Groups:
#   1 median / p90 (p90 only with >= 5 PRs, else max), task/* heads only, window
#   2 auto vs operator classification and inferred holds
#   3 request-changes cycles in approve mode and verdict mode
#   4 in-flight attempts N/6, reset, claim age (subagents.jsonl, mtime fallback)
#   5 blocked count, <= 5 text lines, json format, identity resolution
#   6 degradation (gh failing / missing) exits 2, usage errors
#   7 read-only: no file written, one `gh pr list`, never `gh project`
#
# Run:  hooks/tests/loop-metrics.test.sh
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

TMP="$(mktemp -d "${TMPDIR:-/tmp}/loop-metrics-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

if [ ! -x "$HELPER" ]; then
  fail "scripts/atelier-loop-metrics missing or not executable"
  echo "loop-metrics (#848): $fails assertion(s) failed."
  exit 1
fi
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

# ---------------------------------------------------------------------------
# Stub gh (script file; never an inline heredoc containing `gh api`)
# ---------------------------------------------------------------------------
STUBBIN="$TMP/stubbin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/gh" <<'STUB_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
for a in "$@"; do
  case "$a" in project|item-list) echo "FORBIDDEN: $*" >> "$STUB_FORBIDDEN"; exit 99 ;; esac
done
if [ -n "${STUB_FAIL:-}" ]; then echo "gh: not authenticated" >&2; exit 1; fi
case "$1 ${2:-}" in
  "pr list")   cat "$STUB_PRS" ;;
  "repo view") echo "acme/widgets" ;;
  "api user")
    case "${GH_CONFIG_DIR:-}" in
      */gh/author)   echo "bot-a" ;;
      */gh/reviewer) echo "bot-r" ;;
      *) echo "someone" ;;
    esac ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
STUB_EOF
chmod +x "$STUBBIN/gh"

export STUB_LOG="$TMP/gh.log"
export STUB_FORBIDDEN="$TMP/gh.forbidden"
export STUB_PRS="$TMP/prs.json"
: > "$STUB_LOG"

# ---------------------------------------------------------------------------
# Fixture: author bot-a, reviewer bot-r, operator human
#   secs: 1h 2h 3h 4h 5h 10h 6h 7h (task/*), plus a fix/* PR of 100h (ignored)
# ---------------------------------------------------------------------------
cat > "$STUB_PRS" <<'JSON_EOF'
[
 {"number":1,"headRefName":"task/1-auto","author":{"login":"bot-a"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-01T01:00:00Z","mergedBy":{"login":"bot-a"},
  "reviews":[{"author":{"login":"bot-r"},"state":"APPROVED","body":"ok","submittedAt":"2026-12-01T00:30:00Z"}],"comments":[]},
 {"number":2,"headRefName":"task/2-size","author":{"login":"bot-a"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-01T02:00:00Z","mergedBy":{"login":"human"},
  "reviews":[{"author":{"login":"bot-r"},"state":"APPROVED","body":"ok","submittedAt":"2026-12-01T00:30:00Z"},
             {"author":{"login":"human"},"state":"COMMENTED","body":"Waive size: reviewed by hand","submittedAt":"2026-12-01T01:00:00Z"}],"comments":[]},
 {"number":3,"headRefName":"task/3-prot","author":{"login":"bot-a"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-01T03:00:00Z","mergedBy":{"login":"human"},
  "reviews":[{"author":{"login":"bot-r"},"state":"APPROVED","body":"ok","submittedAt":"2026-12-01T00:30:00Z"},
             {"author":{"login":"human"},"state":"APPROVED","body":"Approve protected paths: touches workflows","submittedAt":"2026-12-01T01:00:00Z"}],"comments":[]},
 {"number":4,"headRefName":"task/4-rev","author":{"login":"bot-a"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-01T04:00:00Z","mergedBy":{"login":"human"},
  "reviews":[{"author":{"login":"bot-r"},"state":"CHANGES_REQUESTED","body":"fix","submittedAt":"2026-12-01T00:30:00Z"}],"comments":[]},
 {"number":5,"headRefName":"task/5-comm","author":{"login":"bot-a"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-01T05:00:00Z","mergedBy":{"login":"human"},
  "reviews":[{"author":{"login":"bot-r"},"state":"APPROVED","body":"ok","submittedAt":"2026-12-01T00:30:00Z"}],
  "comments":[{"author":{"login":"human"},"body":"please wait"}]},
 {"number":6,"headRefName":"task/6-unk","author":{"login":"bot-a"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-01T10:00:00Z","mergedBy":{"login":"human"},
  "reviews":[],"comments":[]},
 {"number":7,"headRefName":"fix/not-a-task","author":{"login":"human"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-05T04:00:00Z","mergedBy":{"login":"human"},
  "reviews":[],"comments":[]},
 {"number":8,"headRefName":"task/8-verdict-auto","author":{"login":"bot-a"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-01T06:00:00Z","mergedBy":{"login":"bot-a"},
  "reviews":[{"author":{"login":"bot-r"},"state":"COMMENTED","body":"<!-- atelier-reviewer-verdict/v1 -->\nDecision: request-changes","submittedAt":"2026-12-01T00:20:00Z"},
             {"author":{"login":"bot-r"},"state":"COMMENTED","body":"<!-- atelier-reviewer-verdict/v1 -->\nDecision: approve","submittedAt":"2026-12-01T00:40:00Z"}],"comments":[]},
 {"number":9,"headRefName":"task/9-verdict-hold","author":{"login":"bot-a"},"createdAt":"2026-12-01T00:00:00Z","mergedAt":"2026-12-01T07:00:00Z","mergedBy":{"login":"human"},
  "reviews":[{"author":{"login":"bot-r"},"state":"COMMENTED","body":"<!-- atelier-reviewer-verdict/v1 -->\nDecision: request-changes","submittedAt":"2026-12-01T00:20:00Z"}],"comments":[]}
]
JSON_EOF

# run <args...>: helper with the stub on PATH and explicit identities (no home lookups)
run() { PATH="$STUBBIN:$PATH" bash "$HELPER" --repo acme/widgets --author bot-a --reviewer bot-r "$@"; }

# ---------------------------------------------------------------------------
echo "Group 1 — median / p90 / window / task heads"
# ---------------------------------------------------------------------------
J="$(run --format json 2>&1)"; rc=$?
eq "1: exit 0" "0" "$rc"
eq "1: only task/* heads counted (8 of 9)" "8" "$(printf '%s' "$J" | jq -r .prs)"
eq "1: median of 1,2,3,4,5,6,7,10h = 4h30m" "16200" "$(printf '%s' "$J" | jq -r .median_secs)"
eq "1: p90 with 8 PRs = 10h (the fix/* 100h PR excluded)" "36000" "$(printf '%s' "$J" | jq -r .p90_secs)"
eq "1: window days default 14" "14" "$(printf '%s' "$J" | jq -r .days)"

T="$(run 2>&1)"
has "1: heading shows window and PR count" "▶ Loop metrics (last 14 days, 8 task PRs)" "$T"
has "1: median and p90 rendered" "PR open→merge: median 4h30m · p90 10h0m" "$T"
has "1: --days changes the heading window" "last 30 days" "$(run --days 30 2>&1)"

# fewer than 5 PRs -> no p90, max shown
cp "$STUB_PRS" "$TMP/full.json"
jq '[.[] | select(.number == 1 or .number == 2 or .number == 3 or .number == 4)]' "$TMP/full.json" > "$STUB_PRS"
J4="$(run --format json)"
eq "1: 4 PRs -> p90 null" "null" "$(printf '%s' "$J4" | jq -r .p90_secs)"
eq "1: 4 PRs -> max 4h" "14400" "$(printf '%s' "$J4" | jq -r .max_secs)"
T4="$(run)"
has "1: 4 PRs -> text shows max" "median 2h30m · max 4h0m" "$T4"
if grep -qF -- "p90" <<<"$T4"; then fail "1: 4 PRs -> text must not show p90"; else pass "1: 4 PRs -> text shows no p90"; fi
jq '[.[] | select(.number <= 5)]' "$TMP/full.json" > "$STUB_PRS"
eq "1: exactly 5 PRs -> p90 = 5h" "18000" "$(run --format json | jq -r .p90_secs)"
echo '[]' > "$STUB_PRS"
T0="$(run)"
has "1: zero PRs -> explicit empty line" "no merged task PRs in the window" "$T0"
cp "$TMP/full.json" "$STUB_PRS"

# ---------------------------------------------------------------------------
echo "Group 2 — auto vs operator and inferred holds"
# ---------------------------------------------------------------------------
eq "2: auto count (PR 1 and 8)" "2" "$(printf '%s' "$J" | jq -r .auto)"
eq "2: operator count" "6" "$(printf '%s' "$J" | jq -r .operator)"
eq "2: hold size" "1" "$(printf '%s' "$J" | jq -r .holds.size)"
eq "2: hold protected" "1" "$(printf '%s' "$J" | jq -r .holds.protected)"
eq "2: hold reviewer (CHANGES_REQUESTED + verdict request-changes)" "2" "$(printf '%s' "$J" | jq -r .holds.reviewer)"
eq "2: hold comments (foreign human comment)" "1" "$(printf '%s' "$J" | jq -r .holds.comments)"
eq "2: hold unknown" "1" "$(printf '%s' "$J" | jq -r .holds.unknown)"
has "2: text auto/operator line with inferred label" \
  "Auto-merged: 2/8 (25%) · operator: 6 — comments 1, protected 1, reviewer 2, size 1, unknown 1 (inferred)" "$T"

# ---------------------------------------------------------------------------
echo "Group 3 — request-changes cycles (approve + verdict mode)"
# ---------------------------------------------------------------------------
eq "3: rc_total = PR4 (CHANGES_REQUESTED) + PR8 + PR9 (v1 verdict)" "3" "$(printf '%s' "$J" | jq -r .rc_total)"
eq "3: rc_prs" "3" "$(printf '%s' "$J" | jq -r .rc_prs)"
has "3: text cycles line" "Review cycles: 0.4 request-changes/PR · 3/8 PRs had ≥1" "$T"
# approve mode only
jq '[.[] | select(.number == 4)]' "$TMP/full.json" > "$STUB_PRS"
eq "3: approve mode alone -> 1 cycle" "1" "$(run --format json | jq -r .rc_total)"
# verdict mode only
jq '[.[] | select(.number == 9)]' "$TMP/full.json" > "$STUB_PRS"
eq "3: verdict mode alone -> 1 cycle" "1" "$(run --format json | jq -r .rc_total)"
# a plain COMMENTED review without the v1 marker is not a cycle
jq '[.[] | select(.number == 9) | .reviews[0].body = "Decision: request-changes"]' "$TMP/full.json" > "$STUB_PRS"
eq "3: verdict text without the v1 marker is not a cycle" "0" "$(run --format json | jq -r .rc_total)"
# verdict mode: v1 request-changes then v1 approve (PR 8, merged by the author) -> auto, cycle still counted
jq '[.[] | select(.number == 8)]' "$TMP/full.json" > "$STUB_PRS"
V="$(run --format json)"
eq "3: v1 request-changes then v1 approve -> auto 1" "1" "$(printf '%s' "$V" | jq -r .auto)"
eq "3: v1 request-changes then v1 approve -> operator 0" "0" "$(printf '%s' "$V" | jq -r .operator)"
eq "3: v1 request-changes then v1 approve -> no reviewer hold" "0" "$(printf '%s' "$V" | jq -r '.holds.reviewer // 0')"
eq "3: v1 request-changes then v1 approve -> cycle counted" "1" "$(printf '%s' "$V" | jq -r .rc_total)"
# reverse order: v1 approve then v1 request-changes as the last verdict, merged by the operator -> reviewer hold
jq '[.[] | select(.number == 8) | .mergedBy.login = "human" | .reviews[0].submittedAt = "2026-12-01T00:50:00Z"]' "$TMP/full.json" > "$STUB_PRS"
V="$(run --format json)"
eq "3: v1 approve then v1 request-changes -> auto 0" "0" "$(printf '%s' "$V" | jq -r .auto)"
eq "3: v1 approve then v1 request-changes -> operator 1" "1" "$(printf '%s' "$V" | jq -r .operator)"
eq "3: v1 approve then v1 request-changes -> reviewer hold 1" "1" "$(printf '%s' "$V" | jq -r .holds.reviewer)"
# negative: "Decision: approve" without the v1 marker is not an approval
jq '[.[] | select(.number == 8) | .reviews[1].body = "Decision: approve"]' "$TMP/full.json" > "$STUB_PRS"
V="$(run --format json)"
eq "3: approve text without the v1 marker -> auto 0" "0" "$(printf '%s' "$V" | jq -r .auto)"
eq "3: approve text without the v1 marker -> operator 1" "1" "$(printf '%s' "$V" | jq -r .operator)"
eq "3: approve text without the v1 marker -> reviewer hold 1" "1" "$(printf '%s' "$V" | jq -r .holds.reviewer)"
cp "$TMP/full.json" "$STUB_PRS"

# ---------------------------------------------------------------------------
echo "Group 4 — in-flight attempts and claim age"
# ---------------------------------------------------------------------------
FIX="$TMP/fix"; mkdir -p "$FIX"
mkwt() { # <dir> <branch>
  mkdir -p "$1" && git -C "$1" init -q -b "$2" 2>/dev/null \
    || { git -C "$1" init -q && git -C "$1" checkout -q -b "$2"; }
  # rev-parse --abbrev-ref HEAD needs at least one commit
  git -C "$1" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
}
now="$(date +%s)"
WT1="$FIX/wt1"; mkwt "$WT1" task/101-first
mkdir -p "$WT1/.task-log"
: > "$WT1/.task-log/20261208T000000-01.md"
: > "$WT1/.task-log/20261208T010000-02.md"
printf '{"event":"stop","ts":%s}\n{"event":"start","ts":%s}\n{"event":"start","ts":%s}\n' \
  "$((now - 9000))" "$((now - 7200))" "$((now - 100))" > "$WT1/.task-log/subagents.jsonl"
WT2="$FIX/wt2"; mkwt "$WT2" task/102-second
mkdir -p "$WT2/.task-log"
for n in 01 02 03 04; do : > "$WT2/.task-log/20261208T0${n}0000-$n.md"; done
old="$(date -v-3d +%Y%m%d%H%M 2>/dev/null || date -d '-3 days' +%Y%m%d%H%M)"
touch -t "$old" "$WT2"
WT3="$FIX/wt3"; mkwt "$WT3" main

IJ="$(run --format json --worktree "$WT1" --worktree "$WT2" --worktree "$WT3" --blocked 3)"
eq "4: non-task worktree skipped (2 in flight)" "2" "$(printf '%s' "$IJ" | jq '.in_flight | length')"
eq "4: wt1 id" "101" "$(printf '%s' "$IJ" | jq -r '.in_flight[0].id')"
eq "4: wt1 attempts from .task-log/<ts>-<NN>.md" "2" "$(printf '%s' "$IJ" | jq -r '.in_flight[0].attempts')"
eq "4: wt1 not reset" "false" "$(printf '%s' "$IJ" | jq -r '.in_flight[0].reset')"
age1="$(printf '%s' "$IJ" | jq -r '.in_flight[0].claim_age_secs')"
if [ "$age1" -ge 7200 ] && [ "$age1" -le 7300 ]; then pass "4: wt1 claim age from FIRST start event (~7200s, got $age1)"
else fail "4: wt1 claim age expected 7200..7300, got $age1"; fi
eq "4: wt2 attempts" "4" "$(printf '%s' "$IJ" | jq -r '.in_flight[1].attempts')"
eq "4: wt2 reset after >3 attempts" "true" "$(printf '%s' "$IJ" | jq -r '.in_flight[1].reset')"
age2="$(printf '%s' "$IJ" | jq -r '.in_flight[1].claim_age_secs')"
if [ "$age2" -ge 172000 ]; then pass "4: wt2 claim age falls back to worktree mtime (~3d, got $age2)"
else fail "4: wt2 mtime fallback expected >= 172000, got $age2"; fi
IT="$(run --worktree "$WT1" --worktree "$WT2" --blocked 3)"
has "4: text in-flight shows claim age and N/6" "#101 claimed 2h0m ago, attempts 2/6" "$IT"
has "4: text in-flight marks reset" "#102 claimed 3d" "$IT"
has "4: text in-flight reset marker" "attempts 4/6 (reset)" "$IT"
has "4: text carries blocked count" "blocked: 3" "$IT"
has "4: no worktrees -> none" "In flight: none" "$(run)"

# GNU-style stat shim: `-f` prints filesystem-status text (exit 0), `-c %Y` prints the mtime.
GNUBIN="$TMP/gnubin"; mkdir -p "$GNUBIN"
REALSTAT="$(command -v stat)"
cat > "$GNUBIN/stat" <<EOF
#!/bin/bash
case "\$1" in
  -f) printf '  File: "%s"\n    ID: 0 Namelen: 255 Type: ext2/ext3\n' "\$2"; exit 0 ;;
  -c) "$REALSTAT" -c %Y "\$3" 2>/dev/null || "$REALSTAT" -f %m "\$3" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$GNUBIN/stat"
GJ="$(PATH="$GNUBIN:$STUBBIN:$PATH" bash "$HELPER" --repo acme/widgets --author bot-a --reviewer bot-r --format json --worktree "$WT2")"
gage="$(printf '%s' "$GJ" | jq -r '.in_flight[0].claim_age_secs')"
if [ "$gage" != null ] && [ "$gage" -ge 172000 ]; then pass "4: GNU-style stat shim still yields claim age (got $gage)"
else fail "4: GNU stat shim expected >= 172000, got $gage"; fi

# ---------------------------------------------------------------------------
echo "Group 5 — blocked, line cap, json, identity resolution"
# ---------------------------------------------------------------------------
eq "5: blocked omitted -> null" "null" "$(run --format json | jq -r .blocked)"
eq "5: blocked passed through" "3" "$(printf '%s' "$IJ" | jq -r .blocked)"
lines="$(printf '%s\n' "$IT" | wc -l | tr -d ' ')"
if [ "$lines" -le 5 ]; then pass "5: text output has at most 5 lines ($lines)"; else fail "5: text output has $lines lines"; fi
first="$(printf '%s\n' "$IT" | head -n 1)"
case "$first" in "▶ Loop metrics (last 14 days"*) pass "5: first line is the heading with the window" ;; *) fail "5: first line: $first" ;; esac
if printf '%s' "$IJ" | jq -e . >/dev/null 2>&1; then pass "5: --format json parses"; else fail "5: json does not parse"; fi
eq "5: json is a single line" "1" "$(printf '%s\n' "$IJ" | wc -l | tr -d ' ')"

# identities and repo resolved through gh when not passed (GH_CONFIG_DIR per identity)
RJ="$(PATH="$STUBBIN:$PATH" ATELIER_CONFIG_DIR="$TMP/cfg" bash "$HELPER" --format json 2>&1)"
eq "5: repo/author/reviewer auto-resolved (auto count)" "2" "$(printf '%s' "$RJ" | jq -r .auto 2>/dev/null)"

# default /status path: no --repo, origin remote parsed locally, no `repo view` (GraphQL) call
for u in "https://github.com/acme/widgets.git" "https://github.com/acme/widgets" "git@github.com:acme/widgets.git" "ssh://git@github.com/acme/widgets" "https://github.com/acme/widgets/" "https://x-access-token:tok@github.com/acme/widgets.git" "ssh://git@github.com:22/acme/widgets.git"; do
  RG="$TMP/repo-$(printf '%s' "$u" | cksum | cut -d' ' -f1)"; mkdir -p "$RG"
  git -C "$RG" init -q && git -C "$RG" remote add origin "$u"
  : > "$STUB_LOG"
  ( cd "$RG" && PATH="$STUBBIN:$PATH" ATELIER_CONFIG_DIR="$TMP/cfg" bash "$HELPER" --format json >/dev/null 2>&1 )
  has "5: origin $u -> pr list on acme/widgets" "pr list --repo acme/widgets " "$(cat "$STUB_LOG")"
  eq "5: origin $u -> no gh repo view call" "0" "$(grep -c '^repo view' "$STUB_LOG")"
  eq "5: origin $u -> exactly one pr list" "1" "$(grep -c '^pr list' "$STUB_LOG")"
done
# no origin remote: falls back to gh repo view
RN="$TMP/repo-noorigin"; mkdir -p "$RN"; git -C "$RN" init -q
: > "$STUB_LOG"
( cd "$RN" && PATH="$STUBBIN:$PATH" ATELIER_CONFIG_DIR="$TMP/cfg" bash "$HELPER" --format json >/dev/null 2>&1 )
has "5: no origin -> falls back to gh repo view" "repo view" "$(cat "$STUB_LOG")"
# origin that is not a hosted URL (local path, file://, bare host/name): never parsed into a bogus repo, falls back
for u in "/srv/acme/widgets" "file:///srv/acme/widgets.git" "https://github.com/widgets"; do
  RL="$TMP/repo-bad-$(printf '%s' "$u" | cksum | cut -d' ' -f1)"; mkdir -p "$RL"
  git -C "$RL" init -q && git -C "$RL" remote add origin "$u"
  : > "$STUB_LOG"
  ( cd "$RL" && PATH="$STUBBIN:$PATH" ATELIER_CONFIG_DIR="$TMP/cfg" bash "$HELPER" --format json >/dev/null 2>&1 )
  has "5: unparsable origin $u -> falls back to gh repo view" "repo view" "$(cat "$STUB_LOG")"
done

# ---------------------------------------------------------------------------
echo "Group 6 — degradation: exit 2 so /status degrades"
# ---------------------------------------------------------------------------
STUB_FAIL=1 PATH="$STUBBIN:$PATH" bash "$HELPER" --repo acme/widgets --author bot-a --reviewer bot-r >/dev/null 2>&1
eq "6: gh pr list failing (unauthenticated) -> exit 2" "2" "$?"
STUB_FAIL=1 PATH="$STUBBIN:$PATH" bash "$HELPER" --repo acme/widgets >/dev/null 2>&1
eq "6: identities unresolvable -> exit 2" "2" "$?"
# gh missing: PATH of symlinks to everything except gh
NOGH="$TMP/nogh"; mkdir -p "$NOGH"
for t in jq git date stat awk sed head cat env tr wc sort grep mktemp dirname basename; do
  p="$(command -v "$t" 2>/dev/null || true)"; [ -n "$p" ] && ln -sf "$p" "$NOGH/$t"
done
BASH_BIN="$(command -v bash)"
PATH="$NOGH" "$BASH_BIN" "$HELPER" --repo acme/widgets --author bot-a --reviewer bot-r >/dev/null 2>"$TMP/nogh.err"
eq "6: gh missing -> exit 2" "2" "$?"
has "6: gh missing explains why" "gh not found" "$(cat "$TMP/nogh.err")"
run --bogus >/dev/null 2>&1; eq "6: unknown flag -> exit 2" "2" "$?"
run --days abc >/dev/null 2>&1; eq "6: non-numeric --days -> exit 2" "2" "$?"
run --format yaml >/dev/null 2>&1; eq "6: bad --format -> exit 2" "2" "$?"
run --blocked x >/dev/null 2>&1; eq "6: non-numeric --blocked -> exit 2" "2" "$?"

# ---------------------------------------------------------------------------
echo "Group 7 — read-only, one pr list, never gh project"
# ---------------------------------------------------------------------------
: > "$STUB_LOG"
CWD="$TMP/cwd"; mkdir -p "$CWD"
snap() { { find "$FIX" "$CWD" | sort; find "$FIX" "$CWD" -type f -exec cksum {} + | sort; } 2>/dev/null; }
before="$(snap)"
( cd "$CWD" && PATH="$STUBBIN:$PATH" bash "$HELPER" --repo acme/widgets --author bot-a --reviewer bot-r \
    --worktree "$WT1" --worktree "$WT2" --blocked 1 >/dev/null 2>&1 )
( cd "$CWD" && PATH="$STUBBIN:$PATH" bash "$HELPER" --repo acme/widgets --author bot-a --reviewer bot-r \
    --project "$FIX" --format json >/dev/null 2>&1 )
after="$(snap)"
eq "7: helper wrote no file and changed no content" "$before" "$after"
eq "7: cwd stays empty" "0" "$(find "$CWD" -type f | wc -l | tr -d ' ')"
: > "$STUB_LOG"
run --worktree "$WT1" >/dev/null 2>&1
eq "7: exactly one gh pr list per run" "1" "$(grep -c '^pr list' "$STUB_LOG")"
if grep -qE '(^| )(project|item-list)( |$)' "$STUB_LOG"; then fail "7: gh project / item-list was invoked"; else pass "7: no gh project / item-list in the call log"; fi
if [ -e "$STUB_FORBIDDEN" ]; then fail "7: stub recorded a forbidden call: $(cat "$STUB_FORBIDDEN")"; else pass "7: forbidden-call marker absent"; fi
code_refs="$(grep -vE '^\s*#' "$HELPER" | grep -cE 'gh +project|item-list|atelier-project-cache' || true)"
eq "7: helper code (non-comment) never references gh project / item-list / project cache" "0" "$code_refs"

echo ""
if [ "$fails" -eq 0 ]; then
  echo "loop-metrics (#848): ALL PASS"
  exit 0
fi
echo "loop-metrics (#848): $fails assertion(s) failed."
exit 1

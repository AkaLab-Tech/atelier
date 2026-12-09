#!/usr/bin/env bash
#
# Prose regression test for #848 — the "Loop metrics" section of
# commands/status.md. Asserts, against the committed file only (no network,
# no gh, no side effects), that:
#
#   Group 1 — frontmatter allowed-tools carries Bash(atelier-loop-metrics:*)
#             and no write verb or gh project grant was added
#   Group 2 — numbered section "6. Loop metrics" exists and calls the helper
#             once, reusing the section 2 worktrees and section 4 blocked count
#   Group 3 — no-board rule: never `gh project`, never an
#             atelier-project-cache refresh for this section
#   Group 4 — output block "▶ Loop metrics" is placed last in the dashboard
#             shape, with the window in the heading and no cost/token metric
#   Group 5 — degrade rule: helper failure renders an unavailable line
#   Group 6 — the read-only guard phrase of the command is intact
#
# Run:  hooks/tests/status-loop-metrics.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CMD="$REPO_ROOT/commands/status.md"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

has() { # <label> <fixed-string> <blob>
  if grep -qF -- "$2" <<<"$3"; then pass "$1"; else fail "$1 — token '$2' not found"; fi
}
lacks() { # <label> <fixed-string> <blob>
  if grep -qF -- "$2" <<<"$3"; then fail "$1 — unexpected token '$2'"; else pass "$1"; fi
}

if [ ! -f "$CMD" ]; then
  fail "commands/status.md not found"
  echo "status-loop-metrics (#848): $fails assertion(s) failed."
  exit 1
fi
ALL="$(cat "$CMD")"

# Section 6 body: from its heading up to the next "## " heading.
SEC="$(awk '/^### 6\. Loop metrics/{on=1; print; next} on && /^## /{exit} on{print}' "$CMD")"
# Dashboard shape: the fenced text block under "## Output format".
SHAPE="$(awk '/^## Output format/{o=1} o && /^```text/{b=1; next} b && /^```/{exit} b{print}' "$CMD")"
# Decision rules section.
RULES="$(awk '/^## Decision rules/{on=1; next} on && /^## /{exit} on{print}' "$CMD")"

echo "Group 1 — allowed-tools"
FM="$(grep '^allowed-tools:' "$CMD")"
has "1: allowed-tools grants Bash(atelier-loop-metrics:*)" "Bash(atelier-loop-metrics:*)" "$FM"
lacks "1: no gh project grant in allowed-tools" "gh project" "$FM"
lacks "1: no gh pr merge / create write grant" "gh pr merge" "$FM"

echo "Group 2 — section 6 Loop metrics"
[ -n "$SEC" ] && pass "2: section '### 6. Loop metrics' present" || fail "2: section '### 6. Loop metrics' missing"
has "2: runs the helper with --worktree and --blocked" "atelier-loop-metrics --worktree" "$SEC"
has "2: helper run once" "**once**" "$SEC"
has "2: reuses section 2 worktrees (no second git wt list)" "no second \`git wt list\`" "$SEC"
has "2: blocked count comes from section 4" "section 4" "$SEC"
has "2: output used verbatim, at most 5 lines, window in heading" "at most 5 lines, window in the heading" "$SEC"

echo "Group 3 — no board listing"
has "3: never lists the board / gh project" "Never** list the board or run any \`gh project" "$SEC"
has "3: no atelier-project-cache refresh in this section" "atelier-project-cache" "$SEC"
has "3: decision rule repeats the no-board rule" "never lists the board: no \`gh project\` call" "$RULES"

echo "Group 4 — output block placed last"
has "4: block heading carries the window" "▶ Loop metrics (last <N> days, <M> task PRs)" "$SHAPE"
last_hdr="$(printf '%s\n' "$SHAPE" | grep '^▶' | tail -n 1)"
case "$last_hdr" in "▶ Loop metrics"*) pass "4: ▶ Loop metrics is the last block of the dashboard" ;; *) fail "4: last block is '$last_hdr'" ;; esac
orph="$(printf '%s\n' "$SHAPE" | grep -n '^▶ Orphans' | cut -d: -f1)"
lm="$(printf '%s\n' "$SHAPE" | grep -n '^▶ Loop metrics' | cut -d: -f1)"
if [ -n "$orph" ] && [ -n "$lm" ] && [ "$lm" -gt "$orph" ]; then pass "4: Loop metrics comes after Orphans"; else fail "4: ordering vs Orphans (orph=$orph lm=$lm)"; fi
has "4: shows median and p90 with max fallback" "median <dur> · p90 <dur>   (max when fewer than 5 PRs)" "$SHAPE"
has "4: shows auto vs operator with inferred guardrail" "(inferred)" "$SHAPE"
has "4: shows request-changes cycles" "request-changes/PR" "$SHAPE"
has "4: shows in-flight attempts n/6 and blocked" "attempts <n>/6 · blocked: <N>" "$SHAPE"
has "4: always shown, no cost/token metric" "always shown, placed last; no cost/token metric" "$SHAPE"

echo "Group 5 — degrade rule"
has "5: helper failure renders an unavailable line" "Loop metrics: <unavailable — gh auth status?>" "$RULES"
has "5: dashboard is never aborted" "never abort it" "$RULES"

echo "Group 6 — read-only guard intact"
has "6: read-only guard phrase still present" "This is **read-only** — never modify any file or perform a git/gh write." "$ALL"

echo ""
if [ "$fails" -eq 0 ]; then
  echo "status-loop-metrics (#848): ALL PASS"
  exit 0
fi
echo "status-loop-metrics (#848): $fails assertion(s) failed."
exit 1

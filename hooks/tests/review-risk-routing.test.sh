#!/usr/bin/env bash
#
# Regression test for #851 — reviewer depth routed by PR risk class.
#
# Asserts the prose contract in agents/reviewer.md, agents/task-orchestrator.md
# and PLAN.md: the orchestrator computes `risk_class` (atelier-pr-risk) before
# every reviewer dispatch, the reviewer takes the stricter of the brief class
# and its own run, missing/invalid/off means medium, and no class relaxes a
# guardrail, the origin check, the approval mode, the confidence rule, or the
# v1 verdict block.
#
# Hermetic: greps committed files only; no network.
#
# Run:  hooks/tests/review-risk-routing.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
ORCH="$REPO_ROOT/agents/task-orchestrator.md"
REVIEWER="$REPO_ROOT/agents/reviewer.md"
PLAN="$REPO_ROOT/PLAN.md"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

chk() {
  local file="$1" pattern="$2" label="$3"
  if grep -qF -- "$pattern" "$file" 2>/dev/null; then pass "$label"; else fail "$label — '$pattern' not found in $file"; fi
}

# Text of the "Review depth by risk class" section (up to the next ## heading).
SECTION="$(awk '/^## Review depth by risk class/{f=1;next} /^## /{f=0} f' "$REVIEWER" 2>/dev/null)"
chk_sec() {
  if grep -qF -- "$1" <<<"$SECTION"; then pass "$2"; else fail "$2 — '$1' not in section"; fi
}

# --- reviewer.md ---
chk "$REVIEWER" '## Review depth by risk class' "reviewer: section present"
[ -n "$SECTION" ] && pass "reviewer: section non-empty" || fail "reviewer: section empty"
chk_sec '**`low`:**' "reviewer: low class defined"
chk_sec '**`medium`:**' "reviewer: medium class defined"
chk_sec '**`high`:**' "reviewer: high class defined"
chk_sec 'Missing, invalid or routing off means `medium`' "reviewer: missing/invalid/off means medium"
chk_sec 'stricter of the brief value and your own run' "reviewer: stricter-of-two rule"
chk_sec '`low` applies only when both' "reviewer: low only when both say low"
chk_sec '`## Security / permissions`' "reviewer: high requires Security / permissions section"
chk_sec 'is not complete and is not posted' "reviewer: high without section is not posted"
chk_sec 'the 80 confidence rule' "reviewer: never-reduced list keeps >=80 confidence rule"
chk_sec 'every Hard refusal' "reviewer: never-reduced list keeps Hard refusals"
chk_sec 'reviewRouting` absent or disabled on the base' "reviewer: routing off defined as absent/disabled on base"
chk_sec 'the checklist above, unchanged' "reviewer: medium is today's checklist"
chk_sec 'reduced checklist' "reviewer: low is a reduced checklist"
chk_sec 'Never reduced at any class' "reviewer: never-reduced list present"
chk_sec 'Auto-merge guardrails' "reviewer: low keeps guardrails"
chk_sec '`atelier-pr-size-check`' "reviewer: low keeps size check"
chk_sec '`atelier-pr-origin`' "reviewer: low keeps origin check"
chk_sec '`atelier-reviewer-mode`' "reviewer: low keeps mode resolution"
chk_sec 'operator-only-phrase self-check' "reviewer: low keeps phrase self-check"
chk_sec 'publish your verdict in the resolved `reviewerApprovalMode`' "reviewer: low still publishes verdict"
chk "$REVIEWER" 'optional `risk_class' "reviewer: Inputs documents risk_class"
chk "$REVIEWER" '**Risk class:** <class> (source: brief | own run | default)' "reviewer: report carries Risk class line"
chk "$REVIEWER" 'Security / permissions (high only)' "reviewer: checklist row for Security / permissions"
chk "$REVIEWER" 'Never** let `risk_class`' "reviewer: Hard refusal on relaxing via risk_class"

# v1 verdict block unchanged: exactly Decision / Head / Auto-merge.
VBLOCK="$(awk '/^<!-- atelier-reviewer-verdict\/v1 -->/{f=1;next} f&&/^```$/{n++; if(n==2) exit; next} f&&n==1' "$REVIEWER")"
EXPECT=$'Decision: approve | request-changes\nHead: <40-hex head sha diffed>\nAuto-merge: yes | no — <comma-separated blockers>'
if [ "$VBLOCK" = "$EXPECT" ]; then pass "reviewer: v1 verdict block unchanged"; else fail "reviewer: v1 verdict block changed: $VBLOCK"; fi

if grep -qx -- 'model: opus' <<<"$(sed -n '1,40p' "$REVIEWER")"; then pass "reviewer: frontmatter model: opus"; else fail "reviewer: frontmatter model is not opus"; fi

# --- task-orchestrator.md ---
chk "$ORCH" 'Risk class for the `reviewer` brief' "orchestrator: step 6 risk-class rule present"
chk "$ORCH" 'atelier-pr-risk' "orchestrator: runs atelier-pr-risk"
chk "$ORCH" 'risk_class: <low|medium|high>' "orchestrator: passes risk_class in the reviewer brief"
chk "$ORCH" 'routing off' "orchestrator: routing off handled"
chk "$ORCH" 'A missing or invalid class is `medium`' "orchestrator: missing/invalid means medium"
chk "$ORCH" "the helper's own fail-closed \`high\` is passed through" "orchestrator: fail-closed high passed through"
chk "$ORCH" 'Recompute `risk_class`' "orchestrator: review-fix Step 5 recomputes"
chk "$ORCH" 'never reuse the first-pass class' "orchestrator: no reuse of first-pass class"
# Each dispatch site must carry the rule on its own line (not just somewhere).
site() {
  local marker="$1" label="$2" line
  line="$(grep -F -- "$marker" "$ORCH" | grep -F -- 'Risk class for the `reviewer` brief' | head -n1)"
  if [ -n "$line" ] && grep -qF -- 'risk_class' <<<"$line"; then pass "orchestrator: $label"; else fail "orchestrator: $label — no line with '$marker' + risk rule"; fi
}
site '**Open-PR re-entry.**' "non-task/open-PR re-entry computes risk_class"
site 'resume_mode: pr-open' "pr-open resume computes risk_class"
site '**Step 5 — Re-dispatch `reviewer`' "review-fix Step 5 computes risk_class"
chk "$ORCH" 'on the new head, because the fix commit changed the diff' "orchestrator: Step 5 recomputed on new head"
chk "$ORCH" 'Before every `reviewer` dispatch' "orchestrator: before every reviewer dispatch"
chk "$ORCH" '`reviewRouting.enabled` absent or false on the base' "orchestrator: routing off = absent/false on base"
chk "$ORCH" 'never `low`' "orchestrator: missing/invalid never low"
chk "$ORCH" 'it never changes a guardrail, the origin check or the approval mode' "orchestrator: class never changes guardrail/origin/mode"
n="$(grep -cF 'Risk class for the `reviewer` brief' "$ORCH")"
if [ "$n" -ge 4 ]; then pass "orchestrator: rule defined once and referenced at >=3 other sites ($n)"; else fail "orchestrator: expected >=4 mentions, got $n"; fi

# --- PLAN.md ---
chk "$PLAN" 'Review depth follows the `atelier-pr-risk` class' "PLAN §6: routing mentioned"
chk "$PLAN" 'a missing class or routing off means `medium`, and depth never changes any guardrail' "PLAN §6: default medium, no guardrail change"
chk "$PLAN" '§ Review depth by risk class' "PLAN §6: links reviewer section"
chk "$PLAN" 'depth routed by PR risk class (stays on Opus)' "PLAN §7: reviewer row"

if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "FAILED: $fails assertion(s)"; exit 1

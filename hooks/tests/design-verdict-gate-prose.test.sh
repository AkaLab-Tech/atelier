#!/usr/bin/env bash
# shellcheck disable=SC2016
# Prose test for #873: guardrail 2 additionally requires the design-reviewer verdict when
# autoMerge.designReview says so; babysit-prs counts a missing/stale one as unreviewed;
# the policy docs mention the two-verdict rule.
# Exit: 0 = all passed, 1 = at least one failed.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAILN=0
has() { # file pattern label
  if grep -qE -- "$2" "$ROOT/$1"; then PASS=$((PASS+1)); echo "  PASS: $3"; else FAILN=$((FAILN+1)); echo "  FAIL: $3"; fi
}
S=skills/auto-merge/SKILL.md
B=commands/babysit-prs.md

has "$S" 'atelier-reviewer-mode <project-root> --base origin/<base> --design' "skill: policy resolved via atelier-reviewer-mode --design"
has "$S" 'atelier-review-verdict <owner/repo> <NN> --design' "skill: calls atelier-review-verdict --design"
has "$S" 'must return `approve` \*\*with the same `sha`\*\* as the correctness verdict' "skill: design approve on the same sha as correctness"
has "$S" 'held: design review verdict is <verdict>; expected approve' "skill: hold on non-approve verdict"
has "$S" 'held: design review sha mismatch' "skill: hold on sha mismatch"
has "$S" 'held: design review policy invalid' "skill: hold on invalid policy"
has "$S" 'held: design review verdict unreadable' "skill: hold on unreadable verdict"
has "$S" 'held: risk classification unavailable \(<reason>\)' "skill: unavailable class holds"
has "$S" 'a size waiver or a protected-paths approval never stands in for it' "skill: waiver/approval never stand in"
has "$S" 'never relaxes any other guardrail' "skill: never relaxes another guardrail"
has "$S" '`off` → nothing more: guardrail 2 is exactly the correctness check above' "skill: off leaves the gate unchanged"
has "$S" '`high` → required when the PR class is `high`' "skill: high policy requires class high"
has "$S" '`medium` → required when the class is `medium` or `high`' "skill: medium policy requires medium/high"
has "$S" '`always` → the design verdict is required' "skill: always requires it"
has "$S" 'With `reviewRouting` off every PR is `medium`, so `high` never requires' "skill: routing off makes high a no-op"
has "$S" 'never the PR head' "skill: policy read from base, not the PR head"
has "$S" 'atelier-design-verdict/v1' "skill: names the design verdict marker"

# the design block follows the correctness check and precedes guardrail 3
d=$(grep -nE 'Design review \(second verdict' "$ROOT/$S" | head -1 | cut -d: -f1)
g3=$(grep -nE '^\*\*Guardrail 3' "$ROOT/$S" | head -1 | cut -d: -f1)
if [ -n "$d" ] && { [ -z "$g3" ] || [ "$d" -lt "$g3" ]; }; then PASS=$((PASS+1)); echo "  PASS: skill: design block sits within guardrail 2"; else FAILN=$((FAILN+1)); echo "  FAIL: skill: design block placement (d=$d g3=$g3)"; fi

has "$B" 'atelier-reviewer-mode <project-root> --base origin/<base> --design' "babysit: resolves policy via --design"
has "$B" 'atelier-review-verdict <owner/repo> <NN> --design' "babysit: calls atelier-review-verdict --design"
has "$B" '`approve` on the same `sha` as the correctness verdict → guardrail passes' "babysit: approve on same sha passes"
has "$B" '`none` or `stale`, or `approve` on a different sha → \*\*unreviewed\*\*' "babysit: missing/stale/other-sha design verdict is unreviewed"
has "$B" 'actionable' "babysit: unreviewed is actionable"
has "$B" '`request-changes` → \*\*needs-fix\*\*' "babysit: design request-changes is needs-fix"
has "$B" 'invalid policy or an unavailable classification → `waiting`' "babysit: invalid policy / unavailable class is waiting, never a pass"

has PLAN.md 'design-reviewer' "PLAN.md: names design-reviewer"
has PLAN.md 'atelier-review-verdict --design' "PLAN.md: gate reads atelier-review-verdict --design"
has PLAN.md 'same sha as the correctness verdict' "PLAN.md: two-verdict same-sha rule"
has CLAUDE.md 'design-reviewer' "CLAUDE.md: names design-reviewer"
has CLAUDE.md 'autoMerge\.designReview' "CLAUDE.md: names autoMerge.designReview"
has CLAUDE.md 'same sha as the correctness verdict' "CLAUDE.md: same-sha rule"
has CLAUDE.md 'no size waiver or protected-paths approval stands in for it' "CLAUDE.md: no waiver stands in"
has operator-rules.md 'design-reviewer' "operator-rules.md: names design-reviewer"
has operator-rules.md 'autoMerge\.designReview' "operator-rules.md: names autoMerge.designReview"
has operator-rules.md 'design verdict is `approve` on the same sha' "operator-rules.md: same-sha rule"
has operator-rules.md 'size waiver or protected-paths approval never' "operator-rules.md: no waiver stands in"
has docs/operator-guide.md 'Design review \(second reviewer\)' "operator-guide: design review section"
has docs/operator-guide.md 'off by default' "operator-guide: off by default"
has docs/operator-guide.md 'designReview' "operator-guide: names designReview"
has docs/operator-guide.md 'same\*\* version' "operator-guide: same-version rule"
has docs/operator-guide.md 'never replace it' "operator-guide: waiver/approval never replace it"
has docs/operator-guide.md 'agents/design-reviewer\.md' "operator-guide: design-reviewer in the atelier high-risk list"

echo
echo "design-verdict-gate-prose: $PASS passed, $FAILN failed"
if [ "$FAILN" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "FAILED: $FAILN assertion(s)"; exit 1

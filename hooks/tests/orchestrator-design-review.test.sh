#!/usr/bin/env bash
#
# Regression test for #872 (#847c) — task-orchestrator dispatches the
# correctness `reviewer` and `atelier:design-reviewer` in parallel when the
# design requirement resolves to required.
#
# Prose assertions against agents/task-orchestrator.md only; hermetic (no
# network, no temp files). Each assertion is scoped to the line that owns the
# contract (the "Design review" bullet, the dispatch-site lines, ...), so a
# stray mention elsewhere cannot satisfy it.
#
# Run:  hooks/tests/orchestrator-design-review.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

# shellcheck disable=SC2016  # backticks in fixed-string patterns are literal
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ORCH="$REPO_ROOT/agents/task-orchestrator.md"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }


# chk <text> <fixed-string> <label>
chk() {
  if grep -qF -- "$2" <<<"$1"; then
    pass "$3"
  else
    fail "$3 — token '$2' not found"
  fi
}

if [ ! -f "$ORCH" ]; then
  fail "agents/task-orchestrator.md missing"
  echo "orchestrator-design-review (#872): $fails assertion(s) failed."
  exit 1
fi

DESIGN="$(grep -F -- '- **Design review (`design_required`)' "$ORCH" | head -n1)"
RISK="$(grep -F -- '- **Risk class for the `reviewer` brief (`risk_class`).**' "$ORCH" | head -n1)"

# --- Resolution next to risk_class, fail closed ----------------------------
if [ -n "$DESIGN" ]; then pass "Design review bullet present"; else fail "Design review bullet missing"; fi
if [ -n "$RISK" ]; then pass "risk_class bullet present"; else fail "risk_class bullet missing"; fi

risk_n="$(grep -n -F -- '- **Risk class for the `reviewer` brief (`risk_class`).**' "$ORCH" | head -n1 | cut -d: -f1)"
design_n="$(grep -n -F -- '- **Design review (`design_required`)' "$ORCH" | head -n1 | cut -d: -f1)"
if [ -n "$risk_n" ] && [ -n "$design_n" ] && [ "$design_n" -eq $((risk_n + 1)) ]; then
  pass "Design review bullet sits directly after the risk_class bullet"
else
  fail "Design review bullet is not directly after the risk_class bullet (risk=$risk_n design=$design_n)"
fi

chk "$DESIGN" 'atelier-reviewer-mode <main-checkout> --base origin/<base> --design' "resolves via atelier-reviewer-mode ... --design"
chk "$DESIGN" 'autoMerge.designReview' "reads autoMerge.designReview"
chk "$DESIGN" 'invalid-mode:<v>' "names the invalid-mode:<v> output"
chk "$DESIGN" 'fails closed' "invalid/unresolved fails closed"
chk "$DESIGN" 'held: unknown autoMerge.designReview "<v>" — fix .atelier.json on <base>' "exact held message on fail-closed"
chk "$DESIGN" 'a missing helper' "missing helper fails closed"
chk "$DESIGN" 'budget-exempt, dispatching neither reviewer' "hold is budget-exempt and dispatches neither reviewer"

# --- Not required: reviewer only, unchanged --------------------------------
chk "$DESIGN" '**When not required, dispatch only `reviewer`, exactly as every site below describes: nothing else in this file changes.**' "not required -> only reviewer (regression sentence)"
for anchor in \
  'Risk class for the `reviewer` brief' \
  '**`reviewer`** (Opus, fresh context) posts the structured review' \
  'Re-dispatch `reviewer` (fresh context)' \
  'Do **not** pass prior findings' \
  'Never** feed prior reviewer findings to the `reviewer` agent on a re-dispatch'; do
  if grep -qF -- "$anchor" "$ORCH"; then pass "reviewer-only anchor kept: $anchor"; else fail "reviewer-only anchor missing: $anchor"; fi
done

# --- Parallel dispatch, facts only -----------------------------------------
chk "$DESIGN" 'dispatch `reviewer` **and** `atelier:design-reviewer` **in parallel** (two `Task` calls in one message)' "reviewer and atelier:design-reviewer in parallel"
chk "$DESIGN" 'each brief carrying only PR facts (repo, PR number, head sha, base, `risk_class`)' "briefs carry only PR facts"
chk "$DESIGN" "never the other's findings or any prior-cycle findings" "no cross-reviewer or prior findings"
chk "$DESIGN" 'never the design verdict marker string' "design verdict marker never in briefs"
chk "$DESIGN" 'COMMENTED review only' "design-reviewer posts COMMENTED only"

# --- Every dispatch site points at it --------------------------------------
FIRST="$(grep -F -- '- **`reviewer`** (Opus, fresh context) posts the structured review' "$ORCH" | head -n1)"
chk "$FIRST" '`design-reviewer` is dispatched alongside it in parallel on this first pass' "first pass dispatches both in parallel"

PROPEN="$(grep -F -- '`resume_mode: pr-open`' "$ORCH" | grep -F 'Re-enter at the `reviewer' | head -n1)"
chk "$PROPEN" 'resolving `design_required` (step 6, Design review' "pr-open re-entry resolves design_required"
chk "$PROPEN" 'dispatch `design-reviewer` in parallel' "pr-open re-entry dispatches design-reviewer in parallel"
chk "$PROPEN" 'the `APPROVED` shortcut does not apply' "pr-open APPROVED shortcut disabled when required"

NTP="$(grep -F -- '**Open-PR re-entry.**' "$ORCH" | head -n1)"
chk "$NTP" 'resolve `design_required` there too' "non-task-pr re-entry resolves design_required"
chk "$NTP" 'still dispatch both' "non-task-pr re-entry dispatches both when required"
chk "$NTP" 'the design verdict is separate from `reviewDecision`' "non-task-pr APPROVED shortcut not applied when required"

STEP5="$(grep -F -- '**Step 5 — Re-dispatch `reviewer` (fresh context).**' "$ORCH" | head -n1)"
chk "$STEP5" 're-dispatch **both** `reviewer` and `design-reviewer` in parallel, fresh-context, on every re-review' "review-fix Step 5 re-dispatches both on every re-review"
chk "$STEP5" 're-resolve it on this head' "Step 5 re-resolves design_required on the new head"
chk "$STEP5" "neither gets prior findings or the other's findings" "Step 5: no prior or cross findings"

PREFLIGHT="$(grep -F -- '- **Preflight before dispatch.**' "$ORCH" | head -n1)"
chk "$PREFLIGHT" '`reviewer` or `design-reviewer`' "preflight list includes design-reviewer"
chk "$PREFLIGHT" 'once before a parallel pair, not between the two' "preflight runs once per parallel pair"

# --- Combined decision ------------------------------------------------------
chk "$DESIGN" '`approve` only when both return `approve`' "approve only when both approve"
chk "$DESIGN" '`classifier-blocked` (reviewer only) and `mode-invalid` (either agent) stay terminal held states' "classifier-blocked / mode-invalid stay terminal"
chk "$DESIGN" 'win over any `request-changes`' "terminal states win over request-changes"
chk "$DESIGN" 'enters the Review-fix loop **once** with the union of findings' "request-changes enters one cycle with the union"
chk "$DESIGN" 'each tagged `[correctness]` (from `reviewer`) or `[design]` (from `design-reviewer`)' "findings tagged [correctness] / [design]"
chk "$DESIGN" 'the CI wait starts only on the combined `approve`' "CI wait only after combined approve"

MODEINV="$(grep -F -- 'When `reviewer` returned `mode-invalid`' "$ORCH" | head -n1)"
chk "$MODEINV" '`design-reviewer` did' "step 8: design-reviewer mode-invalid is terminal"
chk "$MODEINV" 'no Review-fix loop' "step 8: mode-invalid enters no loop"

RC="$(grep -F -- 'When `reviewer` returned `request-changes`' "$ORCH" | head -n1)"
chk "$RC" 'either reviewer did' "step 8: either reviewer's request-changes enters the loop"

APPROVE="$(grep -F -- '`approve` → fall through to the orchestrator' "$ORCH" | head -n1)"
chk "$APPROVE" 'only when both approve' "loop approve path requires both"

CYCLE="$(grep -F -- 'union of both reviewers' "$ORCH" | head -n1)"
chk "$CYCLE" 'each tagged `[correctness]` or `[design]`' "loop Step 2 briefing carries the tagged union"

# --- Structural design findings ---------------------------------------------
STRUCT="$(grep -F -- 'With `design_required`, `[design]` findings are triaged too' "$ORCH" | head -n1)"
chk "$STRUCT" 'contradicts PLAN.md or needs a product decision is structural' "structural design findings defined"
chk "$STRUCT" 'goes to the operator directly, without consuming a cycle' "structural design findings go to operator, no cycle"
chk "$STRUCT" 'conventions, reuse, naming, placement or fit are code-addressable' "other design findings are code-addressable"

# --- Lessons and conflict ----------------------------------------------------
LESS="$(grep -F -- '**Step 7 — Distill lessons.**' "$ORCH" | head -n1)"
chk "$LESS" 'code-addressable `[design]` findings when `design_required`' "design findings feed Lessons"

OSC="$(grep -F -- 'Loop may have oscillated' "$ORCH" | head -n1)"
chk "$OSC" 'name cross-reviewer conflict when the `[correctness]` and `[design]` findings contradict each other' "cross-reviewer conflict named on exhaustion"

# --- Never rules ------------------------------------------------------------
NEVER="$(grep -F -- '- **Never** feed prior reviewer findings to the `reviewer` agent' "$ORCH" | head -n1)"
chk "$NEVER" 'The same holds for `design-reviewer`, and neither reviewer ever receives the other'"'"'s findings.' "never-rule covers design-reviewer and cross findings"

# --- Refused design-reviewer dispatch (hook-changed-input, classifier) ------
REISSUE="$(grep -F -- 'a hook changed this call'"'"'s input`: re-issue the call **once**' "$ORCH" | head -n1)"
chk "$REISSUE" '`reviewer` or `design-reviewer` is refused with text containing' "re-issue bullet lists design-reviewer"
chk "$REISSUE" 'In a parallel `reviewer` + `design-reviewer` pair, each refused call is re-issued once on its own; the accepted one is not re-dispatched.' "parallel pair: each refused call re-issued once, accepted one not re-dispatched"
chk "$REISSUE" 'never a second automatic re-issue' "re-issue is never repeated"

SECOND="$(grep -F -- 'is refused again with text containing' "$ORCH" | head -n1)"
chk "$SECOND" '`reviewer` or `design-reviewer` is refused again' "second-refusal bullet lists design-reviewer"
chk "$SECOND" '**terminal held state** — budget-exempt' "second refusal is a budget-exempt terminal hold"
chk "$SECOND" 'held: <specialist> dispatch refused — plugin hook <plugin_key> rewrites Agent input (hook-changed-input) — <task-id>' "second refusal surfaces the exact held message"

CLASSIFIER="$(grep -F -- 'When the classifier blocks a dispatch' "$ORCH" | head -n1)"
chk "$CLASSIFIER" 'a denied `reviewer` / `design-reviewer` / `auto-merge` dispatch' "classifier-denied rule covers design-reviewer dispatch"
chk "$CLASSIFIER" 'return `held` with the PR number, head sha and the denial tag verbatim' "classifier-denied dispatch returns held with the tag"

echo ""
if [ "$fails" -eq 0 ]; then
  echo "orchestrator-design-review (#872): all assertions passed."
  exit 0
else
  echo "orchestrator-design-review (#872): $fails assertion(s) failed."
  exit 1
fi

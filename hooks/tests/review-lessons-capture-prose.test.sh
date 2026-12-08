#!/usr/bin/env bash
#
# Regression test for #854 — capture review lessons from chain reports.
#
# Asserts the prose contract: task-orchestrator emits a bounded, paraphrased
# `Lessons:` block (never recording it itself); /atelier:next-task §8 records it
# from the top-level session with `atelier-memory learn`; resume-task and
# babysit-prs point to that rule; operator-rules.md § Project memory has the bullet.
#
# Hermetic: committed files only, pure grep/awk. No pipe into `grep -q`.
#
# Run:  hooks/tests/review-lessons-capture-prose.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ORCH="$REPO_ROOT/agents/task-orchestrator.md"
NEXT="$REPO_ROOT/commands/next-task.md"
RESUME="$REPO_ROOT/commands/resume-task.md"
BABY="$REPO_ROOT/commands/babysit-prs.md"
RULES="$REPO_ROOT/operator-rules.md"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

chk_prose() {
  local file="$1" pattern="$2" label="$3"
  if grep -qF -- "$pattern" "$file" 2>/dev/null; then
    pass "$label"
  else
    fail "$label — token '$pattern' not found in $file"
  fi
}

# Output: every `- Lessons:` line is directly followed by a `- Live sub-agents:` line (both variants).
lessons_n="$(grep -c '^- Lessons:' "$ORCH")"
pairs="$(awk '/^- Lessons:/ { l=NR } /^- Live sub-agents:/ { if (l && NR==l+1) n++ } END { print n+0 }' "$ORCH")"
if [ "$lessons_n" -eq 2 ] && [ "$pairs" -eq 2 ]; then
  pass "task-orchestrator: Output has Lessons: before Live sub-agents: in both report variants"
else
  fail "task-orchestrator: expected 2 Lessons: lines each directly before Live sub-agents: (found $lessons_n, paired $pairs)"
fi

chk_prose "$ORCH" 'Step 7 — Distill lessons' "task-orchestrator: Review-fix loop has Step 7 — Distill lessons"
chk_prose "$ORCH" 'on the `reviewFix.enabled: false` surface-and-stop path' "task-orchestrator: Step 7 covers the fix-disabled stop"
chk_prose "$ORCH" 'structural findings are never lessons' "task-orchestrator: structural findings never become lessons"
chk_prose "$ORCH" 'one `Lessons:` line per distinct failing check (category `ci`)' "task-orchestrator: terminal CI failure yields one ci lesson per failing check"
chk_prose "$ORCH" 'at most 3 lines' "task-orchestrator: Lessons block is capped at 3 lines"
chk_prose "$ORCH" 'test-coverage' "task-orchestrator: category enum includes test-coverage"
chk_prose "$ORCH" '**Never** run `atelier-memory learn`' "task-orchestrator: decision rule — never run atelier-memory learn yourself"
chk_prose "$ORCH" '**Never** copy reviewer or CI text verbatim into `Lessons:`' "task-orchestrator: decision rule — paraphrase, never verbatim"
chk_prose "$ORCH" 'code-addressable findings and CI failures only' "task-orchestrator: decision rule — code-addressable findings and CI failures only"

chk_prose "$NEXT" '**Record review lessons.**' "next-task: §8 has Record review lessons"
chk_prose "$NEXT" '`atelier-memory learn --project' "next-task: records with atelier-memory learn"
chk_prose "$NEXT" '`reviewLessons.enabled`' "next-task: checks reviewLessons.enabled"
chk_prose "$NEXT" 'at most 3 lines; `category` is one of `correctness`, `test-coverage`, `code-quality`, `security`, `ci`' "next-task: validates max 3 lines and the category enum"
chk_prose "$NEXT" '`signature` matches `^[a-z0-9][a-z0-9-]{0,63}$`' "next-task: validates the signature shape"
chk_prose "$NEXT" 'Drop malformed lines and note them' "next-task: malformed lines are dropped"
chk_prose "$NEXT" 'or the block is `Lessons: none` or missing, do nothing' "next-task: none or missing block does nothing"
chk_prose "$NEXT" 'the orchestrator and every other subagent never run `atelier-memory learn`' "next-task: only the top-level session records"
chk_prose "$NEXT" 'Exit 3 (refused' "next-task: exit 3 skips the line"
chk_prose "$NEXT" 'never blocks or alters the status line and asks the operator nothing' "next-task: recording never blocks, alters the status or prompts"
chk_prose "$NEXT" 'Lessons recorded: <n> (skipped <m>)' "next-task: prints the Lessons recorded line"

chk_prose "$RESUME" '`/atelier:next-task` §8 "Record review lessons"' "resume-task: points to next-task §8 Record review lessons"
chk_prose "$BABY" '`/atelier:next-task` §8 "Record review lessons"' "babysit-prs: points to next-task §8 Record review lessons"
chk_prose "$BABY" 'Lessons:      <n> recorded' "babysit-prs: per-pass report carries the lessons count"

chk_prose "$RULES" '**Review lessons (#854).**' "operator-rules: Project memory has the review-lessons bullet"
chk_prose "$RULES" 'subagents never write them' "operator-rules: subagents never write lessons"
chk_prose "$RULES" '`close`, `learn`, `import`' "operator-rules: learn listed among top-level write subcommands"

echo ""
if [ "$fails" -eq 0 ]; then
  echo "review-lessons-capture-prose (#854): all assertions passed."
  exit 0
else
  echo "review-lessons-capture-prose (#854): $fails assertion(s) failed."
  exit 1
fi

chk_prose "$NEXT" 'contains none of the shell-active characters backtick' "next-task: paraphrase with shell-active characters is dropped"

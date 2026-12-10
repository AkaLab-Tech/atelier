#!/usr/bin/env bash
# shellcheck disable=SC2016
# Prose test for #886 (#883c): the protected-paths selector is wired into the auto-merge skill,
# babysit-prs, next-task, resume-task and the orchestrator (main session only, interactive only).
# Exit: 0 = all passed, 1 = at least one failed.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAILN=0
has() { # file pattern label
  if grep -qE -- "$2" "$ROOT/$1"; then PASS=$((PASS+1)); echo "  PASS: $3"; else FAILN=$((FAILN+1)); echo "  FAIL: $3"; fi
}
S=skills/auto-merge/SKILL.md
has $S 'atelier-size-waiver --kind protected-paths <owner/repo> <NN> --project <project-root>' "skill: guardrail 4 passes --project"
has $S '`source=review` or `source=selector`' "skill: guardrail 4 accepts both sources"
has $S 'both ways to approve' "skill: held line names both ways"
has $S 'answer the protected-paths selector' "skill: held line names the selector"
has $S 'Protected-paths-approval: selector at <time> on <sha>' "skill: selector audit line"
has $S '"kind":"protected-paths-approval","pr":<NN>,"sha":"<sha>","source":"<source>"' "skill: decisions.jsonl carries source"
has $S 'risk classification unavailable \(…\)` stays terminal: neither form clears it' "skill: risk-unavailable stays terminal"
has $S 'never asks the selector' "skill: never asks itself"

B=commands/babysit-prs.md
has $B 'atelier-size-waiver --kind protected-paths <owner/repo> <NN> --project <project root>' "babysit: guardrail 4 passes --project"
has $B 'protected-unapproved' "babysit: non-terminal protected-unapproved"
has $B '\*\*Protected-paths ask\*\*' "babysit: Protected-paths ask section"
has $B 'atelier-size-waiver --question --kind protected-paths <owner/repo> <NN> --project <project root> --lang' "babysit: question command"
has $B 'one\*\* `AskUserQuestion` call as two separate questions' "babysit: combined ask in one call"
has $B 'once per kind' "babysit: re-check once per kind"
has $B 'reviewDecision == "APPROVED"' "babysit: ask only when APPROVED"
has $B 'Never\*\* ask the protected-paths selector in non-interactive mode' "babysit: hard refusal"

for f in commands/next-task.md commands/resume-task.md; do
  has "$f" '\*\*Protected-paths ask after `held: forbidden path\(s\) in diff`' "$f: ask paragraph"
  has "$f" 'atelier-size-waiver --question --kind protected-paths' "$f: question command"
  has "$f" 'resume_mode: pr-open' "$f: pr-open re-dispatch"
  has "$f" 'protected-paths re-evaluation' "$f: caller tag"
  has "$f" 'source=selector' "$f: re-dispatch only on selector-valid"
  has "$f" 'Never\*\* ask the protected-paths selector in non-interactive mode' "$f: hard refusal"
done
has commands/next-task.md 'in one `AskUserQuestion` call as two separate questions' "next-task: combined ask"
has commands/resume-task.md 'Bash\(atelier-size-waiver:\*\)' "resume-task allows the helper"
has commands/resume-task.md 'no size-waiver ask' "resume-task: protected-paths ask only"
if grep -q 'never for protected paths' "$ROOT/commands/next-task.md"; then
  FAILN=$((FAILN+1)); echo "  FAIL: next-task: stale 'never for protected paths' wording"
else PASS=$((PASS+1)); echo "  PASS: next-task: stale wording removed"; fi

A=agents/task-orchestrator.md
has $A 'never asks the protected-paths selector' "orchestrator: never asks the selector"
has $A 'the protected-paths selector \(the calling command asks' "orchestrator: held report names the selector option"
# Non-interactive / sub-agent / risk-unavailable never-ask guards in every asking command.
for f in commands/babysit-prs.md commands/next-task.md commands/resume-task.md; do
  has "$f" 'non-interactive mode \(`--yes` / `-y` / `ATELIER_AUTO`\)' "$f: never ask under --yes/-y/ATELIER_AUTO"
  has "$f" 'sub-agent|subagent' "$f: never ask from a sub-agent"
  has "$f" 'risk classification unavailable' "$f: risk-unavailable never asks"
done
has $B 'the session is interactive \(no `--yes`/`-y`/`ATELIER_AUTO`\)' "babysit: ask condition interactive"
has $B '`task-orchestrator` and every chain agent never ask' "babysit: ask condition main session only"
has $B 'with its `sha` equal to the PR.s current head sha passes the guardrail' "babysit: selector sha equals current head"
has $B 'never dispatch a `protected-unapproved` PR unless the re-check returns `waiver=valid source=selector` on the current head sha' "babysit: dispatch only on valid selector at head sha"
for f in commands/next-task.md commands/resume-task.md; do
  has "$f" 're-dispatch only on `waiver=valid source=selector` with the current head sha' "$f: re-dispatch needs current head sha"
done
has $S '\*\*and\*\* its `sha` equals the sha recorded in guardrail #2 .* `--match-head-commit`' "skill: guardrail 4 sha equals pinned head"
has $S 'a sha mismatch' "skill: sha mismatch keeps the hold"
echo
echo "Results: $PASS passed, $FAILN failed"
[ "$FAILN" = 0 ]

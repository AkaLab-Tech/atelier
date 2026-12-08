#!/usr/bin/env bash
# shellcheck disable=SC2016
# Prose test for #850: risk-routed paths join guardrail 4 (hold for the protected-paths approval),
# fail closed, and are mirrored in the policy docs.
# Exit: 0 = all passed, 1 = at least one failed.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAILN=0
has() { # file pattern label
  if grep -qE -- "$2" "$ROOT/$1"; then PASS=$((PASS+1)); echo "  PASS: $3"; else FAILN=$((FAILN+1)); echo "  FAIL: $3"; fi
}
for f in skills/auto-merge/SKILL.md commands/babysit-prs.md; do
  has "$f" 'atelier-pr-risk <project-root> --base <base-branch> --pr <NN> --repo <owner/repo>' "$f: calls atelier-pr-risk"
  has "$f" 'risk classification unavailable' "$f: fail-closed hold"
  has "$f" 'risk: high' "$f: risk-tagged held entries"
  # risk step must come after the version-only exemption
  v=$(grep -nE 'package-json=version-only' "$ROOT/$f" | head -1 | cut -d: -f1)
  r=$(grep -nE 'atelier-pr-risk <project-root>' "$ROOT/$f" | head -1 | cut -d: -f1)
  if [ -n "$v" ] && [ -n "$r" ] && [ "$r" -gt "$v" ]; then PASS=$((PASS+1)); echo "  PASS: $f: risk paths added after the version-only exemption"; else FAILN=$((FAILN+1)); echo "  FAIL: $f: risk step order"; fi
done
has skills/auto-merge/SKILL.md 'never removes a static forbidden path and never satisfies guardrail 5' "skill: hard refusal"
has skills/auto-merge/SKILL.md 'risk_paths' "skill: decisions.jsonl risk_paths"
for f in skills/auto-merge/SKILL.md commands/babysit-prs.md; do
  has "$f" 'routing: off' "$f: routing-off output token (matches helper)"
  has "$f" 'reviewRouting|review routing' "$f: names review routing"
done
has skills/auto-merge/SKILL.md '\(risk-added paths carry a `\(risk\)` suffix\)' "skill: forbidden row (risk) suffix"
has skills/auto-merge/SKILL.md 'Protected-paths-approval:.*risk-added paths included' "skill: audit line includes risk paths"
has skills/auto-merge/SKILL.md 'decisions\.jsonl' "skill: decisions.jsonl entry"
has skills/auto-merge/SKILL.md 'protected-paths approval does not clear it' "skill: unavailable hold not cleared by approval"
# the helper really exposes the flags and tokens the prose pins
has scripts/atelier-pr-risk '--base\) ' "helper: --base flag"
has scripts/atelier-pr-risk '--pr\) ' "helper: --pr flag"
has scripts/atelier-pr-risk '--repo\) ' "helper: --repo flag"
has scripts/atelier-pr-risk 'echo "routing: off"' "helper: prints routing: off"
has agents/reviewer.md 'atelier-pr-risk' "reviewer.md mirror"
has agents/reviewer.md 'never write the approval phrase' "reviewer.md: never writes approval"
for f in PLAN.md operator-rules.md CLAUDE.md; do
  has "$f" 'atelier-pr-risk' "$f mirror"
  has "$f" 'reviewRouting\.enabled' "$f: opt-in via reviewRouting.enabled"
done
has docs/operator-guide.md 'reviewRouting' "operator-guide mirror"
has docs/operator-guide.md 'off by default' "operator-guide: off by default"
echo
echo "Results: $PASS passed, $FAILN failed"
[ "$FAILN" = 0 ]

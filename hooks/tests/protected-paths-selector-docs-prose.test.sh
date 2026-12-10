#!/usr/bin/env bash
# shellcheck disable=SC2016
# Prose test for #887 (#883d): the five documents that describe the protected-paths approval
# (PLAN.md, operator-rules.md, CLAUDE.md, docs/operator-guide.md, docs/troubleshooting.md) name
# both approval forms (PR review and selector), the opt-out key, the head-sha / exact-path-list
# binding, and the guardrail-separation phrases stay verbatim where they live today.
# Exit: 0 = all passed, 1 = at least one failed.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAILN=0
has() { # file pattern label
  if [ ! -f "$ROOT/$1" ]; then FAILN=$((FAILN+1)); echo "  FAIL: $3 (missing file $1)"; return; fi
  if grep -qE -- "$2" "$ROOT/$1"; then PASS=$((PASS+1)); echo "  PASS: $3"; else FAILN=$((FAILN+1)); echo "  FAIL: $3"; fi
}
count_ge() { # file fixed-string min label
  local n
  n="$(grep -oF -- "$2" "$ROOT/$1" 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${n:-0}" -ge "$3" ]; then PASS=$((PASS+1)); echo "  PASS: $4 ($n >= $3)"; else FAILN=$((FAILN+1)); echo "  FAIL: $4 (${n:-0} < $3)"; fi
}

# Both forms, scope, opt-out values and binding, in the three rule documents.
for f in PLAN.md operator-rules.md CLAUDE.md; do
  has "$f" 'protected-paths selector' "$f: names the selector form"
  has "$f" 'a review from a non-agent repo admin or maintainer' "$f: still names the review form"
  has "$f" 'autoMerge\.protectedPathsSelector' "$f: names the opt-out key"
  has "$f" 'all`? default \| `risk-only` \| `off`|`all` default \| `risk-only` \| `off`' "$f: lists all | risk-only | off"
  has "$f" 'head sha' "$f: binding names the head sha"
  has "$f" 'exact (held-path list|list of held paths)' "$f: binding names the exact held-path list"
done

# Guardrail separation phrases: three in PLAN.md section 6, three in operator-rules.md, one in CLAUDE.md.
count_ge PLAN.md 'never satisfies the size guardrail' 3 "PLAN.md: 'never satisfies the size guardrail'"
count_ge PLAN.md 'a size waiver never satisfies this one' 3 "PLAN.md: 'a size waiver never satisfies this one'"
count_ge operator-rules.md 'never satisfies the size guardrail' 3 "operator-rules.md: 'never satisfies the size guardrail'"
count_ge operator-rules.md 'a size waiver never satisfies this one' 3 "operator-rules.md: 'a size waiver never satisfies this one'"
count_ge CLAUDE.md 'never satisfies the size guardrail' 1 "CLAUDE.md: 'never satisfies the size guardrail'"
count_ge CLAUDE.md 'a size waiver never satisfies this one' 1 "CLAUDE.md: 'a size waiver never satisfies this one'"

# Rule documents: selector source is read by the helper, voided by a new push, risk-routing interplay.
has operator-rules.md 'atelier-size-waiver --kind protected-paths. with `source=selector`' "operator-rules.md: helper reports source=selector"
has operator-rules.md 'a new push or a changed list voids it' "operator-rules.md: new push or changed list voids it"
has operator-rules.md 'read only from the base' "operator-rules.md: opt-out read only from the base"
has operator-rules.md '`risk-only` the selector is offered only when no static path is held' "operator-rules.md: risk-only scope"
has PLAN.md 'Residual gap, protected-paths selector' "PLAN.md: section 3 residual-gap bullet"
has PLAN.md 'exact held-path list' "PLAN.md: residual-gap bullet states the binding"
has PLAN.md 'read from the base' "PLAN.md: residual-gap bullet says opt-out read from the base"

# Operator guide: both forms, scope, opt-out, binding.
G=docs/operator-guide.md
has $G 'there are two ways to say so' "guide: two ways"
has $G 'Easiest: answer the selector' "guide: selector form"
has $G 'Alternative: a review on GitHub' "guide: review form"
has $G 'Yes, approve these protected paths' "guide: affirmative label"
has $G 'exactly the listed paths at the current commit' "guide: binding to path list and commit"
has $G 'never waives the size limit' "guide: selector never waives the size limit"
has $G 'autoMerge\.protectedPathsSelector' "guide: opt-out key"
has $G '"all"` \(default\), `"risk-only"`.*`"off"`' "guide: opt-out values"
has $G 'source=review. or .source=selector' "guide: helper output source field"
has $G 'protectedPathsSelector. to .\"off\". if you want the GitHub review to be the only route' "guide: residual risk points to off"

# Troubleshooting: selector entry.
T=docs/troubleshooting.md
has $T '### Selector approval not honoured' "troubleshooting: entry heading"
has $T 'atelier-size-waiver --kind protected-paths --project \. <owner/repo> <NN>' "troubleshooting: check command"
has $T 'Stale sha' "troubleshooting: stale sha cause"
has $T 'Changed path list' "troubleshooting: changed list cause"
has $T 'bound to the exact list' "troubleshooting: exact list binding"
has $T 'protectedPathsSelector. on the base branch is .off. \(or unreadable or unknown, which counts as off\)' "troubleshooting: opt-out, unknown counts as off"
has $T 'risk-only. while a package, lockfile, Docker or workflow file is held' "troubleshooting: risk-only scope"
has $T 'use the GitHub review instead' "troubleshooting: review form as fallback"

echo
echo "Results: $PASS passed, $FAILN failed"
[ "$FAILN" = 0 ]

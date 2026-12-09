#!/usr/bin/env bash
#
# Lock test for #852 — atelier's own `.atelier.json` keeps risk routing enabled
# with the agreed high-risk list, and that list really classifies as `high`
# through scripts/atelier-pr-risk.
#
# Assertion groups:
#   1 — `.atelier.json` parses.
#   2 — `reviewRouting.enabled` is true.
#   3 — every one of the 11 agreed paths (10 + #873 agents/design-reviewer.md) is in `reviewRouting.high`.
#   4 — behaviour: in a throwaway git repo whose base commit carries this
#       config, one sample file per high-risk entry classifies `high`, and a
#       docs-only change does not.
#   5 — #878: `reviewRouting.highExemptIfAdded` is exactly ["hooks/tests/**"];
#       against the real config a newly ADDED hooks/tests/ file is floored at
#       `medium` (not high, not low), while a modified or deleted existing one,
#       and an added hooks/foo.sh, stay `high`.
#
# Hermetic: reads committed files plus one `mktemp -d` repo removed by an EXIT
# trap. No network, no `gh`.
#
# Run:  hooks/tests/review-routing-self-config.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="${ATELIER_TEST_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
ATELIER_JSON="$REPO_ROOT/.atelier.json"
RISK="$REPO_ROOT/scripts/atelier-pr-risk"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# entry|sample file that the entry must classify as high
cases=(
  'hooks/**|hooks/foo.sh'
  'templates/settings.template.json|templates/settings.template.json'
  'install.sh|install.sh'
  'bootstrap.sh|bootstrap.sh'
  'skills/auto-merge/**|skills/auto-merge/SKILL.md'
  'scripts/atelier-pr-size-check|scripts/atelier-pr-size-check'
  'scripts/atelier-size-waiver|scripts/atelier-size-waiver'
  'scripts/atelier-review-verdict|scripts/atelier-review-verdict'
  'agents/reviewer.md|agents/reviewer.md'
  'agents/design-reviewer.md|agents/design-reviewer.md'
  '.atelier.json|.atelier.json'
)

echo "== 1: .atelier.json parses =="
if python3 -m json.tool "$ATELIER_JSON" >/dev/null 2>&1; then
  pass ".atelier.json is valid JSON"
else
  fail ".atelier.json is not valid JSON"
fi

echo "== 2: routing enabled =="
enabled="$(jq -r '.reviewRouting.enabled | if . == null then "absent" else tostring end' "$ATELIER_JSON" 2>/dev/null)"
if [ "$enabled" = "true" ]; then
  pass "reviewRouting.enabled is true"
else
  fail "reviewRouting.enabled is '$enabled', expected true"
fi

echo "== 3: the 11 agreed high-risk paths are listed =="
for c in "${cases[@]}"; do
  entry="${c%%|*}"
  if jq -e --arg e "$entry" '(.reviewRouting.high // []) | index($e) != null' "$ATELIER_JSON" >/dev/null 2>&1; then
    pass "high list has $entry"
  else
    fail "high list is missing $entry"
  fi
done

echo "== 4: behaviour through atelier-pr-risk =="
repo="$tmp/repo"
git init -q "$repo"
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name t
git -C "$repo" config commit.gpgsign false
cp "$ATELIER_JSON" "$repo/.atelier.json"
printf 'x\n' >"$repo/README.md"
mkdir -p "$repo/hooks/tests"
printf 'old\n' >"$repo/hooks/tests/x.test.sh"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
git -C "$repo" branch -M main

classify_branch() {
  # $1 = branch name, $2 = file to change on it
  git -C "$repo" checkout -q -b "$1" main
  mkdir -p "$repo/$(dirname "$2")"
  printf '%s\n' "$1" >"$repo/$2"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "change $2"
  "$RISK" "$repo" --base main --branch "$1" 2>/dev/null | head -n 1
  git -C "$repo" checkout -q main
}

i=0
for c in "${cases[@]}"; do
  i=$((i + 1))
  sample="${c#*|}"
  got="$(classify_branch "case$i" "$sample")"
  if [ "$got" = "high" ]; then
    pass "$sample classifies high"
  else
    fail "$sample classified '$got', expected high"
  fi
done

got="$(classify_branch docsonly docs/quickstart.md)"
if [ "$got" = "low" ]; then
  pass "docs/quickstart.md is not high (low)"
else
  fail "docs/quickstart.md classified '$got', expected low"
fi

echo "== 5: highExemptIfAdded (#878) =="
exempt="$(jq -c '.reviewRouting.highExemptIfAdded' "$ATELIER_JSON" 2>/dev/null)"
if [ "$exempt" = '["hooks/tests/**"]' ]; then
  pass "highExemptIfAdded is [\"hooks/tests/**\"]"
else
  fail "highExemptIfAdded is '$exempt', expected [\"hooks/tests/**\"]"
fi

got="$(classify_branch addtest hooks/tests/new.test.sh)"
if [ "$got" = "medium" ]; then
  pass "added hooks/tests/new.test.sh classifies medium"
else
  fail "added hooks/tests/new.test.sh classified '$got', expected medium"
fi

got="$(classify_branch modtest hooks/tests/x.test.sh)"
if [ "$got" = "high" ]; then
  pass "modified existing hooks/tests/x.test.sh classifies high"
else
  fail "modified existing hooks/tests/x.test.sh classified '$got', expected high"
fi

git -C "$repo" checkout -q -b deltest main
git -C "$repo" rm -q hooks/tests/x.test.sh
git -C "$repo" commit -q -m "delete x.test.sh"
got="$("$RISK" "$repo" --base main --branch deltest 2>/dev/null | head -n 1)"
git -C "$repo" checkout -q main
if [ "$got" = "high" ]; then
  pass "deleted existing hooks/tests/x.test.sh classifies high"
else
  fail "deleted existing hooks/tests/x.test.sh classified '$got', expected high"
fi

got="$(classify_branch addhook hooks/foo2.sh)"
if [ "$got" = "high" ]; then
  pass "added hooks/foo2.sh classifies high"
else
  fail "added hooks/foo2.sh classified '$got', expected high"
fi

echo "== 6: #873 autoMerge.designReview =="
dr="$(jq -r '.autoMerge.designReview // "absent"' "$ATELIER_JSON" 2>/dev/null)"
if [ "$dr" = "high" ]; then
  pass "autoMerge.designReview is \"high\""
else
  fail "autoMerge.designReview is '$dr', expected \"high\""
fi
rm_=$(jq -r '.autoMerge.reviewerApprovalMode // "absent"' "$ATELIER_JSON" 2>/dev/null)
if [ "$rm_" = "approve" ]; then
  pass "autoMerge.reviewerApprovalMode stays \"approve\""
else
  fail "autoMerge.reviewerApprovalMode is '$rm_', expected \"approve\""
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "ALL PASS"
  exit 0
fi
echo "FAILED: $fails assertion(s)"
exit 1

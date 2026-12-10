#!/usr/bin/env bash
#
# Tests for #885 (883b) — the static guardrail-4 forbidden-path pattern set inside
# scripts/atelier-size-waiver (STATIC_FORBIDDEN_JQ) must not drift from the two prose copies:
#   - commands/babysit-prs.md guardrail 4: the same jq test() strings, exactly;
#   - skills/auto-merge/SKILL.md guardrail 4: every path its regexes match is also held by
#     the helper (the helper may be broader, as `^docker-compose\.` is).
# A missing anchor in any file fails the test instead of passing vacuously.
#
# Run:  hooks/tests/size-waiver-protected-paths-static-patterns.test.sh
# Exit: 0 = all passed, 1 = at least one failed.

set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HELPER="$ROOT/scripts/atelier-size-waiver"
BABYSIT="$ROOT/commands/babysit-prs.md"
SKILL="$ROOT/skills/auto-merge/SKILL.md"
PASS=0; FAILN=0
pass() { PASS=$((PASS+1)); echo "  PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "  FAIL: $1"; }

# test("...") strings of a jq block, one per line, in file order.
tests_of() { grep -o 'test("[^"]*")' | sort; }

# Helper block: from the STATIC_FORBIDDEN_JQ assignment to its closing quote line.
H_BLOCK="$(awk '/^STATIC_FORBIDDEN_JQ=/{f=1} f{print} f&&/^  \)'"'"'$/{exit}' "$HELPER")"
# babysit block: from "Guardrail 4 — forbidden files" to the closing code fence.
B_BLOCK="$(awk '/^\*\*Guardrail 4 — forbidden files/{f=1} f&&/^```bash/{c=1;next} c&&/^```$/{exit} c{print}' "$BABYSIT")"

H_SET="$(printf '%s\n' "$H_BLOCK" | tests_of)"
B_SET="$(printf '%s\n' "$B_BLOCK" | tests_of)"
H_N="$(printf '%s\n' "$H_SET" | grep -c .)"

[ "$H_N" = 10 ] && pass "helper block anchor found, 10 test() patterns pinned" || fail "helper block: found $H_N patterns (anchor missing or set changed)"
[ "$(printf '%s\n' "$B_SET" | grep -c .)" = 10 ] && pass "babysit-prs guardrail 4 anchor found, 10 test() patterns" || fail "babysit-prs block: found $(printf '%s\n' "$B_SET" | grep -c .) patterns"
[ "$H_SET" = "$B_SET" ] && pass "helper patterns identical to commands/babysit-prs.md guardrail 4" || fail "helper and babysit patterns differ:
$(diff <(printf '%s\n' "$H_SET") <(printf '%s\n' "$B_SET"))"

# Skill regexes: the backticked ^...$ items in the guardrail-4 "Reject if any path matches" list.
S_RE="$(awk '/^### 4\. No forbidden files in the diff/{f=1;next} f&&/^\*\*Version-only exemption/{exit} f&&/^- /{print}' "$SKILL" \
  | grep -o '`[^`]*`' | tr -d '`' | grep -v '^\\\.github' )"
S_N="$(printf '%s\n' "$S_RE" | grep -c .)"
[ "$S_N" -ge 9 ] && pass "skill guardrail 4 anchor found, $S_N regexes extracted" || fail "skill block: only $S_N regexes extracted (anchor missing)"
grep -q -- '^\^Dockerfile\$$' <<<"$S_RE" && pass "skill list still names ^Dockerfile\$" || fail "skill list lost ^Dockerfile\$"
grep -q 'Any path under `\\\.github/workflows/`' "$SKILL" && pass "skill list still names the workflows directory" || fail "skill list lost the workflows rule"

# Probe paths: every path any skill regex matches (or the workflows rule) must be held by the helper.
PROBES=(package.json pnpm-lock.yaml package-lock.json yarn.lock Dockerfile Dockerfile.dev Dockerfile.prod sub/Dockerfile app.Dockerfile
  docker-compose.yml docker-compose.yaml docker-compose.dev.yml docker-compose.override.yaml .github/workflows/ci.yml .github/workflows/a/b.yml
  src/a.js README.md docs/Dockerfile.md .github/ISSUE_TEMPLATE/x.md packages/a/package.json sub/pnpm-lock.yaml compose.yml)
helper_holds() { printf '%s\n' "$1" | jq -R -r "select(length > 0) | $(printf '%s\n' "$H_BLOCK" | sed "1s/^STATIC_FORBIDDEN_JQ='//; \$s/'\$//")" ; }
skill_holds() {
  local re
  case "$1" in .github/workflows/*) return 0 ;; esac
  while IFS= read -r re; do
    [ -n "$re" ] && grep -Eq -- "$re" <<<"$1" && return 0
  done <<<"$S_RE"
  return 1
}
bad=0; held=0
for p in "${PROBES[@]}"; do
  hh="$(helper_holds "$p")"
  [ -n "$hh" ] && held=$((held+1))
  if skill_holds "$p" && [ -z "$hh" ]; then bad=$((bad+1)); fail "skill forbids '$p' but the helper does not hold it"; fi
done
[ "$bad" = 0 ] && pass "every path the skill forbids is held by the helper" || true
[ "$held" -ge 15 ] && pass "helper jq executed on the probes ($held held)" || fail "helper jq held only $held probes (extraction broken?)"
for p in src/a.js README.md docs/Dockerfile.md .github/ISSUE_TEMPLATE/x.md packages/a/package.json sub/pnpm-lock.yaml compose.yml; do
  [ -z "$(helper_holds "$p")" ] && pass "not held: $p" || fail "wrongly held: $p"
done
for p in sub/Dockerfile docker-compose.override.yml .github/workflows/ci.yml; do
  [ -n "$(helper_holds "$p")" ] && pass "held: $p" || fail "not held: $p"
done

echo
echo "Results: $PASS passed, $FAILN failed"
[ "$FAILN" -eq 0 ]

#!/usr/bin/env bash
# Prose/contract test for #871 (#847b): agents/design-reviewer.md states every rule of the
# design-reviewer contract, and templates/automode.user.json lists the agent.
# Exit: 0 = all passed, 1 = at least one failed.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AG="$ROOT/agents/design-reviewer.md"
AM="$ROOT/templates/automode.user.json"
PASS=0; FAILN=0
ok() { PASS=$((PASS+1)); echo "  PASS: $1"; }
ko() { FAILN=$((FAILN+1)); echo "  FAIL: $1"; }
has() { # pattern label (fixed string, in the agent file)
  if grep -qF -- "$1" "$AG"; then ok "$2"; else ko "$2"; fi
}

[ -f "$AG" ] && ok "agent file exists" || { ko "agent file missing"; echo "PASS=$PASS FAIL=$FAILN"; exit 1; }

# Frontmatter: first line '---', closing '---', required keys.
FM="$(awk 'NR==1&&$0!="---"{exit} NR==1{next} /^---$/{exit} {print}' "$AG")"
[ "$(head -n1 "$AG")" = "---" ] && [ -n "$FM" ] && ok "frontmatter block present" || ko "frontmatter block missing"
if python3 -I - "$AG" <<'PY' 2>/dev/null
import sys
t = open(sys.argv[1]).read().split('\n')
assert t[0] == '---'
end = t.index('---', 1)
try:
    import yaml
    d = yaml.safe_load('\n'.join(t[1:end]))
    assert isinstance(d, dict)
except ImportError:
    pass
PY
then ok "frontmatter parses as YAML"; else ko "frontmatter does not parse as YAML"; fi
grep -qxF 'name: design-reviewer' <<<"$FM" && ok "frontmatter: name design-reviewer" || ko "frontmatter: name design-reviewer"
grep -qxF 'model: opus' <<<"$FM" && ok "frontmatter: model opus" || ko "frontmatter: model opus"
grep -qxF 'tools: ["Read", "Grep", "Glob", "Bash", "Write"]' <<<"$FM" && ok "frontmatter: tools Read, Grep, Glob, Bash, Write" || ko "frontmatter: tools list"

# Identity, origin, confidence.
has 'GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/reviewer"' "identity: reviewer GH_CONFIG_DIR"
has 'atelier-pr-origin' "origin check: atelier-pr-origin"
has '80-confidence rule' "confidence: 80-confidence rule"
has 'confidence below 80' "confidence: below 80 not reported"

# Posting: always --comment, marker, advisory marker-less.
has 'gh pr review <NN> --comment --body-file' "posting: gh pr review --comment --body-file"
has '<!-- atelier-design-verdict/v1 -->' "marker: design verdict v1"
has '`advisory` mode' "mode: advisory handled"
if grep -E 'advisory' "$AG" | grep -qE 'no marker'; then ok "advisory: marker-less"; else ko "advisory: marker-less"; fi
has '.task-log/tmp/design-review-body.md' "body file path under .task-log/tmp"

# Never --approve / --request-changes as a command.
if grep -E 'gh pr review[^`]*--(approve|request-changes)' "$AG" | grep -vqE 'Never|never'; then
  ko "no instruction to post --approve / --request-changes"
else ok "no instruction to post --approve / --request-changes"; fi
has 'Never `--approve` and never `--request-changes`' "rule: never --approve / --request-changes"
has '- **Never** `--approve` or `--request-changes`; only `--comment`.' "hard refusal: only --comment"

# Self-check greps.
PH='waive size|size waiver|exención de tamaño|approve protected paths|apruebo archivos protegidos'
if grep -qE "^grep -iE '$PH' .*design-review-body\\.md" "$AG"; then ok "self-check: operator-only phrase grep on body"; else ko "self-check: operator-only phrase grep on body"; fi
if grep -qE "^grep -F 'atelier-reviewer-verdict/v1' .*design-review-body\\.md" "$AG"; then ok "self-check: reviewer v1 marker grep on body"; else ko "self-check: reviewer v1 marker grep on body"; fi
has 'Never post a body that matches either.' "self-check: refuse to post on match"

# Output contract.
has 'Decision: approve | request-changes | mode-invalid' "output: Decision line with mode-invalid"
has '[design]' "output: findings tagged design"
has 'agents/reviewer.md' "points to agents/reviewer.md"

# automode template.
if jq . "$AM" >/dev/null 2>&1; then ok "automode.user.json is valid JSON"; else ko "automode.user.json is not valid JSON"; fi
if grep -qF 'atelier:design-reviewer' "$AM"; then ok "automode.user.json lists atelier:design-reviewer"; else ko "automode.user.json lists atelier:design-reviewer"; fi

echo "PASS=$PASS FAIL=$FAILN"
[ "$FAILN" -eq 0 ]

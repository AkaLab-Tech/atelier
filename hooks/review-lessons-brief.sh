#!/usr/bin/env bash
#
# atelier — SubagentStart hook that injects the review-lessons block (#855)
# into implementer and tester. Fail-open and silent: any problem -> exit 0, no
# output. Read-only: only `atelier-memory lessons` is called and no file is
# created (the output is held in a variable).

set -uo pipefail
trap 'exit 0' ERR

command -v jq >/dev/null 2>&1 || exit 0

payload="$(cat 2>/dev/null || true)"
agent="$(printf '%s' "$payload" | jq -r '.agent_type // empty' 2>/dev/null || true)"
printf '%s' "$agent" | grep -Eq '(^|:)(implementer|tester)$' || exit 0

project="${CLAUDE_PROJECT_DIR:-}"
[ -n "$project" ] || project="$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null || true)"
[ -n "$project" ] || project="$PWD"

if [ -f "$project/.atelier.json" ]; then
  enabled="$(jq -r 'if .reviewLessons.enabled == false then "false" else "true" end' "$project/.atelier.json" 2>/dev/null || echo true)"
  [ "$enabled" = "false" ] && exit 0
fi

mem="$(command -v atelier-memory 2>/dev/null || true)"
[ -n "$mem" ] || mem="${CLAUDE_PLUGIN_ROOT:-}/scripts/atelier-memory"
[ -x "$mem" ] || exit 0

out="$("$mem" lessons --project "$project" 2>/dev/null)" || exit 0
[ -n "$out" ] || exit 0

jq -n -c --arg ctx "$out" \
  '{hookSpecificOutput:{hookEventName:"SubagentStart",additionalContext:$ctx}}' 2>/dev/null || true
exit 0

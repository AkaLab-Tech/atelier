#!/usr/bin/env bash
#
# atelier hook: protected-paths-capture (#883/#884), PostToolUse / AskUserQuestion.
# Records an affirmative main-session answer to a question carrying the
# [atelier protected-paths ...] marker as an HMAC-signed record
# (hooks/lib/protected-paths-record.sh). Never blocks: always exit 0.

set -uo pipefail
trap 'exit 0' ERR

PLUGIN_HOOKS="${CLAUDE_PLUGIN_ROOT:?CLAUDE_PLUGIN_ROOT must be set by Claude Code}/hooks"
# shellcheck source=lib/log-decision.sh
source "$PLUGIN_HOOKS/lib/log-decision.sh"
# shellcheck source=lib/protected-paths-record.sh
source "$PLUGIN_HOOKS/lib/protected-paths-record.sh"

input="$(cat 2>/dev/null || true)"
command -v jq >/dev/null 2>&1 || exit 0
[ "$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" = "AskUserQuestion" ] || exit 0

sid="$(consent_session_token "$input")"
agent="$(printf '%s' "$input" | jq -r '.agent_id // empty' 2>/dev/null)"
msgs=""

while IFS= read -r b64; do
  q="$(printf '%s' "$b64" | base64 -d 2>/dev/null)" || continue
  repo="" pr="" sha="" digest="" count=""
  ppr_parse_marker "$q" || continue
  tag="$repo#$pr @${sha:0:12} paths:$digest n=$count"
  if [ -n "$agent" ]; then
    consent_log protected-paths-reject protected-paths-capture "$tag (subagent selector)" "" "$sid"
    continue
  fi
  ans="$(printf '%s' "$input" | jq -r --arg q "$q" '.tool_response.answers[$q] // empty' 2>/dev/null)"
  if ! ppr_is_affirmative "$ans"; then
    consent_log protected-paths-decline protected-paths-capture "$tag" "" "$sid"
    continue
  fi
  if ppr_write "$repo" "$pr" "$sha" "$digest" "$count" "$q" "$ans" "$sid" "$(date -u +%FT%TZ)"; then
    consent_log protected-paths-capture protected-paths-capture "$tag" "" "$sid"
    msgs="${msgs}atelier recorded protected-paths approval for $tag. "
  else
    consent_log protected-paths-error protected-paths-capture "$tag (record not written)" "" "$sid"
  fi
done < <(printf '%s' "$input" | jq -r '.tool_input.questions[]?.question // empty | @base64' 2>/dev/null)

[ -n "$msgs" ] && jq -cn --arg m "$msgs" '{systemMessage:$m}'
exit 0

#!/usr/bin/env bash
#
# Regression test for #617 — templates/settings.template.json uses only rule
# shapes Claude Code actually evaluates.
#
#   T1 no path-scoped Write/MultiEdit/NotebookEdit rule in allow/ask/deny
#      (Claude Code matches file paths only through Edit(...))
#   T2 the deny/ask Edit(...) twins of the guarded paths are present
#   T3 the worktree Edit allow grants are present
#   T4 no Bash rule ends in legacy `:*` after an inner `*` or a space
#      (a trailing `:*` is a legacy prefix rule: inner `*` is literal)
#   T5 hooks/block-protected-push.sh blocks the colon-delete forms the
#      dropped `git push origin :*` / `git push * :*` denies never covered
#   T6 atelier-permission-diff describes a removed Write(path) rule as inert
#   T7 is_atelier_managed_settings accepts the instantiated template and a
#      drifted managed file is resynced with a backup
#   T8 negative control: a fixture with Write(./x) makes the T1 check fail
#
# Hermetic: temp dirs only, no network.
#
# Run:  hooks/tests/settings-template-path-rule-syntax.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEMPLATE="$REPO_ROOT/templates/settings.template.json"
HOOK="$REPO_ROOT/hooks/block-protected-push.sh"
PD="$REPO_ROOT/scripts/atelier-permission-diff"
SETUP="$REPO_ROOT/scripts/atelier-setup-project"

command -v jq >/dev/null 2>&1 || { echo "  SKIP: jq not on PATH"; exit 0; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

echo "settings template path-rule syntax (#617)"

# ---------------------------------------------------------------- T1 / T8
# dead_path_rules <template> -> one line per path-scoped Write/MultiEdit/NotebookEdit rule
dead_path_rules() {
  jq -r '[.permissions.allow[]?, .permissions.ask[]?, .permissions.deny[]?]
         | .[] | select(test("^(Write|MultiEdit|NotebookEdit)\\("))' "$1"
}

jq -e . "$TEMPLATE" >/dev/null 2>&1 && pass "template is valid JSON" || fail "template is not valid JSON"

dead="$(dead_path_rules "$TEMPLATE")"
[ -z "$dead" ] && pass "T1: no path-scoped Write/MultiEdit/NotebookEdit rule in allow/ask/deny" \
  || fail "T1: dead path rules present: $dead"

# T8 negative control
jq '.permissions.deny += ["Write(./x)"]' "$TEMPLATE" > "$TMP/dirty.json"
dead="$(dead_path_rules "$TMP/dirty.json")"
[ "$dead" = "Write(./x)" ] && pass "T8: fixture with Write(./x) is flagged by the T1 check" \
  || fail "T8: T1 check did not flag Write(./x) (got: '$dead')"

# ---------------------------------------------------------------- T2
has_in() { jq -e --arg l "$1" --arg e "$2" '.permissions[$l] | index($e)' "$TEMPLATE" >/dev/null 2>&1; }

for e in \
  'Edit(./.github/workflows/**)' 'Edit(<worktree>/.github/workflows/**)' 'Edit(<worktree>-worktrees/**/.github/workflows/**)' \
  'Edit(./package.json)' 'Edit(<worktree>/package.json)' 'Edit(<worktree>-worktrees/**/package.json)' \
  'Edit(./pnpm-lock.yaml)' 'Edit(<worktree>/pnpm-lock.yaml)' 'Edit(<worktree>-worktrees/**/pnpm-lock.yaml)' \
  'Edit(./.env*)' 'Edit(<worktree>/.env*)' 'Edit(<worktree>-worktrees/**/.env*)' \
  'Edit(./Dockerfile)' 'Edit(./docker-compose*)' 'Edit(**/state/consent/**)'; do
  if has_in deny "$e" || has_in ask "$e"; then
    pass "T2: deny/ask carries $e"
  else
    fail "T2: deny/ask is missing $e"
  fi
done

# ---------------------------------------------------------------- T3
for e in 'Edit(<worktree>/**)' 'Edit(<worktree>-worktrees/**)' 'Edit(<worktree>/*)' 'Edit(<worktree>-worktrees/*)' \
         'Edit(<worktree>/CLAUDE.md)' 'Edit(<worktree>-worktrees/**/CLAUDE.md)'; do
  has_in allow "$e" && pass "T3: allow carries $e" || fail "T3: allow is missing $e"
done

# ---------------------------------------------------------------- T4
legacy="$(jq -r '[.permissions.allow[]?, .permissions.ask[]?, .permissions.deny[]?]
  | .[] | select(test("^Bash\\(.*[* ]:\\*\\)$"))' "$TEMPLATE")"
[ -z "$legacy" ] && pass "T4: no Bash rule ends in legacy ':*' after an inner '*' or a space" \
  || fail "T4: legacy-colon Bash rules present: $legacy"

# T4 negative control: the pattern must catch the two dropped rules
neg="$(printf '%s\n' 'Bash(git push origin :*)' 'Bash(git push * :*)' 'Bash(git push *:main)' \
  | jq -R -r 'select(test("^Bash\\(.*[* ]:\\*\\)$"))')"
[ "$neg" = "$(printf 'Bash(git push origin :*)\nBash(git push * :*)')" ] \
  && pass "T4: pattern flags exactly the two dropped rules and not 'git push *:main'" \
  || fail "T4: pattern control wrong (got: $neg)"

# ---------------------------------------------------------------- T5
run_hook() {
  local payload
  payload="$(jq -cn --arg c "$1" '{tool_name:"Bash", tool_input:{command:$c}}')"
  (
    cd "$TMP" || exit 1
    CLAUDE_PLUGIN_ROOT="$REPO_ROOT" CLAUDE_PROJECT_DIR="$TMP/logs" \
      bash "$HOOK" <<<"$payload" >/dev/null 2>&1
  )
  echo "$?"
}
for c in 'git push origin :main' 'git push origin :master' 'git push origin :' 'git push origin :task/x'; do
  rc="$(run_hook "$c")"
  [ "$rc" = "2" ] && pass "T5: hook blocks '$c' (exit 2)" || fail "T5: '$c' expected exit 2, got $rc"
done

# ---------------------------------------------------------------- T6
printf '%s\n' '{"permissions":{"deny":["Write(./package.json)","Edit(./package.json)"]}}' > "$TMP/old.json"
printf '%s\n' '{"permissions":{"deny":["Edit(./package.json)"]}}' > "$TMP/new.json"
out="$("$PD" --old "$TMP/old.json" --new "$TMP/new.json" --no-color 2>&1)"
for needle in \
  'no effect (Claude Code matches file paths only through Edit(...)); the Edit(...) twin keeps the same rule' \
  '1 inert rule(s) removed: no change in what the agent can do'; do
  grep -qF -- "$needle" <<<"$out" && pass "T6: output contains '${needle:0:60}...'" \
    || fail "T6: output lacks '$needle' (out: $out)"
done

# ---------------------------------------------------------------- T7
extract() { awk -v fn="$1" '$0 ~ "^"fn"\\(\\) \\{"{f=1} f{print} f&&/^\}/{exit}' "$SETUP"; }
for fn in is_atelier_managed_settings backup_with_timestamp step_settings_json; do
  extract "$fn" > "$TMP/$fn.sh"
  [ -s "$TMP/$fn.sh" ] || { fail "T7: could not extract $fn() from $SETUP"; echo "FAILED: $fails"; exit 1; }
  # shellcheck disable=SC1090
  source "$TMP/$fn.sh"
done
warn() { :; }
sublog() { :; }
die() { echo "die: $*" >&2; exit 1; }

export ATELIER_CONFIG_DIR="$TMP/cfg"
mkdir -p "$ATELIER_CONFIG_DIR/templates"
# install.sh substitutes <atelier-config-dir> at install time; mimic that.
sed "s|<atelier-config-dir>|$ATELIER_CONFIG_DIR|g" "$TEMPLATE" > "$ATELIER_CONFIG_DIR/templates/settings.template.json"
PROJECT="$TMP/proj"; mkdir -p "$PROJECT"
RECONFIGURE=false; NONINTERACTIVE=true; OVERRIDE_FLAG=false; SETTINGS_STATUS=""

step_settings_json
[ "$SETTINGS_STATUS" = "created" ] && pass "T7: fresh project -> settings.json created" || fail "T7: status='$SETTINGS_STATUS' (want created)"
is_atelier_managed_settings "$PROJECT/.claude/settings.json" \
  && pass "T7: is_atelier_managed_settings accepts the instantiated template" \
  || fail "T7: instantiated template not recognised as atelier-managed"

step_settings_json
[ "$SETTINGS_STATUS" = "preserved" ] && pass "T7: in-sync managed file preserved" || fail "T7: status='$SETTINGS_STATUS' (want preserved)"

# drift: add a local allow entry; file stays atelier-managed and is resynced
jq '.permissions.allow += ["Bash(echo drift)"]' "$PROJECT/.claude/settings.json" > "$TMP/drift.json"
cp "$TMP/drift.json" "$PROJECT/.claude/settings.json"
is_atelier_managed_settings "$PROJECT/.claude/settings.json" && pass "T7: drifted file is still recognised as managed" \
  || fail "T7: drifted file not recognised as managed"
step_settings_json
[ "$SETTINGS_STATUS" = "updated" ] && pass "T7: drifted managed file resynced (status updated)" || fail "T7: status='$SETTINGS_STATUS' (want updated)"
baks=("$PROJECT/.claude/settings.json.bak."*)
[ -f "${baks[0]}" ] && grep -qF 'Bash(echo drift)' "${baks[0]}" \
  && pass "T7: backup holds the pre-resync content" || fail "T7: backup missing or wrong"
jq -e '.permissions.allow | index("Bash(echo drift)") | not' "$PROJECT/.claude/settings.json" >/dev/null 2>&1 \
  && pass "T7: resynced file no longer carries the drift entry" || fail "T7: drift entry survived the resync"

# a file without the two guardrails is not managed
printf '%s\n' '{"permissions":{"deny":["Bash(git push origin :*)"]}}' > "$TMP/legacy.json"
is_atelier_managed_settings "$TMP/legacy.json" && fail "T7: legacy file misclassified as managed" \
  || pass "T7: file without the push guardrails is not atelier-managed"

echo ""
if [ "$fails" -eq 0 ]; then
  echo "settings-template-path-rule-syntax (#617): all assertions passed."
  exit 0
fi
echo "settings-template-path-rule-syntax (#617): $fails assertion(s) FAILED."
exit 1

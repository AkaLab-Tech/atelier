#!/usr/bin/env bash
#
# Regression test for #913 — the oversize messages of hooks/block-protected-push.sh
# report the arm of the fast-path pre-filter that forwarded the command, not a
# fixed "names git" claim. Each forwarding arm sets its own phrase, and both
# oversize bounds (bytes and segments) print it.
#
# Arms (first match wins in the pre-filter, so each input matches only its arm):
#
#   names-git/push   text naming git, push or send-pack
#   literal producer no git/push/send-pack text, but an echo / printf / here-string
#   expansion        no text of the two arms above, an expansion beside an assignment
#
# Bounds: command bytes past MAX_CMD_BYTES, and separator count past MAX_SEGMENTS
# after the benign-line pre-strip (the segment inputs are one line each, with
# separator characters, so the pre-strip leaves them in place).
#
# Each case asserts exit 2, the arm's phrase on stderr, and that the phrases of
# the other two arms are absent.
#
# Hook-only cases: no oracle runs, nothing here moves a ref.
#
# Run:  hooks/tests/block-protected-push-oversize-message.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# shellcheck disable=SC2016
# (the case shapes are literal text: $ and backticks must NOT expand here)
# shellcheck source=lib/bpp-hardening-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-hardening-common.sh"

echo "#913 regression — block-protected-push oversize messages per pre-filter arm"

PH_GIT="names git, push or send-pack"
PH_PROD="contains a literal echo/printf/here-string producer"
PH_EXP="builds a command from an expansion next to an assignment or a push-shaped argument"

# Run the hook on $1 with cwd = the shared clone; sets HOOK_RC and HOOK_ERR.
run_hook() {
  local payload
  payload="$(jq -cn --arg c "$1" '{tool_name:"Bash", tool_input:{command:$c}}')"
  HOOK_ERR="$(
    cd "$BASE_WORK" || exit 99
    CLAUDE_PLUGIN_ROOT="$REPO_ROOT" \
    CLAUDE_PROJECT_DIR="$TMP/logs" \
      bash "$HOOK" <<<"$payload" 2>&1 >/dev/null
    echo "rc=$?"
  )"
  HOOK_RC="${HOOK_ERR##*rc=}"
  HOOK_ERR="${HOOK_ERR%rc=*}"
}

# oversize_case desc command want other1 other2
oversize_case() {
  local desc="$1" cmd="$2" want="$3" o1="$4" o2="$5" ok=1
  CASES=$((CASES + 1)); BLOCK_CASES=$((BLOCK_CASES + 1))
  run_hook "$cmd"
  [ "$HOOK_RC" = "2" ] || { ok=0; fail "$desc expected exit 2, got $HOOK_RC"; }
  case "$HOOK_ERR" in *"$want"*) ;; *) ok=0; fail "$desc stderr lacks '$want': $HOOK_ERR" ;; esac
  case "$HOOK_ERR" in *"$o1"*) ok=0; fail "$desc stderr has the other phrase '$o1'" ;; esac
  case "$HOOK_ERR" in *"$o2"*) ok=0; fail "$desc stderr has the other phrase '$o2'" ;; esac
  if [ "$ok" = 1 ]; then pass "$desc → exit 2 with '$want'"
  else BLOCK_FAILS=$((BLOCK_FAILS + 1)); fi
}

# 100001 filler characters (past MAX_CMD_BYTES=100000) that form no arm word
PAD_BYTES="$(head -c 100001 /dev/zero | tr '\0' 'x')"
# 1600 separators (past MAX_SEGMENTS=1500)
PAD_SEGS="$(head -c 1600 /dev/zero | tr '\0' ';')"

cls "byte bound"
oversize_case "byte bound, names-git/push arm" \
  "git log $PAD_BYTES" "$PH_GIT" "$PH_PROD" "$PH_EXP"
oversize_case "byte bound, literal producer arm" \
  "echo hi $PAD_BYTES" "$PH_PROD" "$PH_GIT" "$PH_EXP"
oversize_case "byte bound, expansion arm" \
  "\$v=$PAD_BYTES" "$PH_EXP" "$PH_GIT" "$PH_PROD"
cls_end

cls "segment bound"
oversize_case "segment bound, names-git/push arm" \
  "git log$PAD_SEGS" "$PH_GIT" "$PH_PROD" "$PH_EXP"
oversize_case "segment bound, literal producer arm" \
  "echo hi$PAD_SEGS" "$PH_PROD" "$PH_GIT" "$PH_EXP"
oversize_case "segment bound, expansion arm" \
  "\$v=1$PAD_SEGS" "$PH_EXP" "$PH_GIT" "$PH_PROD"
cls_end

bpp_finish "oversize message per arm"

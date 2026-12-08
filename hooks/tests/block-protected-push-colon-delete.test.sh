#!/usr/bin/env bash
#
# Regression test for #841 (follow-up of #617) — block-protected-push.sh must
# block every colon-refspec remote delete (`git push <remote> :<dst>`, an
# empty-source refspec), whatever the destination (non-protected branch,
# protected branch, tag) and in every spelling the parser resolves: quoted,
# `+`-prefixed, mixed with other refspecs, after `--`/`--repo=`/force flags,
# via `git -c remote.<n>.push=`, via an alias, `git-push`, nested shells,
# command substitution, and a persistent `remote.origin.push` consulted by an
# argument-less push. It must NOT over-block ordinary pushes (task branches,
# `HEAD:<dst>`, tags) nor the `atelier-housekeeping` command line.
#
# Hermetic: drives hooks/block-protected-push.sh with crafted stdin JSON; the
# one config-dependent case runs in a scratch repo under mktemp -d.
#
# Run:  hooks/tests/block-protected-push-colon-delete.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="${BPP_HOOK:-$REPO_ROOT/hooks/block-protected-push.sh}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

run_hook() {
  local command_str="$1" cwd="${2:-$TMP}"
  local payload
  payload="$(jq -cn --arg c "$command_str" '{tool_name:"Bash", tool_input:{command:$c}}')"
  (
    cd "$cwd" || exit 1
    CLAUDE_PLUGIN_ROOT="$REPO_ROOT" \
    CLAUDE_PROJECT_DIR="$TMP/logs" \
      bash "$HOOK" <<<"$payload" >/dev/null 2>&1
  )
  echo "$?"
}

assert_block() {
  local desc="$1" cmd="$2" cwd="${3:-$TMP}" code
  code="$(run_hook "$cmd" "$cwd")"
  [ "$code" = "2" ] && pass "$desc -> blocked (exit 2)" \
                     || fail "$desc expected exit 2, got $code - cmd: $cmd"
}

assert_allow() {
  local desc="$1" cmd="$2" cwd="${3:-$TMP}" code
  code="$(run_hook "$cmd" "$cwd")"
  [ "$code" = "0" ] && pass "$desc -> allowed (exit 0)" \
                     || fail "$desc expected exit 0, got $code - cmd: $cmd"
}

echo "#841 regression - colon-refspec remote deletes"

# === BLOCK: colon deletes of non-protected branches and tags =================
assert_block "delete task branch"            'git push origin :task/x'
assert_block "delete on other remote"        'git push upstream :feature/y'
assert_block "delete with refs/heads"        'git push origin :refs/heads/task/x'
assert_block "single-quoted refspec"         "git push origin ':task/x'"
assert_block "double-quoted refspec"         'git push origin ":task/x"'
assert_block "plus-prefixed delete"          'git push origin +:task/x'
assert_block "mixed with a normal refspec"   'git push origin task/841-ok :task/x'
assert_block "--repo= form"                  'git push --repo=origin :task/x'
assert_block "after -- separator"            'git push origin -- :task/x'
assert_block "with --force-with-lease"       'git push --force-with-lease origin :task/x'
assert_block "tag delete"                    'git push origin :refs/tags/v1.0.0'
assert_block "-c remote.origin.push=:dst"    'git -c remote.origin.push=:task/x push origin'
assert_block "alias expanding to a delete"   "git -c alias.p='push origin :task/x' p"
assert_block "git-push dashed form"          'git-push origin :task/x'
assert_block "bash -c nested"                "bash -c 'git push origin :task/x'"
assert_block "command substitution"          'echo $(git push origin :task/x)'

# === BLOCK: protected colon delete and bare colon still blocked ==============
assert_block "delete main"                   'git push origin :main'
assert_block "bare colon (matching push)"    'git push origin :'

# === BLOCK: arg-less push with persistent remote.origin.push=:dst ===========
REPO="$TMP/fixture"
git init -q "$REPO" >/dev/null 2>&1
git -C "$REPO" config remote.origin.url "https://example.invalid/x.git"
git -C "$REPO" config remote.origin.push ':task/x'
assert_block "arg-less push, persistent :dst" 'git push' "$REPO"

# === ALLOW: ordinary pushes and housekeeping =================================
assert_allow "push task branch"              'git push origin task/841-x'
assert_allow "push -u task branch"           'git push -u origin task/841-x'
assert_allow "HEAD:task branch"              'git push origin HEAD:task/841-x'
assert_allow "force-with-lease task branch"  'git push --force-with-lease origin task/841-x'
assert_allow "push tag by name"              'git push origin v0.66.8'
assert_allow "push refs/tags/<tag>"          'git push origin refs/tags/v0.66.8'
assert_allow "atelier-housekeeping"          'atelier-housekeeping'

echo
if [ "$fails" -eq 0 ]; then
  echo "ALL PASS"
  exit 0
fi
echo "FAILED: $fails"
exit 1

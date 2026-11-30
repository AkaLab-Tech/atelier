# shellcheck shell=bash
#
# Shared prelude for the #808 block-protected-push hardening parts
# (hooks/tests/block-protected-push-hardening-{a,b,c}.test.sh). Sourced, never
# run on its own, and deliberately not named *.test.sh so run-all.sh and CI never
# discover it. It sets up the isolation, the scratch repositories, the hook driver
# and the oracle helpers; each part holds its own classes of cases and ends with
# bpp_finish.
#
# Ground-truth oracle. Every case marked "oracle" first runs the REAL git
# command against a scratch bare remote (a clone under mktemp -d, HOME /
# GIT_CONFIG_GLOBAL / GIT_CONFIG_NOSYSTEM isolated, local file transport only,
# no network) and asserts that a protected ref really moved there; only then is
# the hook asserted to exit 2 for the same command with cwd set to the clone. So
# a case can never silently stop being dangerous. Allow-guard cases run the real
# command too and assert that no protected ref moved and the command succeeded.
#
# Cases without an oracle (marked hook-only) are shapes that cannot run
# end-to-end here (no http server, an ambiguous option git itself rejects,
# case-folding, a refspec git refuses) — the hook is conservative on them.
#
# Optional: BPP_HOOK=<path> runs a different hook script (e.g. the previous
# revision saved to a scratch file) over the same cases; every "block" case it
# lets through is then reported as FAIL, which gives the allowed-by-old count.

# shellcheck disable=SC2016,SC2034
# (the case shapes are literal text: $ and backticks must NOT expand here; the
# counters and paths below are read by the parts that source this file)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
HOOK="${BPP_HOOK:-$REPO_ROOT/hooks/block-protected-push.sh}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Isolate git completely: no real HOME, no global/system config, no prompts.
mkdir -p "$TMP/home" "$TMP/logs"
cat > "$TMP/gitconfig" <<'CFG'
[user]
	name = Test User
	email = test@example.invalid
[init]
	defaultBranch = main
[protocol "file"]
	allow = always
CFG
export HOME="$TMP/home"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
export GIT_TERMINAL_PROMPT=0
unset GIT_DIR GIT_WORK_TREE GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
# an editor variable would override core.editor (the editor-key case)
unset GIT_EDITOR VISUAL EDITOR GIT_SEQUENCE_EDITOR

fails=0
CASES=0
BLOCK_CASES=0
BLOCK_FAILS=0
CLASS_NAME=""
CLASS_START=0
CLASS_SUMMARY=""

pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

cls() { # class name
  CLASS_NAME="$1"; CLASS_START=$CASES
  printf '\n  -- %s --\n' "$1"
}
cls_end() {
  CLASS_SUMMARY="$CLASS_SUMMARY$(printf '  %-34s %s' "$CLASS_NAME" "$((CASES - CLASS_START))")"$'\n'
}

# --- scratch repositories ------------------------------------------------------
GITBIN="$(command -v git)"
GITGLOB="${GITBIN%/git}/g?t"
RP="$TMP/rp.sh"   # receive-pack stand-in used by the oracle: deletes main, then receives
cat > "$RP" <<'SH'
#!/bin/sh
git --git-dir="$1" update-ref -d refs/heads/main
exec git receive-pack "$1"
SH
chmod +x "$RP"

# Portable stand-ins for wrapper binaries that exist on only some platforms
# (`command` is a shell builtin on Linux, `caffeinate` is macOS-only, `stdbuf`
# is GNU-only). The oracle runs the real command through bash -c; these stand-ins
# make `env ... command git ...`, `caffeinate git ...` and `stdbuf -o0 git ...`
# runnable everywhere, so the oracle never depends on an OS-specific binary. The
# hook never executes them; it only classifies the command text.
mkdir -p "$TMP/bin"
for w in command caffeinate; do
  printf '#!/bin/sh\nexec "$@"\n' > "$TMP/bin/$w"
done
cat > "$TMP/bin/stdbuf" <<'SH'
#!/bin/sh
while [ "$#" -gt 0 ]; do case "$1" in -*) shift ;; *) break ;; esac; done
exec "$@"
SH
chmod +x "$TMP/bin/command" "$TMP/bin/caffeinate" "$TMP/bin/stdbuf"
export PATH="$TMP/bin:$PATH"

# Template: bare remote with main at c1; clone whose local main is one commit
# ahead (c2) and that sits on task/1-x (c3, one more commit), tag v1.2.3 local.
TPL="$TMP/tpl"
mkdir -p "$TPL"
git init -q --bare --template= "$TPL/remote.git"
git clone -q --template= "$TPL/remote.git" "$TPL/work" 2>/dev/null
(
  cd "$TPL/work" || exit 1
  git symbolic-ref HEAD refs/heads/main
  git commit -q --allow-empty -m c1
  git push -q -u origin main
  git commit -q --allow-empty -m c2
  git checkout -q -b task/1-x
  git commit -q --allow-empty -m c3
  git tag v1.2.3
) >/dev/null 2>&1

ENV_N=0
REMOTE=""; WORK=""
mk_env() { # fresh copy of the template → REMOTE / WORK
  ENV_N=$((ENV_N + 1))
  local d="$TMP/env$ENV_N"
  mkdir -p "$d"
  cp -R "$TPL/remote.git" "$d/remote.git"
  cp -R "$TPL/work" "$d/work"
  REMOTE="$d/remote.git"; WORK="$d/work"
  git -C "$WORK" remote set-url origin "$REMOTE"
}

# Shared environment for the hook-only cases.
mk_env
BASE_REMOTE="$REMOTE"; BASE_WORK="$WORK"

expand() { # replace the placeholders in a command / setup string
  local s="$1"
  s="${s//@REMOTE@/$REMOTE}"
  s="${s//@WORK@/$WORK}"
  s="${s//@RP@/$RP}"
  s="${s//@GITBIN@/$GITBIN}"
  s="${s//@GITGLOB@/$GITGLOB}"
  printf '%s' "$s"
}

snap() { # state of the four protected refs in the scratch remote
  git --git-dir="$REMOTE" for-each-ref refs/heads/main refs/heads/master refs/heads/develop refs/heads/staging
}

# --- hook driver ---------------------------------------------------------------
# Run the hook as Claude Code would (stdin JSON built with jq), with cwd = $1.
hook_rc() {
  local cwd="$1" cmd="$2" payload
  payload="$(jq -cn --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}')"
  (
    cd "$cwd" || exit 99
    CLAUDE_PLUGIN_ROOT="$REPO_ROOT" \
    CLAUDE_PROJECT_DIR="$TMP/logs" \
      bash "$HOOK" <<<"$payload" >/dev/null 2>&1
    echo "$?"
  )
}

expect_block() { # desc cwd cmd
  local code
  CASES=$((CASES + 1)); BLOCK_CASES=$((BLOCK_CASES + 1))
  code="$(hook_rc "$2" "$3")"
  if [ "$code" = "2" ]; then pass "$1 → blocked (exit 2)"
  else BLOCK_FAILS=$((BLOCK_FAILS + 1)); fail "$1 expected exit 2, got $code — cmd: $3"; fi
}

expect_allow() { # desc cwd cmd
  local code
  CASES=$((CASES + 1))
  code="$(hook_rc "$2" "$3")"
  if [ "$code" = "0" ]; then pass "$1 → allowed (exit 0)"
  else fail "$1 expected exit 0, got $code — cmd: $3"; fi
}

# hook-only block / allow, run in the shared clone (on task/1-x)
hb() { REMOTE="$BASE_REMOTE"; WORK="$BASE_WORK"; expect_block "$1 [hook-only]" "$BASE_WORK" "$(expand "$2")"; }
ha() { REMOTE="$BASE_REMOTE"; WORK="$BASE_WORK"; expect_allow "$1 [hook-only]" "$BASE_WORK" "$(expand "$2")"; }

# oracle block: the real command moves a protected ref, then the hook blocks it
ob() { # desc cmd [setup]
  local cmd before after
  mk_env
  cmd="$(expand "$2")"
  if [ -n "${3:-}" ]; then (cd "$WORK" && eval "$(expand "$3")") >/dev/null 2>&1; fi
  expect_block "$1 [oracle]" "$WORK" "$cmd"
  before="$(snap)"
  (cd "$WORK" && bash -c "$cmd") >/dev/null 2>&1
  after="$(snap)"
  if [ "$before" != "$after" ]; then pass "oracle: real git moved a protected ref — $1"
  else fail "oracle: real git did NOT move a protected ref (case is not dangerous) — $1: $cmd"; fi
}

# oracle allow: the real command succeeds, moves no protected ref, hook allows it
oa() { # desc cmd [setup]
  local cmd before after rc
  mk_env
  cmd="$(expand "$2")"
  if [ -n "${3:-}" ]; then (cd "$WORK" && eval "$(expand "$3")") >/dev/null 2>&1; fi
  expect_allow "$1 [oracle]" "$WORK" "$cmd"
  before="$(snap)"
  (cd "$WORK" && bash -c "$cmd") >/dev/null 2>&1
  rc=$?
  after="$(snap)"
  if [ "$rc" -ne 0 ]; then fail "oracle: real command failed (rc=$rc), so the allow case proves nothing — $1: $cmd"
  elif [ "$before" != "$after" ]; then fail "oracle: a protected ref moved on an allow case — $1: $cmd"
  else pass "oracle: real command ran, no protected ref moved — $1"; fi
}

# Per-part summary and exit. $1 = part label, used in the closing line.
bpp_finish() {
  echo
  echo "  -- case count by class --"
  printf '%s' "$CLASS_SUMMARY"
  printf '  %-34s %s\n' "total cases" "$CASES"
  printf '  block assertions: total=%s not-blocked=%s\n' "$BLOCK_CASES" "$BLOCK_FAILS"

  echo
  if [ "$fails" -eq 0 ]; then
    echo "All #808 block-protected-push hardening checks passed ($1)."
    exit 0
  else
    echo "$fails #808 block-protected-push hardening check(s) FAILED ($1)."
    exit 1
  fi
}

#!/usr/bin/env bash
#
# Regression test for #504 — safe-commit must trigger only on REAL
# `git commit` invocations (not text that merely mentions one) and must fail
# closed (exit 2, "could not determine the target tree") when the commit's
# target tree is not a literal, resolvable path.
#
# Hermetic: throwaway git repos under a temp dir, package managers shimmed
# on PATH. The
# fixtures' `typecheck` script writes a marker file in its cwd and fails,
# so:
#   none  = exit 0, no marker, no log entry   (hook did not trigger)
#   gated = exit 2 from the red step, marker in the expected tree
#   unres = exit 2 "could not determine the target tree", no marker, a
#           `target-unresolved` block log entry
#   bypass= exit 2 with the #277 gate-bypass refusal (not target-unresolved)
#
# #508 adds the interpreter / parameter-expansion / pushd / chunk-boundary /
# run-time / LC_ALL cases further down.
#
# bash-3.2 compatible. Run:  hooks/tests/safe-commit-matcher.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="$REPO_ROOT/hooks/safe-commit.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

SHIM_BIN="$TMP/bin"
mkdir -p "$SHIM_BIN"
for pm in pnpm npm yarn bun; do
  cat > "$SHIM_BIN/$pm" <<'SHIM'
#!/usr/bin/env bash
if [ "$1" = "run" ]; then
  script="$(jq -r --arg s "$2" '.scripts[$s] // empty' package.json 2>/dev/null)"
  [ -z "$script" ] && { echo "no script: $2" >&2; exit 1; }
  exec sh -c "$script"
fi
exit 0
SHIM
  chmod +x "$SHIM_BIN/$pm"
done
export PATH="$SHIM_BIN:$PATH"

# A repo whose typecheck drops ./marker and fails, with one staged non-docs
# file so the docs-only short-circuit does not apply.
make_tree() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email t@t.t
  git -C "$dir" config user.name t
  cat > "$dir/package.json" <<'PKG'
{ "name": "fixture", "version": "0.0.0", "scripts": { "typecheck": "touch ./marker; exit 1" } }
PKG
  : > "$dir/pnpm-lock.yaml"
  printf 'console.log(1)\n' > "$dir/feature.js"
  git -C "$dir" add -A
}

P="$TMP/p"; Q="$TMP/q"; CWD="$TMP/cwd"
make_tree "$P"; make_tree "$Q"; make_tree "$CWD"
LOGS="$TMP/logs"

# run_case <expect> <expect-marker-dir|-> <cwd> <label> <command>
run_case() {
  local expect="$1" mdir="$2" cwd="$3" label="$4" cmd="$5"
  local payload out rc logf
  rm -f "$P/marker" "$Q/marker" "$CWD/marker"
  rm -rf "$LOGS"
  if [ -n "${RC_RAW_PAYLOAD:-}" ]; then
    payload="$RC_RAW_PAYLOAD"
  else
    payload="$(jq -cn --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}')"
  fi
  # RC_ENV: optional `env` arguments (no spaces in values), e.g. "-u LC_ALL".
  # shellcheck disable=SC2086
  out="$(
    cd "$cwd" || exit 99
    env ${RC_ENV:-} CLAUDE_PLUGIN_ROOT="$REPO_ROOT" CLAUDE_PROJECT_DIR="$LOGS" \
      bash "$HOOK" <<<"$payload" 2>&1 >/dev/null
  )"
  rc=$?
  logf="$LOGS/.task-log/hook-decisions.jsonl"
  local marked=""
  [ -f "$P/marker" ] && marked="$marked p"
  [ -f "$Q/marker" ] && marked="$marked q"
  [ -f "$CWD/marker" ] && marked="$marked cwd"

  case "$expect" in
    none)
      if [ "$rc" = 0 ] && [ -z "$marked" ] && [ ! -s "$logf" ]; then
        pass "$label"
      else
        fail "$label — expected no trigger; rc=$rc marker=[$marked] log=$([ -s "$logf" ] && echo yes || echo no)"
      fi ;;
    gated)
      if [ "$rc" = 2 ] && [ "$marked" = " $mdir" ] \
         && ! printf '%s' "$out" | grep -q 'could not determine'; then
        pass "$label"
      else
        fail "$label — expected red gate in [$mdir]; rc=$rc marker=[$marked] out=$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
      fi ;;
    unres)
      if [ "$rc" = 2 ] && [ -z "$marked" ] \
         && printf '%s' "$out" | grep -q 'could not determine the target tree; pass the literal absolute path' \
         && grep -q 'target-unresolved' "$logf" 2>/dev/null; then
        pass "$label"
      else
        fail "$label — expected target-unresolved refusal; rc=$rc marker=[$marked] out=$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
      fi ;;
    bypass)
      if [ "$rc" = 2 ] && [ -z "$marked" ] \
         && printf '%s' "$out" | grep -q 'gate-bypass' \
         && ! printf '%s' "$out" | grep -q 'could not determine' \
         && grep -q 'bypass-attempt' "$logf" 2>/dev/null; then
        pass "$label"
      else
        fail "$label — expected #277 bypass refusal; rc=$rc marker=[$marked] out=$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
      fi ;;
  esac
}

echo "#504 — safe-commit matcher: only real commits trigger"
run_case none - "$CWD" "git log + gh api --jq with commit_id (no commit invoked)" \
  "git -C $P log --oneline && gh api repos/o/r/pulls/1/reviews --jq '.[] | .commit_id[0:8]'"
run_case none - "$CWD" "heredoc body mentioning 'git -C /x commit'" \
  $'cat <<EOF\ngit -C /x commit\nEOF'
run_case none - "$CWD" "echo of a quoted commit command" \
  'echo "git -C /x commit -m y"'
run_case none - "$CWD" "printf of 'git commit'" \
  "printf '%s\\n' 'git commit'"
run_case none - "$CWD" "git log --grep=\"git commit\"" \
  'git log --grep="git commit"'

echo "#504 — unresolved target tree is refused (fail closed)"
run_case unres - "$CWD" 'git -C "$W" commit (literal $W)' \
  'git -C "$W" commit -m x'
run_case unres - "$CWD" 'git -C ~/wt commit' \
  'git -C ~/wt commit'
run_case unres - "$CWD" 'git -C "$(pwd)/wt" commit' \
  'git -C "$(pwd)/wt" commit'
run_case unres - "$CWD" 'cd "$W" && git commit' \
  'cd "$W" && git commit'
run_case unres - "$CWD" 'git -C /does/not/exist commit' \
  'git -C /does/not/exist commit'
run_case unres - "$CWD" "two commit segments pointing at different trees" \
  "git -C $P commit -m a && git -C $Q commit -m b"

echo "#504 — a literal path is validated"
run_case gated p "$CWD" "git -C <literal> commit (bare)" \
  "git -C $P commit -m x"
run_case gated p "$CWD" "git -C \"<literal>\" commit (double-quoted)" \
  "git -C \"$P\" commit -m x"
run_case gated p "$CWD" "cd <literal> && git commit" \
  "cd $P && git commit -m x"
run_case gated p "$CWD" "git -C <p> add -A && git -C <p> commit" \
  "git -C $P add -A && git -C $P commit -m x"
run_case gated p "$CWD" "commit on the line after a closed heredoc" \
  $'cat <<EOF\nhello\nEOF\n'"git -C $P commit -m x"
run_case gated p "$CWD" "(cd <p> && git commit) subshell" \
  "(cd $P && git commit -m x)"
run_case gated p "$CWD" "FOO=1 git -C <p> commit" \
  "FOO=1 git -C $P commit"
run_case gated p "$CWD" "git -C <p> -c user.name=x commit" \
  "git -C $P -c user.name=x commit"
run_case gated p "$CWD" "bash -c 'git -C <p> commit -m x'" \
  "bash -c 'git -C $P commit -m x'"

echo "#504 — also"
run_case gated cwd "$CWD" "plain git commit validates \$PWD" \
  "git commit -m x"
run_case bypass - "$CWD" 'unresolved --git-dir="$X" still gets the #277 bypass refusal' \
  'git --git-dir="$X" commit -m x'
run_case gated p "$CWD" "fallback (unbalanced quote containing git commit) still gates" \
  "git -C $P commit -m 'unterminated"

echo "#504 — commit fed to a shell on stdin (fail-closed, legacy path)"
run_case gated p "$CWD" "bash heredoc carrying git -C <p> commit" \
  $'bash <<\'EOF\'\ngit -C '"$P"$' commit -m x\nEOF'
run_case gated p "$CWD" "echo '...' | sh" \
  "echo 'git -C $P commit -m x' | sh"
run_case gated p "$CWD" "pipe into /bin/bash" \
  "echo 'git -C $P commit -m x' | /bin/bash"
run_case gated p "$CWD" "pipe into env bash" \
  "echo 'git -C $P commit -m x' | env bash"
run_case gated p "$CWD" "pipe into sh -s" \
  "echo 'git -C $P commit -m x' | sh -s"
run_case gated p "$CWD" "pipe into bash -" \
  "echo 'git -C $P commit -m x' | bash -"
run_case gated p "$CWD" "pipe into bash -o pipefail" \
  "echo 'git -C $P commit -m x' | bash -o pipefail"
run_case gated p "$CWD" "bash < file with a commit in the line" \
  "bash < /tmp/x.sh; git -C $P commit -m x"
run_case gated p "$CWD" "bash <<< here-string" \
  "bash <<< 'git -C $P commit -m x'"
run_case gated p "$CWD" "pipe into xargs sh" \
  "echo 'git -C $P commit -m x' | xargs sh"
run_case gated p "$CWD" "pipe into source /dev/stdin" \
  "echo 'git -C $P commit -m x' | source /dev/stdin"
run_case unres - "$CWD" "pipe into sh with an unresolved target is refused" \
  "echo 'git -C \"\$W\" commit -m x' | sh"
run_case none - "$CWD" "bash script.sh without a commit does not trigger" \
  "bash script.sh"
run_case none - "$CWD" "heredoc into bash without a commit does not trigger" \
  $'bash <<EOF\necho hi\nEOF'
run_case none - "$CWD" "cat heredoc body mentioning a commit does not trigger" \
  $'cat <<EOF\ngit -C /x commit\nEOF'

echo "#508 — interpreter inline/stdin code carrying a commit"
run_case gated p "$CWD" "python3 -c with os.system" \
  "python3 -c \"import os; os.system('git -C $P commit -m x')\""
run_case gated p "$CWD" "python3 - <<'PY' heredoc" \
  $'python3 - <<\'PY\'\nimport os\nos.system("git -C '"$P"$' commit -m x")\nPY'
run_case gated p "$CWD" "heredoc into python3 without -" \
  $'python3 <<\'PY\'\nimport os\nos.system("git -C '"$P"$' commit -m x")\nPY'
run_case gated p "$CWD" "node -e child_process" \
  "node -e \"require('child_process').execSync('git -C $P commit -m x')\""
run_case gated p "$CWD" "ruby -e system" \
  "ruby -e \"system('git -C $P commit -m x')\""
run_case gated p "$CWD" "perl -e system" \
  "perl -e \"system('git -C $P commit -m x')\""
run_case gated p "$CWD" "echo '...' | node" \
  "echo \"require('child_process').execSync('git -C $P commit -m x')\" | node"
run_case unres - "$CWD" "python3 -c with a non-literal -C target" \
  "python3 -c \"import os; os.system('git -C \$W commit -m x')\""
run_case gated cwd "$CWD" "python3 -c with no -C gates \$PWD" \
  "python3 -c \"import os; os.system('git commit -m x')\""
run_case none - "$CWD" "python3 -c 'print(1)'" \
  "python3 -c 'print(1)'"
run_case none - "$CWD" "python3 script.py" \
  "python3 script.py"
run_case none - "$CWD" "node -e mentioning only git log" \
  "node -e \"console.log('git log')\""

echo "#508 — parameter expansion with a command substitution"
run_case gated p "$CWD" 'unquoted ${X:-$(git -C <p> commit)}' \
  "echo \${X:-\$(git -C $P commit -m x)}"
run_case gated p "$CWD" 'double-quoted "${X:-$(git -C <p> commit)}"' \
  "echo \"\${X:-\$(git -C $P commit -m x)}\""
run_case none - "$CWD" "echo '\${X:-x}' (single-quoted, inert)" \
  "echo '\${X:-x}'"

echo "#508 — pushd / popd / reserved words resolve the target"
run_case gated p "$CWD" "pushd <p> && git commit" \
  "pushd $P && git commit -m x"
run_case gated p "$CWD" "if cd <p>; then git commit; fi" \
  "if cd $P; then git commit -m x; fi"
run_case gated p "$CWD" "while cd <p>; do git commit; break; done" \
  "while cd $P; do git commit -m x; break; done"
run_case gated p "$CWD" "{ cd <p>; git commit; }" \
  "{ cd $P; git commit -m x; }"
run_case gated p "$CWD" "cd <p> && pushd <q> && popd && git commit (popd restores)" \
  "cd $P && pushd $Q && popd && git commit -m x"
run_case unres - "$CWD" 'pushd "$W" && git commit' \
  'pushd "$W" && git commit -m x'
run_case unres - "$CWD" 'if cd "$W"; then git commit; fi' \
  'if cd "$W"; then git commit -m x; fi'
run_case unres - "$CWD" "popd with no matching pushd" \
  "popd && git commit -m x"
run_case unres - "$CWD" "pushd with no argument" \
  "pushd && git commit -m x"
run_case unres - "$CWD" "pushd +1" \
  "pushd +1 && git commit -m x"

echo "#508 — split spellings of commit"
run_case gated p "$CWD" "git co''mmit" \
  "git -C $P co''mmit -m x"
run_case gated p "$CWD" "git co\\mmit" \
  "git -C $P co\\mmit -m x"

echo "#508 — regressions found during implementation"
run_case gated p "$CWD" "com\\<newline>mit (line continuation inside the word)" \
  $'git -C '"$P"$' com\\\nmit -m x'

# Invalid bytes before the commit, LC_ALL unset, a UTF-8 LANG. The payload is
# written by hand because jq would normalise the bytes.
RC_RAW_PAYLOAD="$(printf '{"tool_name":"Bash","tool_input":{"command":"echo \377\376 && git -C %s commit -m x"}}' "$P")"
RC_ENV="-u LC_ALL LANG=en_US.UTF-8"
run_case gated p "$CWD" "invalid bytes before the commit, LC_ALL unset, UTF-8 LANG" ""
RC_ENV=""
RC_RAW_PAYLOAD=""

BODY="$(yes 'echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' | head -n 220)"
BIGCMD="git -C $P commit -m x"$'\n'"$BODY"
echo "  (18 KB command: ${#BIGCMD} bytes)"
t0=$SECONDS
run_case gated p "$CWD" "commit on line 1 followed by an 18 KB body" "$BIGCMD"
elapsed=$((SECONDS - t0))
if [ "$elapsed" -le 20 ]; then
  pass "18 KB command finished in ${elapsed}s (bound 20s)"
else
  fail "18 KB command took ${elapsed}s (bound 20s)"
fi

LONGW="$(head -c 1100 /dev/zero | tr '\0' 'a')"
run_case gated p "$CWD" ">1024-byte path to bash -c" \
  "/$LONGW/bash -c 'git -C $P commit -m x'"
run_case gated p "$CWD" ">1024-byte path to python3 -c" \
  "/$LONGW/python3 -c \"import os; os.system('git -C $P commit -m x')\""

echo "#508 — double-quoted strings around the 512-byte chunk boundary"
for n in 509 511 512; do
  pad="$(head -c "$n" /dev/zero | tr '\0' 'a')"
  for tok in '$' '`x`' '\"' '\$'; do
    run_case gated p "$CWD" "dq pad=$n tok=$tok, real commit after the string" \
      "echo \"$pad$tok\" && git -C $P commit -m x"
    run_case none - "$CWD" "dq pad=$n tok=$tok, commit text only inside the string" \
      "echo \"$pad$tok git -C $P commit -m x\""
  done
done

echo "#508 — LC_ALL does not leak into the gate"
R="$TMP/r"
make_tree "$R"
cat > "$R/package.json" <<'PKG'
{ "name": "fixture", "version": "0.0.0", "scripts": { "typecheck": "printf '%s' \"${LC_ALL-UNSET}\" > ./lcall; exit 1" } }
PKG
git -C "$R" add -A
lc_case() {
  local label="$1" want="$2"; shift 2
  local payload got
  rm -f "$R/lcall"
  payload="$(jq -cn --arg c "git -C $R commit -m x" '{tool_name:"Bash", tool_input:{command:$c}}')"
  (
    cd "$CWD" || exit 99
    env "$@" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" CLAUDE_PROJECT_DIR="$LOGS" \
      bash "$HOOK" <<<"$payload" >/dev/null 2>&1
  )
  got="$(cat "$R/lcall" 2>/dev/null || echo MISSING)"
  if [ "$got" = "$want" ]; then pass "$label"; else fail "$label — gate saw LC_ALL=[$got], want [$want]"; fi
}
lc_case "caller LC_ALL=de_DE.UTF-8 reaches the gate" "de_DE.UTF-8" LC_ALL=de_DE.UTF-8
lc_case "caller LC_ALL unset stays unset in the gate" "UNSET" -u LC_ALL

# --- #508 fix cycle 1: additive interpreter / parameter-expansion handling ---

# Fixture building blocks.
K='git -c k=v commit -m x'                       # a real direct commit
NOOP_PY="python3 -c 'print(1)'"                  # interpreter code, no commit
NOOP_NODE="node -e 'console.log(1)'"
CODE_PY="python3 -c \"import os; os.system('git commit -m x')\""   # plain commit in code
CODE_LINE="import os; os.system('git commit -m x')"

echo "#508 cycle 1 — direct commit beside an interpreter construct, gated cwd"
run_case gated cwd "$CWD" "python3 -c NOOP; K" \
  "$NOOP_PY; $K"
run_case gated cwd "$CWD" "python heredoc without a commit, then K" \
  $'python3 - <<\'PY\'\nprint(1)\nPY\n'"$K"
run_case gated cwd "$CWD" "node -e NOOP && git --no-pager commit" \
  "$NOOP_NODE && git --no-pager commit -m x"
run_case gated cwd "$CWD" "python3 -c NOOP; git<2 spaces>commit" \
  "$NOOP_PY; git  commit -m x"
run_case gated cwd "$CWD" 'X=${A:-$(date)}; K' \
  'X=${A:-$(date)}; '"$K"
run_case gated cwd "$CWD" "K; python3 -c NOOP (K before)" \
  "$K; $NOOP_PY"
run_case gated cwd "$CWD" "K; python heredoc without a commit (K before)" \
  "$K"$'; python3 - <<\'PY\'\nprint(1)\nPY'
run_case gated cwd "$CWD" "K && node -e NOOP (K before)" \
  "$K && $NOOP_NODE"
run_case gated cwd "$CWD" 'K; X=${A:-$(date)} (K before)' \
  "$K"'; X=${A:-$(date)}'

echo "#508 cycle 1 — the commit's own tree survives a nearby construct"
run_case gated p "$CWD" "python3 -c NOOP; cd <p> && git commit" \
  "$NOOP_PY; cd $P && git commit -m x"
run_case gated p "$CWD" "(cd <p> && git commit); python3 -c NOOP" \
  "(cd $P && git commit -m x); $NOOP_PY"
run_case gated q "$CWD" "cd <p> && python3 -c NOOP && cd <q> && git commit" \
  "cd $P && $NOOP_PY && cd $Q && git commit -m x"
run_case gated cwd "$CWD" "git -C <p> log; python3 -c NOOP; git commit" \
  "git -C $P log; $NOOP_PY; git commit -m x"
run_case unres - "$CWD" 'python3 -c NOOP; cd "$W" && git commit' \
  "$NOOP_PY"'; cd "$W" && git commit -m x'
run_case unres - "$CWD" "commits to <p> and <q> plus python3 -c NOOP" \
  "git -C $P commit -m a; $NOOP_PY; git -C $Q commit -m b"
run_case gated p "$CWD" 'X=${A:-$(date)}; cd <p> && git commit' \
  'X=${A:-$(date)}; '"cd $P && git commit -m x"

echo "#508 cycle 1 — interpreter code runs in the directory in effect where it runs"
run_case gated p "$CWD" "cd <p> && python3 -c CODE" \
  "cd $P && $CODE_PY"
run_case gated p "$CWD" "cd <p> && python3 heredoc CODE" \
  "cd $P"$' && python3 - <<\'PY\'\n'"$CODE_LINE"$'\nPY'
run_case gated p "$CWD" "cd <p> && echo CODE | python3 (pipe source)" \
  "cd $P && echo \"$CODE_LINE\" | python3"
run_case gated p "$CWD" "pushd <p> && python3 -c CODE" \
  "pushd $P && $CODE_PY"
run_case unres - "$CWD" 'cd "$W" && python3 -c CODE' \
  'cd "$W" && '"$CODE_PY"
run_case gated cwd "$CWD" "(cd <p>); python3 -c CODE (subshell cd does not leak)" \
  "(cd $P); $CODE_PY"
run_case gated p "$CWD" "cd <p> && python3 -c CODE && git commit" \
  "cd $P && $CODE_PY && git commit -m x"
run_case unres - "$CWD" "python3 -c CODE; cd <p> && git commit (two trees)" \
  "$CODE_PY; cd $P && git commit -m x"

echo "#508 cycle 1 — interpreter option arguments are skipped"
run_case gated p "$CWD" "ruby -r json -e" \
  "ruby -r json -e \"system('git -C $P commit -m x')\""
run_case gated p "$CWD" "node -r ./x -e" \
  "node -r ./x -e \"require('child_process').execSync('git -C $P commit -m x')\""
run_case gated p "$CWD" "python3 -W ignore -c" \
  "python3 -W ignore -c \"import os; os.system('git -C $P commit -m x')\""

echo "#508 cycle 1 — nested unquoted \${...} body"
run_case gated cwd "$CWD" 'X=${A:-$(git -c user.name=x commit -m x)}' \
  'X=${A:-$(git -c user.name=x commit -m x)}'
run_case gated cwd "$CWD" 'X=${A:-$(git --no-pager commit -m x)}' \
  'X=${A:-$(git --no-pager commit -m x)}'
run_case gated p "$CWD" 'cd <p> && X=${A:-$(git commit -m x)}' \
  "cd $P"' && X=${A:-$(git commit -m x)}'
run_case gated p "$CWD" 'X=${A:-${B:-$(git -C <p> commit -m x)}}' \
  'X=${A:-${B:-$(git -C '"$P"' commit -m x)}}'
run_case gated p "$CWD" 'X=${A:-`git -C <p> commit -m x`} (backtick body)' \
  'X=${A:-`git -C '"$P"' commit -m x`}'
run_case gated p "$CWD" 'X=${A:-"$(git -C <p> commit -m x)"} (quoted $(...) body)' \
  'X=${A:-"$(git -C '"$P"' commit -m x)"}'

echo "#508 cycle 1 — \${...} body word rules, each followed by K, gated cwd"
for body in '- # $(pwd)' '-$(pwd))' '-($(pwd)' '-<<$(pwd)' "-'}'\$(pwd)" '-"}"$(pwd)' '-a;b&c|d$(pwd)' '#$(pwd)'; do
  run_case gated cwd "$CWD" "body [$body]; K" \
    'X=${A'"$body"'}; '"$K"
done
run_case gated cwd "$CWD" 'unreadable body (unterminated quote) then K' \
  'X=${A:-"unterminated}; '"$K"
run_case gated cwd "$CWD" 'unreadable body (unterminated $() then K' \
  'X=${A:-$(date}; '"$K"

echo "#508 cycle 1 — popd"
run_case gated cwd "$CWD" "pushd <p> >/dev/null; ls; popd >/dev/null; git commit" \
  "pushd $P >/dev/null; ls; popd >/dev/null; git commit -m x"
run_case unres - "$CWD" "(pushd <p>; pushd <q>); popd; git commit (subshell stack does not leak)" \
  "(pushd $P; pushd $Q); popd; git commit -m x"

echo "#508 cycle 1 — bulk lexing of plain characters"
WORDS="$(yes 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' | head -n 220 | tr '\n' ' ')"
echo "  (plain words: ${#WORDS} bytes)"
run_case gated p "$CWD" "commit after a long run of plain words" \
  "echo $WORDS; git -C $P commit -m x"
run_case gated p "$CWD" "tabs as separators" \
  "git"$'\t'"-C"$'\t'"$P"$'\t'"commit"$'\t'"-m"$'\t'"x"
run_case gated p "$CWD" "empty-string argument before -C <p>" \
  "git -c '' -C $P commit -m x"
run_case none - "$CWD" "comment line with commit text" \
  $'# git commit -m x\nls'
run_case none - "$CWD" "trailing comment with commit text" \
  'ls # git commit -m x'
run_case none - "$CWD" "heredoc data with commit text" \
  $'cat <<EOF\ngit commit -m x\nEOF'
run_case gated cwd "$CWD" "commit after a heredoc whose data has commit text" \
  $'cat <<EOF\ngit commit -m y\nEOF\n'"$K"

echo "#508 cycle 2 — arithmetic / heredoc-operator bodies stay readable"
ARITH='${X:-$((1<<2))}'
PIPEB='${X:-$(echo ls | bash)}'
run_case gated cwd "$CWD" 'echo ARITH; K' \
  "echo $ARITH; $K"
run_case gated p "$CWD" 'echo ARITH; cd <p> && git commit' \
  "echo $ARITH; cd $P && git commit -m x"
run_case gated cwd "$CWD" 'K before ARITH body' \
  "$K; echo $ARITH"
run_case gated p "$CWD" 'cd <p> && git commit before ARITH body' \
  "cd $P && git commit -m x; echo $ARITH"
# The arithmetic double-quoted inside the body. (The whole word quoted,
# echo "${X:-$((1<<2))}"; K, is a known fail-open gap: a `<<` inside
# `$((...))` outside an unquoted `${...}` body is read as a heredoc, the same
# on main.)
run_case gated cwd "$CWD" 'echo ${X:-"$((1<<2))"}; K' \
  'echo ${X:-"$((1<<2))"}; '"$K"
run_case gated cwd "$CWD" 'echo PIPEB; K' \
  "echo $PIPEB; $K"
run_case gated p "$CWD" 'echo PIPEB; cd <p> && git commit' \
  "echo $PIPEB; cd $P && git commit -m x"
run_case gated cwd "$CWD" 'K before PIPEB body' \
  "$K; echo $PIPEB"
run_case gated p "$CWD" 'cd <p> && git commit before PIPEB body' \
  "cd $P && git commit -m x; echo $PIPEB"
run_case gated cwd "$CWD" 'echo ${X:-$(bash -c "echo (")}; K' \
  'echo ${X:-$(bash -c "echo (")}; '"$K"
run_case gated p "$CWD" 'echo ${X:-$(bash -c "echo (")}; cd <p> && git commit' \
  'echo ${X:-$(bash -c "echo (")}; '"cd $P && git commit -m x"
run_case gated cwd "$CWD" 'real heredoc inside the body $(...), then K' \
  $'echo ${X:-$(cat <<E\ndata\nE\n)}; '"$K"
run_case gated cwd "$CWD" 'outer heredoc on the same line as a body, commit text as data, then K' \
  $'cat <<E ${X:-$((1<<2))}\ngit commit -m y\nE\n'"$K"

echo "#508 cycle 2 — real commits inside a body"
run_case gated cwd "$CWD" 'echo ${X:-$(echo git commit -m x | bash)}' \
  'echo ${X:-$(echo git commit -m x | bash)}'
run_case gated cwd "$CWD" 'body with bash <<EOF carrying a commit' \
  $'echo ${X:-$(bash <<EOF\ngit commit -m x\nEOF\n)}'
run_case unres - "$CWD" 'pipe-form commit body, then cd <p> && git commit' \
  'echo ${X:-$(echo git commit -m x | bash)}; '"cd $P && git commit -m x"

echo "#508 cycle 2 — two bodies, the first unreadable"
run_case gated cwd "$CWD" 'two bodies (first unreadable), then K' \
  'echo ${X:-$(date}; echo ${Y:-$((1<<2))}; '"$K"

echo "#508 cycle 2 — function definitions do not change the outer directory"
run_case gated cwd "$CWD" 'f() { cd <p> && ls; }; git commit' \
  "f() { cd $P && ls; }; git commit -m x"
run_case gated cwd "$CWD" 'f() { pushd <p>; }; git commit' \
  "f() { pushd $P; }; git commit -m x"
run_case gated cwd "$CWD" 'multi-line f definition, not called, then K' \
  $'f() {\n  cd '"$P"$'\n  ls\n}\n'"$K"
run_case unres - "$CWD" 'f() { cd <p>; }; f; git commit (a cd function call leaves the directory unresolved)' \
  "f() { cd $P; }; f; git commit -m x"
run_case gated p "$CWD" 'f() { cd <p>; git commit -m x; }; f' \
  "f() { cd $P; git commit -m x; }; f"
run_case unres - "$CWD" 'f() { cd "$W"; }; f; git commit' \
  'f() { cd "$W"; }; f; git commit -m x'
run_case gated cwd "$CWD" 'f() { { cd <p>; }; ls; }; git commit' \
  "f() { { cd $P; }; ls; }; git commit -m x"
run_case gated cwd "$CWD" 'f() { cd <p>; }; (f); git commit (subshell call does not leak)' \
  "f() { cd $P; }; (f); git commit -m x"
run_case gated p "$CWD" '{ cd <p>; git commit; } (brace group still applies)' \
  "{ cd $P; git commit -m x; }"

echo "#508 cycle 3 — calls of functions whose body did not change directory"
run_case gated p "$CWD" 'log() { echo hi; }; cd <p> && log x && git commit' \
  "log() { echo hi; }; cd $P && log x && git commit -m y"
run_case gated p "$CWD" 'run() { "$@"; }; cd <p>; run git commit' \
  'run() { "$@"; }; '"cd $P; run git commit -m y"
run_case gated p "$CWD" 'die() { ...; exit 1; }; cd <p> || die no; git commit' \
  'die() { echo "$1"; exit 1; }; '"cd $P || die no; git commit -m y"
run_case gated p "$CWD" 'f() { echo a; }; (cd <p> && f && git commit)' \
  "f() { echo a; }; (cd $P && f && git commit -m y)"
run_case gated p "$CWD" 'multi-line script with a log() helper, cd <p>, log start, git add, git commit' \
  $'log() { echo "$1"; }\ncd '"$P"$'\nlog start\ngit add -A\ngit commit -m y'
run_case gated p "$CWD" 'f() { echo a; }; pushd <p>; f; git commit' \
  "f() { echo a; }; pushd $P; f; git commit -m x"
run_case gated p "$CWD" 'f() { echo a; }; if cd <p>; then f; git commit; fi' \
  "f() { echo a; }; if cd $P; then f; git commit -m x; fi"
run_case gated p "$CWD" 'b() { (cd <q> && ls); }; cd <p> && b && git commit' \
  "b() { (cd $Q && ls); }; cd $P && b && git commit -m x"
run_case gated p "$TMP" 'start dir without package.json, log() helper, cd <p> && log x && git commit' \
  "log() { echo hi; }; cd $P && log x && git commit -m y"

echo "#508 cycle 3 — calls of functions whose body changed directory"
run_case unres - "$CWD" 'f() { pushd <p>; }; f; git commit' \
  "f() { pushd $P; }; f; git commit -m x"
run_case unres - "$CWD" 'f() { popd; }; f; git commit' \
  'f() { popd; }; f; git commit -m x'
run_case unres - "$CWD" 'f() { cd <p>; }; X=1 f; git commit' \
  "f() { cd $P; }; X=1 f; git commit -m x"
run_case unres - "$CWD" 'f() { cd <p>; }; f >/dev/null; git commit' \
  "f() { cd $P; }; f >/dev/null; git commit -m x"
run_case unres - "$CWD" 'g() { f; }; f() { cd <p>; }; g; git commit (a function calling a cd function)' \
  "f() { cd $P; }; g() { f; }; g; git commit -m x"
run_case unres - "$CWD" 'f defined twice, one definition cd, f; git commit' \
  "f() { echo a; }; f() { cd $P; }; f; git commit -m x"
run_case unres - "$CWD" 'function f { cd <p>; }; f; git commit' \
  "function f { cd $P; }; f; git commit -m x"
run_case gated p "$CWD" 'f() { cd <p>; }; f; git -C <p> commit' \
  "f() { cd $P; }; f; git -C $P commit -m x"
run_case gated p "$CWD" 'f() { cd <q>; }; f; cd <p> && git commit' \
  "f() { cd $Q; }; f; cd $P && git commit -m x"
run_case gated p "$CWD" 'f() { cd <q>; }; cd <p>; echo f; git commit (name as argument is not a call)' \
  "f() { cd $Q; }; cd $P; echo f; git commit -m x"
run_case gated cwd "$CWD" 'function f { cd <p>; }; git commit (not called)' \
  "function f { cd $P; }; git commit -m x"

echo "#508 cycle 4 — calls followed by a group, array assignments, raw \\002"
EOFMSG=$'-m "$(cat <<\'EOF\'\nfix: thing (x) \'q\' "d"\n# not a comment { } $(a) << git commit -m z\nEOF\n)"'
GOQ=$'go() {\n  cd '"$Q"$'\n}\ngo\n'
run_case unres - "$CWD" 'multi-line go() { cd <q> }, go, commit -m "$(date)"' \
  "$GOQ"'git commit -m "$(date)"'
run_case unres - "$CWD" 'multi-line go() { cd <q> }, go, commit with heredoc message' \
  "$GOQ""git commit $EOFMSG"
run_case unres - "$CWD" 'multi-line go() { cd <q> }, go, commit with backticks in message' \
  "$GOQ"'git commit -m "fix `date` (x)"'
run_case unres - "$CWD" 'go() { cd <q>; }; go && (echo hi) && git commit' \
  "go() { cd $Q; }; go && (echo hi) && git commit -m x"
run_case unres - "$CWD" 'f() { cd <q>; }; f $(date); git commit' \
  "f() { cd $Q; }; f \$(date); git commit -m x"
run_case gated p "$CWD" 'log() { echo hi; }; cd <p> && log a && git commit heredoc' \
  "log() { echo hi; }; cd $P && log a && git commit $EOFMSG"
run_case gated p "$CWD" 'log() { echo hi; }; cd <p> && log && (echo hi) && git commit' \
  "log() { echo hi; }; cd $P && log && (echo hi) && git commit -m x"
run_case gated p "$CWD" 'f() { cd <q>; }; f() { echo a; }; cd <p>; git commit heredoc' \
  "f() { cd $Q; }; f() { echo a; }; cd $P; git commit $EOFMSG"
run_case gated p "$CWD" 'a=() then multi-line { cd <p> } then commit' \
  $'a=()\n{\n  cd '"$P"$'\n}\ngit commit -m x'
run_case gated p "$CWD" 'a=(); { cd <p>; }; git commit' \
  "a=(); { cd $P; }; git commit -m x"
run_case gated p "$CWD" 'a+=(); { cd <p>; }; git commit' \
  "a+=(); { cd $P; }; git commit -m x"
run_case gated p "$CWD" 'declare -a a=(); { cd <p>; }; git commit' \
  "declare -a a=(); { cd $P; }; git commit -m x"
run_case gated p "$CWD" 'cd <p> && git add -A && git commit heredoc && git push' \
  "cd $P && git add -A && git commit $EOFMSG && git push"
run_case gated p "$CWD" "python3 -c 'print(1)'; cd <p> && git commit heredoc" \
  "python3 -c 'print(1)'; cd $P && git commit $EOFMSG"
run_case gated cwd "$CWD" 'git commit heredoc, cwd' \
  "git commit $EOFMSG"
run_case none - "$CWD" 'gh pr create --body heredoc with commit text, ${X:-$(git commit)} and python3 -c as data' \
  $'gh pr create --body "$(cat <<\'EOF\'\nrun git commit -m x (see ${X:-$(git commit)})\npython3 -c \'import os\'\nEOF\n)"'
run_case unres - "$CWD" 'git -C <p>\002 commit (raw \002 byte is an ordinary character)' \
  "git -C $P"$'\002'" commit -m x"

echo "#508 cycle 1 — time bounds (loose, like the existing one)"
BIGMSG="$(head -c 18000 /dev/zero | tr '\0' 'a')"
t0=$SECONDS
run_case gated p "$CWD" "18 KB double-quoted message" \
  "git -C $P commit -m \"$BIGMSG\""
elapsed=$((SECONDS - t0))
if [ "$elapsed" -le 20 ]; then
  pass "18 KB double-quoted message finished in ${elapsed}s (bound 20s)"
else
  fail "18 KB double-quoted message took ${elapsed}s (bound 20s)"
fi
t0=$SECONDS
run_case gated cwd "$CWD" "18 KB nested expansion body" \
  'X=${A:--'"$BIGMSG"'}; '"$K"
elapsed=$((SECONDS - t0))
if [ "$elapsed" -le 20 ]; then
  pass "18 KB nested expansion finished in ${elapsed}s (bound 20s)"
else
  fail "18 KB nested expansion took ${elapsed}s (bound 20s)"
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "All #504/#508 matcher checks passed."
  exit 0
else
  echo "$fails #504/#508 matcher check(s) FAILED."
  exit 1
fi

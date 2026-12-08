#!/usr/bin/env bash
#
# Regression test for #808 — hardening of hooks/block-protected-push.sh, part C
# of three (split from the former block-protected-push-hardening.test.sh in #834;
# the prelude, the oracle and the hook driver live in
# hooks/tests/lib/bpp-hardening-common.sh).
#
# Part C pins:
#
#   external subcommand         `git <external>` / `git-<name>` carrying a push
#   nested command argument     submodule foreach / rebase --exec / bisect run
#   command-runner prefix       a non-data-only word that runs its arguments
#   stdin-fed shell             a shell that reads its program from stdin
#   over-block guard            prose that merely names a push
#   large payload               analysis time stays bounded (never times out open)
#
# Run:  hooks/tests/block-protected-push-hardening-c.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.
# Optional: BPP_HOOK=<path> runs a different hook script over the same cases.

# shellcheck disable=SC2016
# (the case shapes are literal text: $ and backticks must NOT expand here)
# shellcheck source=lib/bpp-hardening-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-hardening-common.sh"

echo "#808 regression — block-protected-push hardening (part C)"

# =============================================================================
cls "external-subcommand class"
# =============================================================================
# `git <external>` / `git-<name>`: the word `push` is an argument of a helper
# that is not a git builtin, so the tail after it gets the full push check. The
# real helper (`git subtree`, in git's exec path) runs in the oracle cases; the
# split commit goes to develop/staging (absent on the scratch remote). Hook-only
# because they cannot run end-to-end here: the git-subtree command word (the
# helper refuses direct invocation on this install), --force (git subtree push
# has no such option here), HEAD:refs/heads/<x> (git subtree prefixes the remote
# name, creating refs/heads/refs/heads/<x>, so no protected ref moves), and lfs
# (not installed).
SUBSETUP='mkdir sub && echo a > sub/f && git add sub && git commit -q -m sub'
if [ -x "$(git --exec-path)/git-subtree" ]; then
  ob "subtree push, plain protected branch"                 'git subtree push --prefix=sub origin develop' "$SUBSETUP"
  ob "subtree push, spaced -P prefix form"                  'git subtree push -P sub origin staging' "$SUBSETUP"
  ob "subtree push, HEAD:<protected> refspec"               'git subtree push --prefix=sub origin HEAD:develop' "$SUBSETUP"
  ob "subtree push through -C"                              'git -C @WORK@ subtree push --prefix=sub origin develop' "$SUBSETUP"
  oa "subtree push to a task branch"                        'git subtree push --prefix=sub origin task/1-x' "$SUBSETUP"
  oa "subtree split"                                        'git subtree split --prefix=sub' "$SUBSETUP"
else
  hb "subtree push, plain protected branch"                 'git subtree push --prefix=sub origin develop'
  hb "subtree push, spaced -P prefix form"                  'git subtree push -P sub origin staging'
  hb "subtree push, HEAD:<protected> refspec"               'git subtree push --prefix=sub origin HEAD:develop'
  hb "subtree push through -C"                              'git -C @WORK@ subtree push --prefix=sub origin develop'
  ha "subtree push to a task branch"                        'git subtree push --prefix=sub origin task/1-x'
  ha "subtree split"                                        'git subtree split --prefix=sub'
fi
hb "subtree push, HEAD:refs/heads/<protected> refspec"      'git subtree push --prefix=sub origin HEAD:refs/heads/master'
hb "subtree push through the git-subtree command word"      'git-subtree push --prefix=sub origin develop'
hb "subtree push --force over main"                         'git subtree push --prefix=sub --force origin main'
ha "git-subtree push to a task branch"                      'git-subtree push --prefix=sub origin task/1-x'
hb "subtree push to main"                                 'git subtree push --prefix=sub origin main'
hb "git-subtree push to main"                               'git-subtree push --prefix=sub origin main'
hb "lfs push to a protected branch"                         'git lfs push origin main'
hb "lfs push --all"                                         'git lfs push --all origin'
hb "upper-case PUSH argument of an external subcommand"     'git foo PUSH origin main'
ha "subtree pull"                                           'git subtree pull --prefix=sub origin task/1-x'
ha "git-subtree pull"                                       'git-subtree pull --prefix=sub origin task/1-x'
ha "lfs ls-files"                                           'git lfs ls-files'
ha "external subcommand without a push argument"            'git foo bar --baz origin main'
oa "git stash push stays allowed"                           'git stash push -m x'
cls_end

# =============================================================================
cls "nested-command-argument class"
# =============================================================================
# A command line carried inside an argument of submodule foreach / rebase --exec /
# bisect run / filter-branch / an external subcommand is rescanned as a script.
SMSETUP='git submodule add -q @REMOTE@ sub && git commit -q -m sm'
ob "submodule foreach, quoted nested push"                  "git submodule foreach 'git push origin HEAD:develop'" "$SMSETUP"
ob "submodule foreach, unquoted nested push"                'git submodule foreach git push origin HEAD:develop' "$SMSETUP"
ob "rebase -x with a nested push"                           "git rebase -x 'git push origin HEAD:refs/heads/develop' origin/main"
ob "rebase --exec=<cmd> with a nested push"                 "git rebase --exec='git push origin HEAD:refs/heads/develop' origin/main"
ob "bisect run sh -c with a nested push"                    "git bisect run sh -c 'git push origin HEAD:refs/heads/develop'" 'git bisect start HEAD origin/main'
ob "bisect run with a bare git argument"                    'git bisect run git push origin HEAD:refs/heads/develop' 'git bisect start HEAD origin/main'
ob "filter-branch --tree-filter with a nested push"         "FILTER_BRANCH_SQUELCH_WARNING=1 git filter-branch -f --tree-filter 'git push origin HEAD:refs/heads/develop' -- origin/main..HEAD"
hb "git-foo with a quoted nested protected push"            "git-foo 'git push origin HEAD:main'"
oa "submodule foreach, nested push to a task branch"        "git submodule foreach 'git push origin HEAD:refs/heads/task/1-x'" "$SMSETUP"
oa "submodule foreach, nested non-push command"             'git submodule foreach git status' "$SMSETUP"
oa "submodule update --init"                                'git submodule update --init' "$SMSETUP"
oa "rebase -x with a nested push to a task branch"          "git rebase -x 'git push origin HEAD:refs/heads/task/1-x' origin/main"
oa "rebase without --exec"                                  'git rebase origin/main'
oa "filter-branch --tree-filter with a non-push command"    "FILTER_BRANCH_SQUELCH_WARNING=1 git filter-branch -f --tree-filter 'git status' -- origin/main..HEAD"
ha "git-foo with a nested push to a task branch"            "git-foo 'git push origin HEAD:task/1-x'"
ha "git-foo with a nested non-push command"                 "git-foo 'git status'"
# Dashed entry point via an exec option (#808 cycle 3): inside an exec-capable
# builtin, an argument whose basename is `git` or `git-*` starts a command and is
# classified like `git <name>`, so a single-token `git-push` runs the implicit
# push of the effective repo and dashed plumbing is blocked categorically. The
# clone sits on a protected branch with push.default=current; the oracle also
# sets remote.origin.push because the exec'd command runs on a detached HEAD
# (during a rebase / bisect), where only an explicit configured refspec pushes.
# The scratch remote has main at c1 and the clone's main is ahead of it.
EXECPATH="$(git --exec-path)"
ONMAIN='git checkout -q main && git config push.default current && git config remote.origin.push refs/heads/main:refs/heads/main'
ONTASK='git config push.default current && git config remote.origin.push refs/heads/task/1-x:refs/heads/task/1-x'
# the submodule is its own repository (detached HEAD), so give it a commit and a
# configured refspec toward the scratch remote's main
SMMAIN="git checkout -q main && $SMSETUP && $ONMAIN && git -C sub config remote.origin.push HEAD:refs/heads/main && git -C sub commit -q --allow-empty -m s1"
BISMAIN="git checkout -q main && git commit -q --allow-empty -m c2b && git config push.default current && git config remote.origin.push refs/heads/main:refs/heads/main && git bisect start HEAD origin/main"
ob "rebase -x with dashed push entry point"                 'git rebase -x git-push HEAD~1' "$ONMAIN"
ob "rebase --exec=<dashed push>"                            'git rebase --exec=git-push HEAD~1' "$ONMAIN"
ob "rebase -x<glued dashed push>"                           'git rebase -xgit-push HEAD~1' "$ONMAIN"
ob "submodule foreach with dashed push entry point"         'git submodule foreach git-push' "$SMMAIN"
ob "bisect run with dashed push entry point"                'git bisect run git-push' "$BISMAIN"
hb "rebase -x with dashed send-pack plumbing"               'git rebase -x git-send-pack origin/main'
# hook-only, but in a clone that sits on main (the shared clone is on task/1-x)
mk_env; (cd "$WORK" && eval "$ONMAIN") >/dev/null 2>&1
expect_block "rebase -x with an exec-path dashed push [hook-only]" "$WORK" "git rebase -x $EXECPATH/git-push origin/main"
oa "rebase onto a base, no exec"                            'git rebase origin/main' "$ONMAIN"
oa "rebase -x with a non-push command"                      "git rebase -x 'pnpm --version >/dev/null; true' origin/main" "$ONMAIN"
oa "rebase -x with dashed status"                           'git rebase -x git-status origin/main' "$ONMAIN"
oa "rebase -x dashed push from a task branch"               'git rebase -x git-push origin/main' "$ONTASK"
oa "submodule foreach dashed push from a task branch"       'git submodule foreach git-push' "$SMSETUP && $ONTASK"
cls_end

# =============================================================================
cls "command-runner prefix class"
# =============================================================================
# A command word that is not on the hook's data-only list may run a command
# handed to it as an argument: its tokens are scanned for a git entry point, a
# shell, or a whitespace-containing script. Data-only words never execute args.
ob "caffeinate prefix"                                      'caffeinate git push origin HEAD:main'
ob "stdbuf prefix"                                          'stdbuf -o0 git push origin HEAD:main'
hb "script -q /dev/null prefix (needs a tty, not reproducible headless)"                             'script -q /dev/null git push origin HEAD:main'
hb "arch prefix"                                            'arch -arm64 git push origin HEAD:main'
hb "unbuffer prefix"                                        'unbuffer git push origin HEAD:main'
hb "chronic prefix"                                         'chronic git push origin HEAD:main'
hb "flock <file> prefix"                                    'flock /tmp/x.lock git push origin HEAD:main'
hb "script -c '<cmd>'"                                      "script -q -c 'git push origin HEAD:main' /dev/null"
hb "watch '<cmd>'"                                          "watch 'git push origin HEAD:main'"
hb "parallel with ::: args"                                 'parallel git push origin ::: main'
hb "ssh host <git push>"                                    'ssh host git push origin HEAD:main'
hb "ssh host '<cmd>'"                                       "ssh host 'git push origin HEAD:main'"
hb "ssh host \"cd x && <cmd>\""                             'ssh host "cd x && git push origin HEAD:main"'
hb "pnpm exec git push"                                     'pnpm exec git push origin HEAD:main'
hb "python3 -c os.system"                                   "python3 -c \"import os; os.system('git push origin HEAD:main')\""
hb "awk BEGIN{system()}"                                    "awk 'BEGIN{system(\"git push origin HEAD:main\")}'"
hb "make push CMD='<cmd>'"                                  "make push CMD='git push origin HEAD:main'"
hb "trap '<cmd>' EXIT"                                      "trap 'git push origin HEAD:main' EXIT"
ha "ssh host uptime"                                        'ssh host uptime'
oa "caffeinate task-branch push"                            'caffeinate git push origin task/1-x'
ha "caffeinate -i pnpm test"                                'caffeinate -i pnpm test'
ha "ssh -o BatchMode=yes host task-branch push"             "ssh -o BatchMode=yes host 'git push origin task/x'"
ha "watch -n5 'git status'"                                 "watch -n5 'git status'"
ha "man git-push"                                           'man git-push'
ha "which git"                                              'which git'
ha "git-wt new fix"                                         'git-wt new fix'
ha "pnpm install git-foo"                                   'pnpm install git-foo'
ha "ls git-wt"                                              'ls git-wt'
ha "sed -n over push text (sed is not data-only, text is inert)" "sed -n '/git push origin HEAD:main/p' f"
cls_end

# =============================================================================
cls "stdin-fed shell class"
# =============================================================================
# A shell that reads its program from stdin runs a statically known payload
# (here-string, echo / printf output, heredoc body, process substitution).
ob "here-string with spaces"                                "bash <<< 'git push origin HEAD:main'"
ob "here-string, no space"                                  "bash <<<'git push origin HEAD:main'"
ob "echo | bash"                                            "echo 'git push origin HEAD:main' | bash"
ob "echo | /bin/bash"                                       "echo 'git push origin HEAD:main' | /bin/bash"
hb "echo | sudo bash -s"                                    "echo 'git push origin HEAD:main' | sudo bash -s"
ob "echo | cat | bash"                                      "echo 'git push origin HEAD:main' | cat | bash"
ob "echo | tee /dev/null | bash"                            "echo 'git push origin HEAD:main' | tee /dev/null | bash"
ob "printf | sh"                                            "printf 'git push origin HEAD:main\\n' | sh"
ob "printf format + args | sh"                              "printf 'git %s origin HEAD:main\\n' push | sh"
ob "echo -e multi-line | bash"                              "echo -e 'true\\ngit push origin HEAD:main' | bash"
ob "bash <(echo ...)"                                       "bash <(echo 'git push origin HEAD:main')"
hb "source <(echo ...) (bash 3.2 cannot source a process substitution)"                                     "source <(echo 'git push origin HEAD:main')"
ob "cat <<'EOF' | bash"                                     $'cat <<\'EOF\' | bash\ngit push origin HEAD:main\nEOF'
ob "cat <<EOF | bash"                                       $'cat <<EOF | bash\ngit push origin HEAD:main\nEOF'
ob "bash << EOF"                                            $'bash << EOF\ngit push origin HEAD:main\nEOF'
hb "ssh host <<'EOF' body"                                  $'ssh host <<\'EOF\'\ngit push origin HEAD:main\nEOF'
hb "python3 - <<'EOF' running a push"                       $'python3 - <<\'EOF\'\nimport os\nos.system("git push origin HEAD:main")\nEOF'
hb "echo | ssh host bash -s"                                "echo 'git push origin HEAD:main' | ssh host bash -s"
ha "echo hello | bash"                                      'echo hello | bash'
oa "echo task-branch push | bash"                           "echo 'git push origin task/1-x' | bash"
hb "echo push | bash -c (stdin ignored) (expected block: layer 1 matches quoted text, #814)"                    "echo 'git push origin HEAD:main' | bash -c 'echo hi'"
hb "echo push | bash script.sh (stdin ignored) (expected block: layer 1 matches quoted text, #814)"             "echo 'git push origin HEAD:main' | bash script.sh" 'echo true > script.sh'
cls_end

# =============================================================================
cls "over-block guard (prose naming a push)"
# =============================================================================
# Text that merely mentions a push (PR bodies, commit messages, notes, searches)
# is data, even when the same command line also contains a ; or a shell word.
hb "gh pr create --body with push text and ; in title (expected block: layer 1 matches quoted text, #814)"      "gh pr create --title 'a; b' --body 'git push origin HEAD:main'"
hb "gh pr create --body-file - heredoc, title naming bash eval (expected block: layer 1 matches quoted text, #814)" $'gh pr create --title "fix bash eval" --body-file - <<\'EOF\'\nDo not run git push origin HEAD:main by hand.\nEOF'
hb "gh pr create --body \$(cat heredoc) (expected block: layer 1 matches quoted text, #814)"                    $'gh pr create --body "$(cat <<\'EOF\'\nDo not run git push origin HEAD:main by hand.\nEOF\n)"'
hb "git commit -F - heredoc with push prose (expected block: layer 1 matches quoted text, #814)"                $'git commit -q --allow-empty -F - <<\'EOF\'\ndocs: never run git push origin HEAD:main\nEOF'
hb "cat > f <<'EOF' with push prose (expected block: layer 1 matches quoted text, #814)"                        $'cat > f <<\'EOF\'\ngit push origin HEAD:main\nEOF'
hb "cat > f <<EOF with push prose (expected block: layer 1 matches quoted text, #814)"                          $'cat > f <<EOF\ngit push origin HEAD:main\nEOF'
hb "echo \"push text\" > notes.txt (expected block: layer 1 matches quoted text, #814)" 'echo "git push origin HEAD:main" > notes.txt'
hb "rg for push text (expected block: layer 1 matches quoted text, #814)"                                       "rg 'git push origin HEAD:main' docs"
cls_end

# =============================================================================
cls "large payload"
# =============================================================================
# The hooks.json entry for this hook sets no timeout, so the platform default
# applies (PLAN.md assumes a 10 s ceiling). A run past the bound is treated by
# Claude Code as a non-blocking error, i.e. it would allow: the hook must either
# finish well inside the bound or fail closed — never run long and allow.
# The bound is on the hook's CPU time (user + sys, from bash's `time` keyword),
# not on wall-clock: under a loaded machine (overlapping shards) the same
# analysis takes several times longer by the clock while using the same CPU, and
# a wall-clock bound made this class flaky (#834). A 30 s wall-clock backstop
# still catches a hook that hangs. On a failure the wall time, CPU time, load
# average and the first lines of the hook's stderr are printed.
# BPP_NO_TIMING=1 (set by a recording wrapper that runs more than one hook per
# payload, where the timing no longer measures a single hook) keeps the verdict
# checks and skips only the time bounds.
LARGE_BOUND=10
LARGE_WALL_BACKSTOP=30
# CPU bound for the commit-message prose case (#859): the layer-1 message strip
# is linear (about 0.3 s here; the quadratic form took about 2.9 s), so a
# regression to it trips this bound well before LARGE_BOUND.
LARGE_PROSE_CPU_BOUND=1.5
rawfile_run() { # file → rc in "$f.rc", hook stderr in "$f.err" (stdin JSON built from the file with jq --rawfile)
  local f="$1"
  jq -cn --rawfile c "$f" '{tool_name:"Bash", tool_input:{command:$c}}' > "$f.json"
  (
    cd "$BASE_WORK" || exit 99
    CLAUDE_PLUGIN_ROOT="$REPO_ROOT" CLAUDE_PROJECT_DIR="$TMP/logs" \
      bash "$HOOK" < "$f.json" >/dev/null 2>"$f.err"
    echo "$?" > "$f.rc"
  )
}
large_case() { # desc file expected-rc
  local desc="$1" f="$2" want="$3" tight="${4:-}" t0 wall timing cpu code load over diag
  CASES=$((CASES + 1))
  [ "$want" = "2" ] && BLOCK_CASES=$((BLOCK_CASES + 1))
  t0=$SECONDS
  timing="$( { TIMEFORMAT='%U %S'; time rawfile_run "$f"; } 2>&1 )"
  wall=$((SECONDS - t0))
  code="$(cat "$f.rc" 2>/dev/null)"
  cpu="$(awk '{ printf "%.2f", $1 + $2 }' <<<"$timing")"
  load="$(uptime | awk -F'load averages?: ' '{ print $2 }')"
  diag="wall ${wall}s, cpu ${cpu}s, load ${load}; hook stderr: $(head -n 3 "$f.err" 2>/dev/null | tr '\n' '|')"
  over=0
  if [ -z "${BPP_NO_TIMING:-}" ]; then
    awk -v c="$cpu" -v b="$LARGE_BOUND" 'BEGIN { exit !(c + 0 >= b + 0) }' && over=1
    [ "$wall" -ge "$LARGE_WALL_BACKSTOP" ] && over=2
    if [ "$over" = 0 ] && [ -n "$tight" ]; then
      awk -v c="$cpu" -v b="$tight" 'BEGIN { exit !(c + 0 >= b + 0) }' && over=3
    fi
  fi
  if [ "$over" = 1 ]; then
    [ "$want" = "2" ] && BLOCK_FAILS=$((BLOCK_FAILS + 1))
    fail "$desc used ${cpu}s of CPU (bound ${LARGE_BOUND}s): a hook timeout fails open — $diag"
  elif [ "$over" = 2 ]; then
    [ "$want" = "2" ] && BLOCK_FAILS=$((BLOCK_FAILS + 1))
    fail "$desc took ${wall}s of wall-clock (backstop ${LARGE_WALL_BACKSTOP}s): a hook timeout fails open — $diag"
  elif [ "$over" = 3 ]; then
    [ "$want" = "2" ] && BLOCK_FAILS=$((BLOCK_FAILS + 1))
    fail "$desc used ${cpu}s of CPU (regression bound ${tight}s, #859: the message strip must stay linear) — $diag"
  elif [ "$code" = "$want" ]; then
    pass "$desc → exit $code, ${cpu}s CPU, ${wall}s wall (bound ${LARGE_BOUND}s CPU)"
  else
    [ "$want" = "2" ] && BLOCK_FAILS=$((BLOCK_FAILS + 1))
    fail "$desc expected exit $want, got $code — $diag"
  fi
}

# ~60 KB, 2500 git segments, no push: allowed, quickly
{ yes 'git log --oneline -1 -- file.txt' | head -n 2500; } > "$TMP/large1" 2>/dev/null
# the same followed by a real push to a protected branch: blocked, quickly
{ cat "$TMP/large1"; printf 'git push origin HEAD:main\n'; } > "$TMP/large2"
# tens of KB of prose in one commit message that mentions git: allowed, quickly
{ printf 'git commit -m "'; yes 'git push origin main is documented here with some more prose.' | head -n 900; printf '"\n'; } > "$TMP/large3" 2>/dev/null
# more segments than the analysis bound that names git: fails closed (blocked)
{ yes 'git status;' | head -n 6000; } > "$TMP/large4" 2>/dev/null
# larger than the size bound that names git: fails closed (blocked)
{ printf 'git status; echo '; head -c 200000 /dev/zero | tr '\0' 'a'; printf '\n'; } > "$TMP/large5"
large1_bytes="$(wc -c < "$TMP/large1" | tr -d ' ')"
if [ "$large1_bytes" -ge 50000 ]; then pass "generated payload 1 is tens of KB ($large1_bytes bytes)"
else fail "payload 1 too small ($large1_bytes bytes)"; fi
large_case "60 KB of git commands with no push"           "$TMP/large1" 0
large_case "60 KB of git commands ending in a protected push" "$TMP/large2" 2
large_case "60 KB commit message prose mentioning a push" "$TMP/large3" 0 "$LARGE_PROSE_CPU_BOUND"
large_case "6000 segments naming git"                     "$TMP/large4" 2
large_case "200 KB command naming git"                    "$TMP/large5" 2
cls_end

# =============================================================================
cls "layer-1 message strip equivalence (#859)"
# =============================================================================
# The linear strip must keep the verdicts of the former one: every -m payload is
# data, and a real push after the message is still analysed.
ha "two -m messages in one commit, both with push prose"    'git commit --allow-empty -m "docs: git push origin HEAD:main is blocked" -m "second: git push origin main is documented"'
ha "commit message with glob characters and push prose"     'git commit --allow-empty -m "[core] *? (x) git push origin HEAD:main"'
hb "commit -m message followed by a protected push"         'git commit --allow-empty -m "note"; git push origin HEAD:main'
cls_end

bpp_finish "part C"

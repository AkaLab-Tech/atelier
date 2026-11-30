#!/usr/bin/env bash
#
# Regression test for #808 — hardening of hooks/block-protected-push.sh, part A
# of three (split from the former block-protected-push-hardening.test.sh in #834
# to keep each test file well under the shard budget; the prelude, the oracle and
# the hook driver live in hooks/tests/lib/bpp-hardening-common.sh).
#
# Companion to block-protected-push.test.sh (which keeps the original #194 /
# #195 / #35 matrix). Part A pins:
#
#   destination normalisation   a ref spelling git resolves to a protected branch
#   lexing / invocation form    the push is hidden behind shell syntax
#   unresolved expansion        a variable / substitution / brace in a push
#   alias / config / plumbing   the command word `push` never appears
#
# Run:  hooks/tests/block-protected-push-hardening-a.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.
# Optional: BPP_HOOK=<path> runs a different hook script over the same cases.

# shellcheck disable=SC2016
# (the case shapes are literal text: $ and backticks must NOT expand here)
# shellcheck source=lib/bpp-hardening-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-hardening-common.sh"

echo "#808 regression — block-protected-push hardening (part A)"

# =============================================================================
cls "destination normalisation"
# =============================================================================
ob "unqualified heads/ destination after a task refspec"  'git push origin task/1-x HEAD:heads/main'
ob "heads/ destination"                                   'git push origin HEAD:heads/main'
ob "refs/heads/ destination"                              'git push origin HEAD:refs/heads/main'
ob "heads/ on both sides"                                 'git push origin heads/task/1-x:heads/main'
ob "develop spelled refs/heads/"                          'git push origin HEAD:refs/heads/develop'
ob "master via bare name"                                 'git push origin HEAD:master'
ob "protected name as a later refspec"                    'git push origin task/1-x:task/1-x HEAD:main'
ob "wildcard destination that matches every branch"      "git push origin 'refs/heads/*:refs/heads/*'"
ob "wildcard push that also prunes"                       "git push --prune origin 'refs/heads/*:refs/heads/*'" 'git push -q origin HEAD:refs/heads/staging'
hb "wildcard destination with a protected prefix"         "git push origin 'refs/heads/*:refs/heads/ma*'"
hb "wildcard destination, single-char wildcard"           'git push origin HEAD:ma?n'
hb "wildcard destination, bracket class"                  "git push origin 'HEAD:refs/heads/[m]ain'"
hb "wildcard destination that is only a star"             "git push origin 'refs/heads/task/*:refs/heads/*'"
hb "review-namespace destination ending in a protected name" 'git push origin HEAD:refs/for/main'
hb "nested destination ending in a protected name"        'git push origin HEAD:task/main'
hb "team-namespaced destination ending in staging"        'git push origin HEAD:refs/heads/team/staging'
hb "repeated refs/ prefix"                                'git push origin HEAD:refs/refs/heads/main'
hb "repeated heads/ prefix"                               'git push origin HEAD:heads/heads/main'
hb "leading slash"                                        'git push origin HEAD:/refs/heads/main'
hb "doubled slash"                                        'git push origin HEAD:refs/heads//main'
hb "trailing slash"                                       'git push origin HEAD:refs/heads/main/'
hb "upper-case spelling (case-folding filesystems)"       'git push origin HEAD:MAIN'
hb "mixed-case spelling behind refs/heads/"               'git push origin HEAD:refs/heads/Develop'
hb "source-only HEAD pushed from a protected branch name" 'git push origin HEAD:refs/heads/master'
oa "tags namespace (refs/tags/)"                          'git push origin HEAD:refs/tags/v2.0.0'
oa "tags namespace, existing local tag"                   'git push origin refs/tags/v1.2.3'
oa "tag named like a protected branch stays in tags/"     'git push origin HEAD:refs/tags/main'
oa "bare tag name"                                        'git push origin v1.2.3'
oa "'tag <name>' form"                                    'git push origin tag v1.2.3'
oa "--tags before the remote"                             'git push --tags origin'
oa "--tags after the remote"                              'git push origin --tags'
ha "unqualified tags/ destination"                        'git push origin HEAD:tags/v2.0.0'
oa "task branch"                                          'git push origin task/1-x'
oa "task branch with explicit src:dst"                    'git push origin task/1-x:task/1-x'
oa "task branch fully qualified"                          'git push origin HEAD:refs/heads/task/1-x'
oa "task branch name that merely contains 'main'"         'git push origin HEAD:refs/heads/task/12-main-fix'
oa "task branch name that merely contains 'staging'"      'git push origin HEAD:task/12-staging-page'
oa "wildcard task namespace maps to itself"               "git push origin 'refs/heads/task/*:refs/heads/task/*'"
cls_end

# =============================================================================
cls "lexing / invocation form"
# =============================================================================
ob "subshell"                                             '(git push origin HEAD:main)'
ob "subshell after another command"                       'echo hi; (git push origin task/1-x HEAD:main)'
ob "command substitution"                                 'echo $(git push origin HEAD:main)'
ob "backtick substitution"                                'echo `git push origin HEAD:main`'
ob "substitution as an argument of another command"       'true "$(git push origin HEAD:main)"'
ob "nested substitution"                                  'echo "$(echo $(git push origin HEAD:main))"'
ob "line continuation inside the refspec"                 $'git push origin HEAD:ma\\\nin'
ob "line continuation between words"                      $'git push \\\n origin HEAD:main'
ob "escaped character in the branch name"                 'git push origin HEAD:m\ain'
ob "empty quotes in the branch name"                      "git push origin HEAD:ma''in"
ob "quote closed mid-name"                                'git push origin "HEAD:ma"in'
ob "escaped character in the git word"                    'g\it push origin HEAD:main'
ob "double-quoted git word"                               '"git" push origin HEAD:main'
ob "single-quoted git word"                               "'git' push origin HEAD:main"
ob "leading backslash on the git word"                    '\git push origin HEAD:main'
ob "path-qualified git binary"                            '@GITBIN@ push origin HEAD:main'
ob "brace expansion in the refspec"                       'git push origin HEAD:{main,x}'
ob "brace expansion in the branch name"                   'git push origin HEAD:ma{in,xx}'
ob "variable in the refspec"                              'b=main; git push origin HEAD:$b'
ob "variable with default in the refspec"                 'git push origin "HEAD:${b:-main}"'
ob "substitution producing the refspec"                   'git push origin "$(echo HEAD:main)"'
ob "bash -c body"                                         "bash -c 'git push origin HEAD:main'"
ob "bash -ec body"                                        "bash -ec 'git push origin HEAD:main'"
ob "sh -c body"                                           'sh -c "git push origin HEAD:main"'
ob "eval with one argument"                               "eval 'git push origin HEAD:main'"
ob "eval with several arguments"                          'eval git push origin HEAD:main'
ob "bash -c nested in bash -c"                            "bash -c \"bash -c 'git push origin HEAD:main'\""
ob "eval nested in bash -c"                               "bash -c \"eval 'git push origin HEAD:main'\""
ob "substitution inside a bash -c body"                   "bash -c 'echo \$(git push origin HEAD:main)'"
ob "substitution inside an unquoted heredoc body"         $'cat <<EOF\n$(git push origin HEAD:main)\nEOF'
ha "same text inside a quoted heredoc is inert prose"     $'cat <<\'EOF\'\n$(git push origin HEAD:main)\nEOF'
ob "find -exec"                                          'find . -maxdepth 0 -exec git push origin HEAD:main \;'
ob "env wrapper"                                          'env GIT_X=1 git push origin HEAD:main'
ob "command wrapper"                                      'command git push origin HEAD:main'
ob "time keyword"                                         'time git push origin HEAD:main'
ob "exec wrapper"                                         'exec git push origin HEAD:main'
ob "leading assignment"                                   'X=1 git push origin HEAD:main'
ob "if body"                                              'if true; then git push origin HEAD:main; fi'
ob "&& chain"                                             'true && git push origin HEAD:main'
ob "|| chain"                                             'false || git push origin HEAD:main'
ob "brace group"                                          '{ git push origin HEAD:main; }'
ob "for loop body"                                        'for i in 1; do git push origin HEAD:main; done'
ob "after a pipe"                                         'echo x | git push origin HEAD:main'
ob "-C selecting the repository"                          'git -C @WORK@ push origin HEAD:main'
ob "-c before the subcommand"                             'git -c core.pager=cat push origin HEAD:main'
ob "two -c options"                                       'git -c user.name=x -c user.email=y@z push origin HEAD:main'
ob "--no-pager"                                           'git --no-pager push origin HEAD:main'
ob "--git-dir"                                            'git --git-dir=@WORK@/.git push origin HEAD:main'
ob "GIT_DIR assignment"                                   'GIT_DIR=@WORK@/.git git push origin HEAD:main'
hb "--repo=<remote> (git reads HEAD:main as a remote; hook is conservative)" 'git push --repo=origin HEAD:main'
hb "--repo <remote> (same, separate value)"               'git push --repo origin HEAD:main'
ob "-v verbosity flag"                                    'git push -v origin HEAD:main'
ob "-q -u flags"                                          'git push -q -u origin HEAD:main'
ob "--porcelain"                                          'git push --porcelain origin HEAD:main'
ob "--recurse-submodules=no"                              'git push --recurse-submodules=no origin HEAD:main'
ob "-- before the positionals"                            'git push -- origin HEAD:main'
ob "-- between remote and refspec"                        'git push origin -- HEAD:main'
hb "-o takes a value then the refspec"                    'git push -o ci.skip origin HEAD:main'
hb "--push-option=<v> then a protected refspec"           'git push --push-option=x origin task/1-x HEAD:main'
hb "force flag clustered with another"                    'git push -fu origin task/1-x'
hb "force flag clustered after another"                   'git push -uf origin task/1-x'
oa "-C selecting the repository, task branch"             'git -C @WORK@ push origin task/1-x'
oa "-u flag"                                              'git push -u origin task/1-x'
oa "--set-upstream flag"                                  'git push --set-upstream origin task/1-x'
oa "--force-with-lease"                                   'git push --force-with-lease origin task/1-x'
oa "--force-with-lease=<ref>"                             'git push --force-with-lease=task/1-x origin task/1-x'
oa "--force-if-includes with lease"                       'git push --force-with-lease --force-if-includes origin task/1-x'
oa "bare HEAD on a task branch"                           'git push origin HEAD'
oa "-u with HEAD on a task branch"                        'git push -u origin HEAD'
oa "bash -c body, task branch"                            "bash -c 'git push origin task/1-x'"
oa "wrapper chain, task branch"                           'env GIT_X=1 command git push origin task/1-x'
ha "--force-with-lease prefix"                            'git push --force-with origin task/1-x'
ha "--delete a task branch"                               'git push --delete origin task/1-x'
ha "push with only a remote on a task branch"             'git push origin'
ha "no arguments at all"                                  'git push'
cls_end

# =============================================================================
cls "unresolved expansion fails closed"
# =============================================================================
hb "variable as the command word"                         'g=git; $g push origin task/1-x'
hb "quoted variable as the command word"                  'g=git; "$g" push origin task/1-x'
hb "braced variable as the command word"                  'g=git; ${g} push origin task/1-x'
hb "substitution as the command word"                     '$(echo git) push origin task/1-x'
hb "backtick substitution as the command word"            '`echo git` push origin task/1-x'
ob "glob character in a path-qualified command word"      '@GITGLOB@ push origin HEAD:main'
hb "dashed git-push form"                                 'git-push origin HEAD:main'
hb "variable inside the refspec"                          'git push origin task/$ID-x'
hb "braced variable inside the refspec"                   'git push origin "task/${ID}-x"'
hb "variable as the whole refspec"                        'git push origin "$REF"'
hb "variable as options"                                  'git push $OPTS origin task/1-x'
hb "variable as a long option"                            'git push --$O origin task/1-x'
hb "variable as a short option"                           'git push -$F origin task/1-x'
hb "brace expansion in the refspec"                       'git push origin task/{1,2}-x'
hb "substitution as the refspec"                          'git push origin $(git rev-parse --abbrev-ref HEAD)'
hb "substitution as the remote"                           'git push "$(echo origin)" task/1-x'
ob "nesting beyond the recursion bound"                   "$(c='git push origin HEAD:main'; for _ in 1 2 3 4 5 6; do c="$(printf 'bash -c %q' "$c")"; done; printf '%s' "$c")"
ob "nesting within the recursion bound"                   "$(c='git push origin HEAD:main'; for _ in 1 2 3; do c="$(printf 'bash -c %q' "$c")"; done; printf '%s' "$c")"
ha "variable in a non-push command"                       'echo $HOME'
ha "variable argument to a builtin git subcommand"        'git status $X'
ha "substitution argument to a builtin git subcommand"    'git log "$(git rev-parse HEAD)" --oneline'
ha "variable in a branch name for checkout"               'git checkout -b task/$ID-x'
ha "variable commit message"                              'git commit -m "$MSG"'
ha "variable file list for add"                           'git add $FILES'
ha "variable in a diff range"                             'git diff ${BASE}...HEAD'
ha "variable command word without any push text"          '$EDITOR notes.md'
ha "loop with a variable around git add"                  'for f in *.md; do git add "$f"; done'
ha "date substitution in a commit message"                'git commit -m "$(date)"'
cls_end

# =============================================================================
cls "alias / config / plumbing"
# =============================================================================
ob "in-command alias for push"                            'git -c alias.zz=push zz origin HEAD:main'
ob "in-command alias carrying the remote"                 "git -c alias.zz='push origin' zz HEAD:main"
ob "in-command shell alias"                               "git -c 'alias.zz=!git push origin HEAD:main' zz"
ob "in-command shell alias with a function and \"\$@\""   "git -c 'alias.zz=!f() { git push origin \"\$@\"; }; f' zz HEAD:main"
ob "persistent alias for push"                            'git zz origin HEAD:main' 'git config alias.zz push'
ob "persistent alias carrying the remote"                 'git zz HEAD:main' 'git config alias.zz "push origin"'
ob "persistent shell alias"                               'git zz' 'git config alias.zz "!git push origin HEAD:main"'
ob "persistent alias chain"                               'git zz origin HEAD:main' 'git config alias.yy push; git config alias.zz yy'
ob "persistent alias resolved through -C"                 'git -C @WORK@ zz origin HEAD:main' 'git config alias.zz push'
ob "alias written and used in one command"                'git config alias.zz push && git zz origin HEAD:main'
ob "persistent alias for push plumbing"                   'git zz @REMOTE@ HEAD:refs/heads/main' 'git config alias.zz send-pack'
ob "alias injected through numbered environment config"   'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.zz GIT_CONFIG_VALUE_0=push git zz origin HEAD:main'
ob "alias injected through the parameters variable"       "GIT_CONFIG_PARAMETERS=\"'alias.zz=push'\" git zz origin HEAD:main"
ob "alias injected through --config-env=…"                'ALIASV=push git --config-env=alias.zz=ALIASV zz origin HEAD:main'
ob "alias injected through --config-env …"                'ALIASV=push git --config-env alias.zz=ALIASV zz origin HEAD:main'
ob "in-command remote push refspec"                       'git -c remote.origin.push=HEAD:main push'
ob "in-command remote push refspec with a remote"         'git -c remote.origin.push=HEAD:main push origin'
ob "persistent remote push refspec"                       'git push' 'git config remote.origin.push HEAD:main'
ob "persistent remote push refspec with a remote"         'git push origin' 'git config remote.origin.push HEAD:main'
ob "persistent remote push wildcard"                      'git push' "git config remote.origin.push 'refs/heads/*:refs/heads/*'"
ob "remote push refspec injected through the environment" 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.push GIT_CONFIG_VALUE_0=HEAD:main git push'
ob "persistent push.default=matching"                     'git push' 'git config push.default matching'
ob "in-command push.default=matching with a remote"       'git -c push.default=matching push origin'
ob "persistent push.default=upstream tracking a protected branch" 'git push' 'git config push.default upstream; git branch -q --set-upstream-to=origin/main'
ob "bare push while a protected branch is checked out"    'git push' 'git checkout -q main'
ob "remote-only push while a protected branch is checked out" 'git push origin' 'git checkout -q main'
ob "HEAD refspec while a protected branch is checked out" 'git push origin HEAD' 'git checkout -q main'
ob "HEAD with -u while a protected branch is checked out" 'git push -u origin HEAD' 'git checkout -q main'
ob "@ refspec while a protected branch is checked out"    'git push origin @' 'git checkout -q main'
ob "plumbing: send-pack to a protected ref"               'git send-pack @REMOTE@ HEAD:refs/heads/main'
ob "plumbing: send-pack through -C"                       'git -C @WORK@ send-pack @REMOTE@ HEAD:refs/heads/main'
ob "plumbing: path-qualified send-pack"                   '@GITBIN@ send-pack @REMOTE@ HEAD:refs/heads/main'
hb "plumbing: send-pack to a task ref (blocked categorically)" 'git send-pack origin task/1-x'
hb "plumbing: http-push to a protected ref"               'git http-push http://example.invalid/r.git HEAD:main'
hb "plumbing: http-push to a task ref (blocked categorically)" 'git http-push http://example.invalid/r.git task/1-x'
hb "plumbing: dashed send-pack"                           'git-send-pack origin task/1-x'
hb "plumbing: dashed http-push"                           'git-http-push http://example.invalid/r.git task/1-x'
hb "config write: alias"                                  'git config alias.zz push'
hb "config write: alias, --local"                         'git config --local alias.zz push'
hb "config write: alias, --global"                        'git config --global alias.zz push'
hb "config write: shell alias value"                      'git -C /x config alias.zz "!git push origin HEAD:main"'
hb "config write: alias through --file"                   'git config --file .git/config alias.zz push'
hb "config write: alias key in mixed case"                'git config Alias.ZZ push'
hb "config write: remote push refspec"                    'git config remote.origin.push HEAD:main'
hb "config write: remote push refspec, --local"           'git config --local remote.origin.push HEAD:main'
hb "config write: remote push refspec, --add"             'git config --add remote.origin.push HEAD:main'
hb "config write: remote push refspec, --replace-all"     'git config --replace-all remote.origin.push HEAD:main'
hb "config write: remote pushurl"                         'git config remote.origin.pushurl /x/y'
hb "config write: push.default"                           'git config --global push.default matching'
hb "config write behind a -c option"                      'git -c core.x=y config alias.zz push'
ha "config read: --get alias"                             'git config --get alias.zz'
ha "config read: single key"                              'git config alias.zz'
ha "config read: regexp"                                  'git config --get-regexp "^alias\."'
ha "config read: list"                                    'git config --list'
ha "config read: push.default"                            'git config --global --get push.default'
ha "config write: unrelated key"                          'git config user.name "Atelier"'
ha "config write: unrelated key, --local"                 'git config --local user.email a@b.example'
ha "config write: pull.rebase"                            'git config pull.rebase true'
ha "config write: remote url"                             'git config remote.origin.url https://github.com/o/r.git'
ha "config removal: unset alias"                          'git config --unset alias.zz'
oa "persistent alias for status"                          'git st' 'git config alias.st status'
oa "in-command alias for status"                          'git -c alias.st=status st'
oa "persistent shell alias that is not a push"            'git hi' 'git config alias.hi "!echo hi"'
oa "persistent alias chain that is not a push"            'git co2' 'git config alias.co checkout; git config alias.co2 "co task/1-x"'
cls_end

bpp_finish "part A"

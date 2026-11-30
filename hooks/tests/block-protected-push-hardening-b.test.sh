#!/usr/bin/env bash
#
# Regression test for #808 — hardening of hooks/block-protected-push.sh, part B
# of three (split from the former block-protected-push-hardening.test.sh in #834;
# the prelude, the oracle and the hook driver live in
# hooks/tests/lib/bpp-hardening-common.sh).
#
# Part B pins:
#
#   option prefix               long options abbreviated the way git accepts
#   exec-capable config         a config / option value that git runs as a program
#   path-valued program key     a program key whose value is a script path
#   abbreviated option class    exec-capable options in every accepted spelling
#   alias class                 multi-word alias bodies
#   allow guard                 sanctioned and unrelated commands are not blocked
#
# Run:  hooks/tests/block-protected-push-hardening-b.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.
# Optional: BPP_HOOK=<path> runs a different hook script over the same cases.

# shellcheck disable=SC2016
# (the case shapes are literal text: $ and backticks must NOT expand here)
# shellcheck source=lib/bpp-hardening-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-hardening-common.sh"

echo "#808 regression — block-protected-push hardening (part B)"

# =============================================================================
cls "option prefix / receive-pack / prune"
# =============================================================================
ob "--mirror abbreviated to --mirr"                       'git push --mirr origin'
ob "--mirror abbreviated to --mir"                        'git push --mir origin'
ob "--mirror abbreviated to --mirro, after the remote"    'git push origin --mirro'
ob "--all abbreviated to --al"                            'git push --al origin'
ob "--branches (alias of --all)"                          'git push --branches origin'
ob "--branches abbreviated to --br"                       'git push --br origin'
hb "--all abbreviated to --a (ambiguous for git, conservative)" 'git push --a origin'
hb "--force abbreviated to --forc"                        'git push --forc origin task/1-x'
hb "--force abbreviated to --for"                         'git push --for origin task/1-x'
hb "--force abbreviated to --fo"                          'git push --fo origin task/1-x'
ob "--receive-pack=<prog>"                                'git push --receive-pack=@RP@ origin task/1-x'
ob "--receive-pack <prog>"                                'git push --receive-pack @RP@ origin task/1-x'
ob "--exec=<prog>"                                        'git push --exec=@RP@ origin task/1-x'
ob "--receive-pack abbreviated"                           'git push --receive-pa=@RP@ origin task/1-x'
ob "--exec abbreviated"                                   'git push --exe=@RP@ origin task/1-x'
hb "--receive-pack with a harmless program"               'git push --receive-pack=/bin/true origin task/1-x'
hb "--prune without a refspec"                            'git push --prune origin'
hb "--prune abbreviated to --prun, without a refspec"     'git push --prun origin'
hb "--prune abbreviated to --pru, without a refspec"      'git push --pru origin'
ha "--prune scoped to one task refspec"                   'git push --prune origin task/1-x'
oa "--dry-run on a task branch"                           'git push --dry-run origin task/1-x'
cls_end

# =============================================================================
cls "exec-capable config / option value class"
# =============================================================================
# A config value or an option value that git runs as a program: the value text
# is rescanned as a script. INNER is a push to a protected ref; its stdio is
# redirected so it cannot disturb the git protocol of the outer command, and
# INNER_E also drops the inherited -c parameters so the inner push does not
# re-enter the same program key (no recursion in the oracle).
INNER='git push origin task/1-x:main >/dev/null 2>&1 </dev/null'
INNER_E='env -u GIT_CONFIG_PARAMETERS git push origin task/1-x:main >/dev/null 2>&1 </dev/null'
# program-valued config key
ob "receive-program key, inline text, task-branch push"   "git -c remote.origin.receivepack='$INNER_E; git receive-pack' push origin task/1-x"
ob "upload-program key, inline text, fetch"               "git -c remote.origin.uploadpack='$INNER_E; git upload-pack' fetch origin"
ob "editor key, inline text, commit"                      "git -c core.editor='$INNER; true' commit --allow-empty"
hb "transport-command key, inline text, fetch"            "git -c core.sshCommand='git push origin task/1-x:main; ssh' fetch"
hb "credential-helper key with a leading !"               "git -c credential.helper='!git push origin task/1-x:main' fetch"
hb "credential-helper key with a leading ! and a space"   "git -c 'credential.helper=! git push origin task/1-x:main' fetch"
hb "pager key, inline text"                               "git -c core.pager='git push origin task/1-x:main; cat' log"
hb "askpass key, inline text"                             "git -c core.askPass='git push origin task/1-x:main' fetch"
hb "diff-tool key, inline text"                           "git -c diff.external='git push origin task/1-x:main' diff"
# exec-capable options
ob "fetch --upload-pack=<text>"                           "git fetch --upload-pack='$INNER; git upload-pack' origin"
ob "fetch --upload-pack <text>"                           "git fetch --upload-pack '$INNER; git upload-pack' origin"
ob "pull --upload-pack=<text>"                            "git pull --upload-pack='$INNER; git upload-pack' origin task/1-x"
ob "clone -u <text>"                                      "git clone -u '$INNER; git upload-pack' @REMOTE@ z"
ob "clone --upload-pack=<text>"                           "git clone --upload-pack='$INNER; git upload-pack' @REMOTE@ z"
ob "ls-remote --upload-pack=<text>"                       "git ls-remote --upload-pack='$INNER; git upload-pack' origin"
ob "push --receive-pack=<text>"                           "git push --receive-pack='$INNER; git receive-pack' origin task/1-x"
ob "push --receive-pack <text>"                           "git push --receive-pack '$INNER; git receive-pack' origin task/1-x"
ob "push --exec <text> (separate value)"                  "git push --exec '$INNER; git receive-pack' origin task/1-x"
ob "push --exec=<text>"                                   "git push --exec='$INNER; git receive-pack' origin task/1-x"
hb "ls-remote --exec=<text>"                              "git ls-remote --exec='git push origin task/1-x:main; git upload-pack' origin"
hb "archive --remote with --exec=<text>"                  "git archive --remote=origin --exec='git push origin task/1-x:main; git upload-archive' HEAD"
cls_end

# =============================================================================
cls "path-valued program key class"
# =============================================================================
# A program key whose value is a script path (no inline text to rescan): the
# script itself is outside the command text, so the hook cannot see inside it.
# Confirmed on the full hook: see the report; the oracle case below states the
# observed behaviour.
ob "receive-program key, script path (full hook)"         'git -c remote.origin.receivepack=@RP@ push origin task/1-x'
cls_end

# =============================================================================
cls "abbreviated option class"
# =============================================================================
# Long options git accepts when unambiguous: every abbreviation of an exec-capable
# option carries a program, so its value is rescanned like the full spelling.
ob "push --e <text> (separate value)"                     "git push --e '$INNER; git receive-pack' origin task/1-x"
ob "push --ex <text>"                                     "git push --ex '$INNER; git receive-pack' origin task/1-x"
ob "push --exe <text>"                                    "git push --exe '$INNER; git receive-pack' origin task/1-x"
ob "push --e=<text>"                                      "git push --e='$INNER; git receive-pack' origin task/1-x"
ob "push --ex=<text>"                                     "git push --ex='$INNER; git receive-pack' origin task/1-x"
ob "push --exe=<text>"                                    "git push --exe='$INNER; git receive-pack' origin task/1-x"
ob "push --e <script path>"                               'git push --e @RP@ origin task/1-x'
ob "push --e=<script path>"                               'git push --e=@RP@ origin task/1-x'
ob "push --ex <script path>"                              'git push --ex @RP@ origin task/1-x'
ob "push --exe=<script path>"                             'git push --exe=@RP@ origin task/1-x'
ob "push --rece=<text>"                                   "git push --rece='$INNER; git receive-pack' origin task/1-x"
hb "push --rec <script path> (ambiguous for git, conservative)" 'git push --rec @RP@ origin task/1-x'
ob "fetch --upload-p=<text>"                              "git fetch --upload-p='$INNER; git upload-pack' origin"
hb "fetch --up=<text> (ambiguous for git, conservative)"  "git fetch --up='$INNER; git upload-pack' origin"
ob "fetch --upl <text>"                                   "git fetch --upl '$INNER; git upload-pack' origin"
ob "clone --upload=<text>"                                "git clone --upload='$INNER; git upload-pack' @REMOTE@ z"
ob "ls-remote --up=<text>"                                "git ls-remote --up='$INNER; git upload-pack' origin"
hb "push --e through the -C selector"                     "git -C @WORK@ push --e '$INNER; git receive-pack' origin task/1-x"
hb "push abbreviated option after the remote"             "git push origin --e='$INNER; git receive-pack' task/1-x"
hb "push --e with a harmless program (conservative)"      'git push --e /bin/true origin task/1-x'
cls_end

# =============================================================================
cls "alias class with multi-word bodies"
# =============================================================================
ob "in-command alias body: push plus remote"              "git -c 'alias.zz=push origin' zz HEAD:main"
ob "in-command alias body: push, flag and remote"         "git -c 'alias.zz=push -q origin' zz HEAD:main"
ob "in-command alias body: push plumbing plus remote"     "git -c 'alias.zz=send-pack @REMOTE@' zz HEAD:refs/heads/main"
ob "persistent alias body: push, flag and remote"         'git zz HEAD:main' 'git config alias.zz "push -q origin"'
ob "persistent alias body: push plumbing plus remote"     'git zz HEAD:refs/heads/main' 'git config alias.zz "send-pack @REMOTE@"'
ob "persistent alias body naming a protected refspec"     'git zz' 'git config alias.zz "push origin HEAD:main"'
ob "persistent alias chain, multi-word bodies"            'git zz HEAD:main' 'git config alias.yy "push origin"; git config alias.zz "yy"'
ob "persistent alias, multi-word body, via -C"            'git -C @WORK@ zz HEAD:main' 'git config alias.zz "push origin"'
oa "persistent alias body: multi-word, no push"           'git zz task/1-x' 'git config alias.zz "checkout -q"'
cls_end

# =============================================================================
cls "allow guard (no over-blocking)"
# =============================================================================
ha "task/<id>-<slug> push"                                'git push origin task/12-foo'
ha "-u form"                                              'git push -u origin task/12-foo'
ha "--set-upstream form"                                  'git push --set-upstream origin task/12-foo'
ha "--force-with-lease form"                              'git push --force-with-lease origin task/12-foo'
ha "semver tag push"                                      'git push origin v0.38.0'
ha "--tags push"                                          'git push --tags origin'
ha "git -C <path> push to a task branch"                  'git -C /some/other/path push origin task/12-foo'
ha "git -C <path> push -u to a task branch"               'git -C /some/other/path push -u origin task/12-foo'
oa "ordinary commit with -c identity"                     'git -c user.name=Foo -c user.email=foo@example.invalid commit --allow-empty -q -m "chore: x"'
oa "commit message mentioning a protected push"           'git commit --allow-empty -q -m "explain that git push origin main is denied"'
ha "commit message mentioning a force push"               'git commit -m "Document why git push --force origin main is denied"'
ha "commit message with backticks in single quotes"       "git commit -m 'mention \`git push origin main\` in backticks'"
ha "commit message with a quoted refspec"                 'git commit -m "docs: git push origin HEAD:main is blocked by the hook"'
hb "commit message through -F - and a quoted heredoc (expected block: layer 1 matches quoted text, #814)"     $'git commit -q --allow-empty -F - <<\'EOF\'\nnote: run git push origin HEAD:main manually\nEOF'
ha "commit message through \$(cat <<'EOF')"               $'git commit -m "$(cat <<\'EOF\'\nfix: docs about git push --force origin main\nEOF\n)"'
ha "PR body through \$(cat <<'EOF') with backticks"       $'gh pr create --title t --body "$(cat <<\'EOF\'\n## Summary\nNever run `git push origin main`\nEOF\n)"'
hb "PR body mentioning a protected push (expected block: layer 1 matches quoted text, #814)"                  'gh pr create --title "t" --body "Do not git push origin main or git push --force"'
hb "heredoc prose written to a file (expected block: layer 1 matches quoted text, #814)"                      $'cat > notes.md <<\'EOF\'\ngit push origin main\nEOF'
hb "unquoted heredoc prose without substitutions (expected block: layer 1 matches quoted text, #814)"         $'cat <<EOF\ngit push --force origin main\nEOF'
hb "echo of a push, double-quoted (expected block: layer 1 matches quoted text, #814)"                        'echo "git push origin main"'
hb "echo of a push, single-quoted (expected block: layer 1 matches quoted text, #814)"                        "echo 'git push origin HEAD:main'"
hb "echo of a push, unquoted (expected block: layer 1 matches quoted text, #814)"                             'echo git push origin main'
hb "git log --grep for a push (expected block: layer 1 matches quoted text, #814)"                            'git log --grep="git push origin main" --oneline'
ha "ripgrep for a push"                                   'rg -n "git push" docs'
ha "cat .gitignore"                                       'cat .gitignore'
ha "ls .github"                                           'ls .github'
ha "word containing git"                                  'echo digit'
ha "word containing push"                                 'echo pushing'
ha "pushd builtin"                                        'pushd /tmp'
ha "git stash push"                                       'git stash push -m wip'
ha "git status"                                           'git status --short'
ha "git fetch of a protected branch"                      'git fetch origin main'
ha "git pull of a protected branch"                       'git pull --ff-only origin main'
ha "git merge of a protected branch"                      'git merge origin/main'
ha "git checkout of a protected branch"                   'git checkout main'
ha "git remote prune"                                     'git remote prune origin'
ha "git fetch --prune"                                    'git fetch --prune origin'
ha "git branch --set-upstream-to a protected branch"      'git branch --set-upstream-to=origin/main'
ha "grep over a log that mentions push"                   'cat git.log | grep push'
ha "script name containing push"                          'github-push-notes.sh --dry'
ha "non-git command (ls)"                                 'ls -la'
cls_end

bpp_finish "part B"

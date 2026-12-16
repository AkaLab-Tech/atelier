#!/usr/bin/env bash
#
# Regression test for #838 — the fast path of hooks/block-protected-push.sh (the
# pre-filter that exits 0 before any analysis) must forward every command class
# whose deep-scan block does not need the literal word `git`. The old filter
# forwarded only on `git`, or on `push` beside a `$` / backtick, or on a glob; so
# a command that reaches a push through a name the parser resolves late was
# allowed without being looked at.
#
# The cases below carry NO helper segment naming git (unlike the #835 name
# boundary test): each command is the only segment, so a block here proves the
# fast path itself forwarded it.
#
# Block classes (inventory in the comment above the fast path of the hook):
#
#   case-fold and split git   `GIT`, `g\it`, `"g"it`: the lexer rejoins them
#   names_push, no git        an unresolved or glob command word with a push
#                             argument; a runner whose argument names push and
#                             whose other argument has an expansion
#   depth fail-closed         nesting past depth 4 around push-only text
#   echo / here-string        a single echo or <<< payload into a shell, no git word
#   printf composition        printf format and arguments that only form the push
#                             once a stdin-reading shell runs them
#
# Allow classes: ordinary commands with no git / push / printf shape, and data
# commands that merely mention push in prose (forwarded, then allowed).
#
# Hook-only cases: no oracle runs, nothing here moves a ref.
#
# Run:  hooks/tests/block-protected-push-prefilter.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# shellcheck disable=SC2016
# (the case shapes are literal text: $ and backticks must NOT expand here)
# shellcheck source=lib/bpp-hardening-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-hardening-common.sh"

echo "#838 regression — block-protected-push fast-path classes"

# =============================================================================
cls "case-folded and split git spelling, single command"
# =============================================================================
hb "upper-case GIT" 'GIT push origin main'
hb "mixed-case Git" 'Git push origin main'
hb "backslash-split g\it" 'g\it push origin main'
hb "quote-split \"g\"it" '"g"it push origin main'
hb "quote-split g\"i\"t refspec" 'g"i"t push origin HEAD:main'
hb "upper-case GIT send-pack" 'GIT send-pack @REMOTE@ main'
cls_end

# =============================================================================
cls "names_push word, no git in the text"
# =============================================================================
hb "glob command word, push to main" '/usr/bin/g?t push origin main'
hb "bracket glob command word" '/usr/bin/[g]it push origin main'
hb "star glob command word" '/usr/bin/g*t push origin main'
hb "variable command word" '$G push origin main'
hb "braced variable command word" '${G} push origin main'
hb "command word with substitution" '$(echo /usr/bin/g)?t push origin main'
hb "variable command word, upper-case PUSH" '$G PUSH origin main'
hb "variable command word, quote-split push" '$G pu"sh" origin main'
hb "variable command word, backslash-split push" '$G p\ush origin main'
hb "variable command word, send-pack" '$G send-pack @REMOTE@ main'
hb "glob command word, send-pack" '/usr/bin/g?t send-pack @REMOTE@ main'
hb "unlisted runner, push argument and expansion" 'zzrun push "$B"'
hb "unlisted runner, upper-case PUSH and expansion" 'zzrun PUSH "$B"'
hb "unlisted runner, send-pack and expansion" 'zzrun send-pack "$B"'
hb "unlisted runner, quote-split push and expansion" 'zzrun pu"sh" "$B"'
hb "unlisted runner, push and backtick" 'zzrun push `c`'
hb "command word naming push with expansion" 'push$X main'
hb "dashed http-push command word with expansion" 'http-push$X main'
cls_end

# =============================================================================
cls "depth fail-closed, push-only text"
# =============================================================================
hb "substitution nested past depth 4" 'echo $(echo $(echo $(echo $(echo $(echo push)))))'
hb "eval nested past depth 4" 'eval "eval \"eval \\\"eval \\\\\\\"eval \\\\\\\\\\\\\\\"echo push\\\\\\\\\\\\\\\"\\\\\\\"\\\"\""'
hb "mixed substitution and eval past depth 4" 'eval "$(echo $(echo $(echo $(echo $(echo send-pack)))))"'
cls_end

# =============================================================================
cls "printf composition into a stdin-reading shell"
# =============================================================================
hb "split format and arguments into bash" "printf '%s%s %s%s origin main\\n' gi t pu sh | bash"
hb "split into sh" "printf '%s%s %s%s origin main\\n' gi t pu sh | sh"
hb "split into zsh" "printf '%s%s %s%s origin main\\n' gi t pu sh | zsh"
hb "split into dash" "printf '%s%s %s%s origin main\\n' gi t pu sh | dash"
hb "split into ksh" "printf '%s%s %s%s origin main\\n' gi t pu sh | ksh"
hb "split into ash" "printf '%s%s %s%s origin main\\n' gi t pu sh | ash"
hb "split into bash -s" "printf '%s%s %s%s origin main\\n' gi t pu sh | bash -s"
hb "refspec to a protected branch" "printf '%s%s %s%s origin HEAD:%s\\n' gi t pu sh main | bash"
hb "format carries the git word, argument the subcommand" "printf 'git %s%s origin main\\n' pu sh | bash"
hb "send-pack plumbing variant" "printf '%s%s send-%s %s main\\n' gi t pack @REMOTE@ | bash"
hb "split into source" "printf '%s%s %s%s origin main\\n' gi t pu sh | source /dev/stdin"
hb "split into dot" "printf '%s%s %s%s origin main\\n' gi t pu sh | . /dev/stdin"
hb "upper-case PRINTF split" "PRINTF '%s%s %s%s origin main\\n' gi t pu sh | bash"
cls_end

# =============================================================================
cls "literal producers with no percent sign, pieced by trailing backslashes"
# =============================================================================
# The deep scan joins producer pieces with a newline after each and re-lexes, so a
# piece ending in a backslash joins the next one. No `%` is needed anywhere.
# The pieces split git and push, so the command text holds neither word, and none
# has a `%`. Each piece ends in a lone backslash: the real printf writes it with no
# newline, so the next piece's first character is escaped (`gi\` + `t pu\` + `sh`
# runs as `git push`); the deep scan's newline join reads it as a continuation.
hb "printf pieces into bash" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n'; } | bash"
hb "printf pieces into sh" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n'; } | sh"
hb "printf pieces into zsh" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n'; } | zsh"
hb "printf pieces into bash -s" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n'; } | bash -s"
hb "printf pieces into bash -s --" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n'; } | bash -s -- a"
hb "printf pieces into source /dev/stdin" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n'; } | source /dev/stdin"
hb "printf pieces into . /dev/stdin" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n'; } | . /dev/stdin"
hb "printf pieces as a process substitution" "bash <(printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n')"
hb "printf pieces, refspec to a protected branch split too" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin HEAD:ma\\'; printf 'in\\n'; } | bash"
hb "quote-split producer name pr\"int\"f" "{ pr\"int\"f 'gi\\'; pr\"int\"f 't pu\\'; pr\"int\"f 'sh origin main\\n'; } | bash"
hb "backslash-escaped producer name" "{ \\printf 'gi\\'; \\printf 't pu\\'; \\printf 'sh origin main\\n'; } | bash"
hb "single and double quoted producer names" "{ 'printf' 'gi\\'; \"printf\" 't pu\\'; 'printf' 'sh origin main\\n'; } | bash"
cls_end

# =============================================================================
cls "mixed producers building one script"
# =============================================================================
hb "printf pieces then a printf with a percent argument" "{ printf 'gi\\'; printf 't pu\\'; printf '%s origin main\\n' sh; } | bash"
cls_end

# =============================================================================
cls "echo and here-string producers, single command, no git or push word"
# =============================================================================
# Each command is the only segment. After quote and backslash stripping the text
# holds no git, push or send-pack word (`gi\\nt pu\\nsh` strips to `gint punsh`),
# so only the `echo` / `<<<` arms of the fast-path predicate forward it.
hb "echo into bash" "echo 'gi\\\\nt pu\\\\nsh origin main' | bash"
hb "here-string into bash" "bash <<< 'gi\\\\nt pu\\\\nsh origin main'"
cls_end

# =============================================================================
cls "allowed: the same pieced shapes with a task branch destination"
# =============================================================================
ha "printf pieces, task branch" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin task/1-x\\n'; } | bash"
ha "printf pieces, task branch refspec" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin HEAD:task/1-x\\n'; } | bash"
ha "printf pieces with a percent argument, task branch" "{ printf 'gi\\'; printf 't pu\\'; printf '%s origin task/1-x\\n' sh; } | bash"
ha "printf pieces with no stdin shell" "{ printf 'gi\\'; printf 't pu\\'; printf 'sh origin main\\n'; } | cat"
ha "echo into bash, task branch" "echo 'gi\\\\nt pu\\\\nsh origin task/1-x' | bash"
ha "here-string into bash, task branch" "bash <<< 'gi\\\\nt pu\\\\nsh origin task/1-x'"
cls_end

# =============================================================================
cls "allowed: producers that carry nothing"
# =============================================================================
ha "echo hello" 'echo hello'
ha "printf one line" "printf 'x\\n'"
ha "here-string into bash, plain command" "bash <<< 'ls'"
cls_end

# =============================================================================
cls "allowed: ordinary commands with no git, push or printf shape"
# =============================================================================
ha "ls with a variable" 'ls "$HOME"'
ha "echo with a variable" 'echo $VAR done'
ha "ls with a glob" 'ls src/*.ts'
ha "ls with a question-mark glob" 'ls file?.txt'
ha "echo with a brace list" 'echo {a,b,c}.txt'
ha "echo with a command substitution" 'echo $(date +%s)'
ha "cat with a bracket glob" 'cat [ab]*.md'
ha "printf without a stdin shell" "printf '%s\\n' \"\$X\""
ha "plain pwd" 'pwd'
cls_end

# =============================================================================
cls "allowed: prose mentioning push in a data command (forwarded, then allowed)"
# =============================================================================
ha "grep for the word push" 'grep -n push src/queue.ts'
ha "grep push with a variable file" 'grep -n push "$FILE"'
ha "gh pr comment body mentioning push" 'gh pr comment 12 --body "we push to staging after review"'
ha "echo prose with push" 'echo "remember to push the button"'
ha "printf prose with push piped to cat" "printf '%s\\n' 'push it' | cat"
cls_end

bpp_finish "prefilter classes"

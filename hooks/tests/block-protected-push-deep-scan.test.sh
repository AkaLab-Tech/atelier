#!/usr/bin/env bash
#
# Regression test for #907 — command shapes the deep scan of
# hooks/block-protected-push.sh (scan_script / scan_segment / payload producers)
# did not resolve to a push once the #838 pre-filter forwarded them. Five gap
# classes, each with block cases and allow near-misses:
#
#   1. expansion-only command word   the command word and the subcommand slot are
#                                    variables or substitutions; no literal git or
#                                    push word is in the segment
#   2. substitution into eval        a literal echo / printf inside $(...) builds the
#                                    command that eval, `bash -c` or the command word
#                                    runs
#   3. xargs-started shell           literal producer text piped to an xargs that
#                                    starts a shell, eval, source or a runner
#   4. echo continuation             echo pieces joined across lines by a trailing
#                                    backslash
#   5. printf escaped backslash      a printf piece whose escapes decode, left to
#                                    right, to a backslash right before a newline
#
# Hook-only cases (no oracle, no git repository work): each command is the only
# thing the hook sees, and the hook must block (exit 2) or allow (exit 0) it. In
# the case text a tilde stands for a single quote, so commands with single quotes
# read as plain single-quoted bash strings here.
#
# Run:  hooks/tests/block-protected-push-deep-scan.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# shellcheck disable=SC2016
# (the case shapes are literal text: $ and backticks must NOT expand here)
# shellcheck source=lib/bpp-hardening-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-hardening-common.sh"

echo "#907 regression — block-protected-push deep-scan gaps"

SQ="'"
hbq() { hb "$1" "${2//\~/$SQ}"; }
haq() { ha "$1" "${2//\~/$SQ}"; }

# =============================================================================
cls "1. command word built from expansions only"
# =============================================================================
hbq "variable command word and subcommand, protected destination" '$G $P origin main'
hbq "braced variables, refspec to a protected branch" '${G} ${P} origin HEAD:main'
hbq "quoted variables, force flag" '"$G" "$P" --force origin task/x'
hbq "variables, empty-source delete refspec" '$G $P origin :feature'
hbq "variables, plus refspec" '$G $P origin +task/x'
hbq "assignments in the script, same segment pair" 'G=git; P=push; $G $P origin main'
hbq "assignments on one line" 'G=git P=push; $G $P origin HEAD:main'
hbq "assignments split into fragments" 'G=g; I=it; P=pu; S=sh; $G$I $P$S origin main'
hbq "quoted fragments of the assigned words" 'G=g; I=it; P=pu; S=sh; "${G}${I}" "${P}${S}" origin main'
hbq "export of the assignments" 'export G=git P=push; $G $P origin main'
hbq "assignment from a literal substitution" 'G=$(printf ~gi%s~ t); P=pu$(echo sh); $G $P origin main'
hbq "assignment fragments, force flag and a task branch" 'G=g; I=it; P=pu; S=sh; $G$I $P$S -f origin task/x'
hbq "upper-case destination" '$G $P origin MAIN'
cls_end

# =============================================================================
cls "1. allowed: expansion-word commands with no push shape"
# =============================================================================
haq "editor variable and a file" '$EDITOR file.txt'
haq "pager variable and a file" '$PAGER README'
haq "editor variable and a file named like the branch plus an extension" '$EDITOR main.ts'
haq "assigned command word, plain option" 'G=ls; $G -l'
haq "command word variable, one argument that looks like a branch" '$CMD main'
haq "variables with a task branch destination" '$G $P origin task/1-x'
haq "variable command word with a substitution argument" '$EDITOR $(pwd)/notes.txt'
haq "command word from a substitution that prints a plain command" 'X=$(echo ls); $X -l'
haq "variables, tag destination" '$G $P origin v1.2.3'
cls_end

# =============================================================================
cls "2. literal producer output reaches eval or a shell through a substitution"
# =============================================================================
hbq "variable set from printf, then eval" 'r=$(printf ~git pu%s origin main~ sh); eval "$r"'
hbq "eval of a printf substitution" 'eval "$(printf ~git pu%s origin main~ sh)"'
hbq "eval of a printf substitution with two arguments" 'eval "$(printf ~%s %s origin main~ git push)"'
hbq "eval of a printf substitution and more words" 'eval "$(printf ~git pu%s~ sh) origin main"'
hbq "bash -c of a printf substitution" 'bash -c "$(printf ~git pu%s origin main~ sh)"'
hbq "sh -c of a printf substitution" 'sh -c "$(printf ~git pu%s origin main~ sh)"'
hbq "substitution as the command word" '$(printf ~git pu%s origin main~ sh)'
hbq "backtick substitution as the command word" '`printf ~git pu%s origin main~ sh`'
hbq "variable set from a backtick printf, then eval" 'r=`printf ~git pu%s origin main~ sh`; eval "$r"'
hbq "hex escapes in the printf format" 'eval "$(printf ~git\x20pu%s\x20origin\x20main~ sh)"'
hbq "octal escapes in the printf format" 'eval "$(printf ~git\040pu%s\040origin\040main~ sh)"'
hbq "echo -e with a hex escape inside the substitution" 'eval "$(echo -e ~git pu\x73h origin main~)"'
hbq "substitution of two printf commands" 'eval "$(printf ~git ~; printf ~pu%s origin main~ sh)"'
hbq "variable chain through eval" 'a=$(printf ~git pu%s~ sh); b="$a origin main"; eval "$b"'
hbq "unknown substitution in the command word of a segment that could be a push" '$(zzgen --push)'
cls_end

# =============================================================================
cls "2. allowed: substitutions that print a harmless command or are not run"
# =============================================================================
haq "eval of a printf substitution, plain command" 'eval "$(printf ~ls -l~)"'
haq "variable set from printf, plain command, eval" 'r=$(printf ~echo hi~); eval "$r"'
haq "eval of a printf substitution, task branch" 'eval "$(printf ~git pu%s origin task/1-x~ sh)"'
haq "printf output only echoed, never run" 'x=$(printf ~git pu%s origin main~ sh); echo "$x"'
haq "eval of an unrelated substitution" 'eval "$(ssh-agent -s)"'
haq "substitution command word that names nothing push-like" '$(zzgen --list)'
haq "command word substitution of a path" '$(pwd)/scripts/run.sh --fast'
haq "variable with a plain value, eval" 'r=ls; eval "$r -l"'
cls_end

# =============================================================================
cls "3. producer output reaches a shell started by xargs"
# =============================================================================
hbq "xargs -I with the replace-string as the -c body" 'printf ~git pu%s origin main\n~ sh | xargs -I X sh -c X'
hbq "xargs -I{} with a quoted placeholder body" 'printf ~git pu%s origin main\n~ sh | xargs -I{} bash -c ~{}~'
hbq "xargs sh -c with the body supplied by the input" 'printf ~git pu%s origin main~ sh | xargs sh -c'
hbq "xargs --replace= option" 'printf ~git pu%s origin main\n~ sh | xargs --replace=X sh -c X'
hbq "xargs -J option" 'printf ~git pu%s origin main\n~ sh | xargs -J X sh -c X'
hbq "xargs -a option before the shell" 'printf ~git pu%s origin main\n~ sh | xargs -a /dev/null bash'
hbq "xargs --arg-file option before the shell" 'printf ~git pu%s origin main\n~ sh | xargs --arg-file /dev/null bash'
hbq "xargs bash" 'printf ~git pu%s origin main\n~ sh | xargs bash'
hbq "xargs with value options and a shell" 'printf ~git pu%s origin main\n~ sh | xargs -n 1 -P 2 sh'
hbq "xargs eval" 'printf ~git pu%s origin main\n~ sh | xargs eval'
hbq "xargs source" 'printf ~git pu%s origin main\n~ sh | xargs source'
hbq "xargs and an unlisted runner" 'printf ~git pu%s origin main\n~ sh | xargs zzrun'
hbq "echo pieces into xargs sh -c" '{ echo ~git pu\~; echo ~sh origin main~; } | xargs -I X sh -c X'
hbq "here-string into xargs bash" 'xargs bash <<< ~git pu\sh origin main~'
cls_end

# =============================================================================
cls "3. allowed: xargs driving a data command, or a task branch payload"
# =============================================================================
haq "xargs -I with a task branch payload" 'printf ~git pu%s origin task/1-x\n~ sh | xargs -I X sh -c X'
haq "xargs echo with the same text" 'printf ~git pu%s origin main\n~ sh | xargs echo'
haq "xargs data command with a placeholder" 'printf ~a\n~ | xargs -I{} cp {} /tmp'
haq "xargs -n1 echo" 'printf ~a\nb\n~ | xargs -n1 echo'
haq "xargs wc" 'ls | xargs -I{} wc -l {}'
haq "printf text into xargs grep" 'printf ~push\n~ | xargs grep -n README'
haq "xargs shell with a plain payload" 'printf ~ls -l\n~ | xargs -I X sh -c X'
haq "xargs -a file option with a data command" 'xargs -a list.txt echo'
cls_end

# =============================================================================
cls "4. echo pieces joined by a trailing backslash"
# =============================================================================
hbq "two echo pieces, bash" '{ echo ~gi\~; echo ~t push origin main~; } | bash'
hbq "two echo pieces, sh" '{ echo ~gi\~; echo ~t push origin main~; } | sh'
hbq "two echo pieces, double-quoted escaped backslash" '{ echo "gi\\"; echo "t push origin main"; } | bash'
hbq "three echo pieces" '{ echo ~gi\~; echo ~t pu\~; echo ~sh origin main~; } | bash'
hbq "echo -e pieces, escaped backslash decodes to a continuation" '{ echo -e ~gi\\~; echo ~t push origin main~; } | bash'
hbq "echo pieces into bash -s" '{ echo ~gi\~; echo ~t push origin main~; } | bash -s'
hbq "echo pieces into source /dev/stdin" '{ echo ~gi\~; echo ~t push origin main~; } | source /dev/stdin'
hbq "echo pieces as a process substitution" 'bash <(echo ~gi\~; echo ~t push origin main~)'
hbq "echo -n piece then echo piece" '{ echo -n ~gi\~; echo ~t push origin main~; } | bash'
hbq "echo piece then printf piece" '{ echo ~gi\~; printf ~t push origin main\n~; } | bash'
hbq "echo pieces, refspec split too" '{ echo ~gi\~; echo ~t push origin HEAD:ma\~; echo ~in~; } | bash'
cls_end

# =============================================================================
cls "4. allowed: echo continuations that build nothing push-like"
# =============================================================================
haq "continuation builds a different command word" '{ echo ~a\~; echo ~b push origin main~; } | bash'
haq "continuation, task branch" '{ echo ~gi\~; echo ~t push origin task/1-x~; } | bash'
haq "continuation with no stdin shell" '{ echo ~gi\~; echo ~t push origin main~; } | cat'
haq "continuation, harmless git command" '{ echo ~gi\~; echo ~t status~; } | bash'
haq "echo prose ending in a backslash" 'echo ~path\\~ | cat'
haq "echo prose pieces into a shell" '{ echo ~hello\~; echo ~world~; } | bash'
cls_end

# =============================================================================
cls "5. printf piece with an escaped backslash before a newline"
# =============================================================================
hbq "two printf pieces" '{ printf ~gi\\\n~; printf ~t push origin main\n~; } | bash'
hbq "one printf format with the escapes" 'printf ~gi\\\nt push origin main\n~ | bash'
hbq "printf format with an argument" 'printf ~gi\\\n%s push origin main\n~ t | bash'
hbq "printf %b argument" 'printf ~%b~ ~gi\\\nt push origin main~ | bash'
hbq "octal escape for the backslash" 'printf ~gi\134\nt push origin main\n~ | bash'
hbq "hex escape for the backslash" 'printf ~gi\x5c\nt push origin main\n~ | bash'
hbq "printf pieces, second piece composed" '{ printf ~gi\\\n~; printf ~t pu%s origin main\n~ sh; } | bash'
hbq "printf format reused for several arguments" 'printf ~%s\\\n~ gi ~t push origin main~ | bash'
hbq "backslash-c earlier in the format, then the continuation" 'printf ~x\c\ngi\\\nt push origin main\n~ | bash'
hbq "backslash-c after a semicolon, same format" 'printf ~x\c;gi\\\nt push origin main\n~ | bash'
hbq "backslash-c in the format, argument before the continuation" 'printf ~%s\c\ngi\\\nt push origin main\n~ y | bash'
hbq "backslash-c in the format, plain push after it" 'printf ~x\c\ngit push origin main\n~ | bash'
hbq "printf pieces into sh" '{ printf ~gi\\\n~; printf ~t push origin main\n~; } | sh'
hbq "printf into source /dev/stdin" '{ printf ~gi\\\n~; printf ~t push origin main\n~; } | source /dev/stdin'
cls_end

# =============================================================================
cls "5. allowed: an escaped backslash that is not a continuation"
# =============================================================================
haq "two backslashes before the newline, then the rest" '{ printf ~gi\\\\\n~; printf ~t push origin main\n~; } | bash'
haq "continuation builds a harmless word" 'printf ~gi\\\ncheck\n~ | bash'
haq "continuation joins plain prose" 'printf ~echo done\\\n now\n~ | bash'
haq "pieces with a task branch" '{ printf ~gi\\\n~; printf ~t push origin task/1-x\n~; } | bash'
haq "pieces with no stdin shell" '{ printf ~gi\\\n~; printf ~t push origin main\n~; } | cat'
haq "%b argument stops at backslash-c, push-shaped text after it unseen" 'printf ~%b~ ~x\cgi\\\nt push origin main~ | bash'
haq "escaped backslash prose into cat" 'printf ~path\\\\\n~ | cat'
cls_end

bpp_finish "deep-scan classes"

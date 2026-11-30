#!/usr/bin/env bash
#
# Regression test for #835 — hooks/block-protected-push.sh must not treat a file
# name that merely contains the push word as a push, while still failing closed on
# every spelling that can still become the push entry point. The rule under test is
# names_push (the closed rule of the unresolved-runner and unresolved-command-word
# checks); these cases also pin the runner rule from #808.
#
# Each block class is exercised at three sites:
#
#   runner             an unlisted command runner whose argument names push and
#                      whose other argument still has an expansion
#   command word       an unresolved command word that itself names push
#   command-word arg   an argument that names push after an unresolved command word
#
# Block classes:
#
#   bare                    the bare subcommand word
#   quoted                  quoted or backslash-split spellings of it
#   dashed                  the dashed git / http entry-point forms
#   config                  config-key and alias-value forms
#   left expansion          a push run glued on its left to each expansion kind
#   left glob               a push run glued on its left to a glob character
#
# Allow classes: read-only commands that carry shell expansion and a file name
# with the push word inside it, plus patterns whose glob or expansion sits only to
# the right of the embedded word.
#
# Hook-only cases: no oracle runs, nothing here moves a ref.
#
# Run:  hooks/tests/block-protected-push-name-boundary.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# shellcheck disable=SC2016
# (the case shapes are literal text: $ and backticks must NOT expand here)
# shellcheck source=lib/bpp-hardening-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-hardening-common.sh"

echo "#835 regression — block-protected-push name boundary"

# trio <description> <word> <command-word form of the word> [prefix]
# Blocks the word at the three sites. The command-word form carries its own
# expansion or glob so the segment is an unresolved command word. The optional
# prefix is a separate harmless segment that names git: the hook's fast path
# lets a command through before any analysis unless it names git, a lower-case
# push beside a $ or backtick, or a glob, so a word the fast path never forwards
# (upper case, send-pack, a brace list) needs it to reach names_push at all.
trio() {
  local p="${4:-}"
  hb "$1 — runner argument" "${p}zzrun $2 \"\$B\""
  hb "$1 — unresolved command word" "${p}$3 main"
  hb "$1 — argument of an unresolved command word" "${p}\$G $2 main"
}
GITSEG='true git; '

# =============================================================================
cls "bare subcommand word"
# =============================================================================
trio "push" 'push' 'push$X'
trio "send-pack" 'send-pack' 'send-pack$X' "$GITSEG"
trio "upper-case PUSH" 'PUSH' 'PUSH$X' "$GITSEG"
cls_end

# =============================================================================
cls "quoted or backslash-split spellings"
# =============================================================================
trio "double-quote split" 'pu"sh"' 'pu"sh"$X'
trio "single-quoted whole word" "'push'" "'push'\$X"
trio "backslash split" 'p\ush' 'p\ush$X'
trio "quoted send-pack half" 'send-"pack"' 'send-"pack"$X' "$GITSEG"
cls_end

# =============================================================================
cls "dashed git / http entry-point forms"
# =============================================================================
trio "http-push" 'http-push' 'http-push$X'
trio "quoted git- prefix" '"git-"push' '"git-"push$X'
trio "quoted git-http- prefix" '"git-http-"push' '"git-http-"push$X'
trio "http-send-pack" 'http-send-pack' 'http-send-pack$X' "$GITSEG"
trio "quoted git- send-pack" '"git-"send-pack' '"git-"send-pack$X'
cls_end

# =============================================================================
cls "config-key and alias-value forms"
# =============================================================================
trio "alias value push" 'alias.p=push' 'alias.p=push$X'
trio "alias value git-push" 'alias.p=git-push' 'alias.p=git-push$X'
trio "remote push key" 'remote.origin.push=HEAD' 'remote.origin.push=$X'
trio "remote pushurl key" 'remote.origin.pushurl=u' 'remote.origin.pushurl=$X'
cls_end

# =============================================================================
cls "push run glued on the left to an expansion"
# =============================================================================
trio "dollar" '$Xpush' '$Xpush'
trio "backtick" '`c`ypush' '`c`ypush'
trio "open brace" '{ypush,b}' '{ypush,b}' "$GITSEG"
trio "close brace" '${X}ypush' '${X}ypush'
trio "brace-expansion list" '{a,b}ypush' '{a,b}ypush' "$GITSEG"
trio "open paren" "'(ypush)'" "'(ypush)'\$X"
trio "close paren" "'(c)ypush'" "'(c)ypush'\$X"
trio "masked dollar" "'\$X'ypush" "'\$X'ypush\$Y"
trio "masked backtick" "'\`c\`'ypush" "'\`c\`'ypush\$Y"
cls_end

# =============================================================================
cls "push run glued on the left to a glob"
# =============================================================================
trio "star" '*ypush' '*ypush'
trio "question mark" '?ypush' '?ypush'
trio "open bracket" '[ypush]' '[ypush]'
trio "close bracket" '[ab]ypush' '[ab]ypush'
cls_end

# =============================================================================
cls "allowed: file name with push inside it plus an expansion"
# =============================================================================
ha "awk field reference over a log" 'awk '"'"'{print $1}'"'"' autopush.log'
ha "awk braced program over a log" 'awk '"'"'{n++} END {print n}'"'"' notes-push.txt'
ha "awk program naming the file, field in command position" 'awk '"'"'$3 ~ /prepush/ {print $1}'"'"' hooks.log'
ha "awk program with a field as command word and the file as argument" 'awk '"'"'$1 prepush.log'"'"' hooks.log'
ha "sed -n with a variable file argument" 'sed -n 1,5p "$FILE" prepush-hook.sh'
ha "variable pager on the file" '$PAGER prepush.log'
ha "braced pager default on a hook file" '${PAGER:-less} .git/hooks/pre-push'
ha "hook script through a quoted-variable root" '"$CLAUDE_PLUGIN_ROOT"/hooks/block-protected-push.sh --help'
ha "hook script through a quoted-variable root, whole path quoted" '"$CLAUDE_PLUGIN_ROOT/hooks/block-protected-push.sh" --help'
ha "runner over a file in a directory" 'zzrun logs/autopush.log "$B"'
cls_end

# =============================================================================
cls "allowed: glob or expansion only to the right of the embedded word"
# =============================================================================
ha "star after the embedded word" 'zzrun autopush* "$B"'
ha "question mark after the embedded word" 'zzrun autopush? "$B"'
ha "bracket after the embedded word" 'zzrun autopush[0-9] "$B"'
ha "variable after the embedded word" 'zzrun prepush$N "$B"'
ha "braced variable after the embedded word" 'zzrun prepush${N}.sh "$B"'
ha "unresolved command word with the file right-glued" 'prepush$N main'
ha "unresolved command word, glob right of the embedded word" 'prepush* main'
ha "argument of an unresolved command word, glob right of the word" '$G pre-push* main'
cls_end

bpp_finish "name boundary"

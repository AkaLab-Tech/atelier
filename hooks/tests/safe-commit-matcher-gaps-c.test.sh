#!/usr/bin/env bash
#
# Regression test for #899 (part c: review-fix cycle 1) — fail-closed paths of
# hooks/safe-commit.sh.
#   1. A stdin-fed shell whose piped-in source cannot be rebuilt in full (a
#      group or <(...) before the pipe, a closer `}`/`fi`/`done`/`esac` that
#      starts the segment before the pipe, or a group after the pipe) takes the
#      whole command text as its record, as the pre-#899 baseline did.
#   2. The fallback path counts `git ... commit` pieces: more than one commit
#      plus any -C/--git-dir/--work-tree (or cd/pushd/popd on the whole-command
#      fallback) refuses as target-unresolved.
#
# Every case runs the current hook AND the pinned pre-#899 baseline
# (hooks/tests/fixtures/safe-commit-baseline, main at 9505606); see
# hooks/tests/lib/safe-commit-matcher-common.sh for the outcome classes and the
# two asserted properties (expected outcome; never weaker than the baseline in
# mode keep).
#
# bash-3.2 compatible. Run:  hooks/tests/safe-commit-matcher-gaps-c.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail
# shellcheck source=lib/safe-commit-matcher-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/safe-commit-matcher-common.sh"

echo "#899 stdin-fed shell whose source cannot be rebuilt: whole text, fail closed"
gc_case gated:p keep "c1 (echo 'git -C @P@ commit') | sh" \
  "(echo 'git -C @P@ commit') | sh"
gc_case gated:p keep "c2 { echo 'git -C @P@ commit'; } | sh" \
  "{ echo 'git -C @P@ commit'; } | sh"
gc_case gated:cwd keep "c3 (echo 'git commit') | bash" \
  "(echo 'git commit') | bash"
gc_case gated:cwd keep "c4 if true; then echo 'git commit'; fi | sh" \
  "if true; then echo 'git commit'; fi | sh"
gc_case gated:cwd keep "c5 for i in 1; do echo 'git commit'; done | sh" \
  "for i in 1; do echo 'git commit'; done | sh"
gc_case gated:cwd keep "c6 echo 'git commit' | (sh)" \
  "echo 'git commit' | (sh)"
gc_case gated:cwd keep "c7 cat <(echo 'git commit') | sh" \
  "cat <(echo 'git commit') | sh"
gc_case gated:cwd keep "c8 echo 'git commit' | (cat; sh)" \
  "echo 'git commit' | (cat; sh)"
gc_case gated:cwd keep "c9 echo 'git commit' | { sh; }" \
  "echo 'git commit' | { sh; }"
# cd before a group-fed shell: the baseline gated p; refusing is allowed.
gc_case unres keep "c10 cd p; (echo 'git commit') | sh" \
  "cd @P@; (echo 'git commit') | sh"

echo "#899 fallback counts commit pieces: more than one commit plus a target flag refuses"
gc_case unres fix "c11 arithmetic shift, commit then git -C @P@ commit" \
  'echo $((1<<2)); git commit -m a; git -C @P@ commit -m b'
gc_case unres fix "c12 arithmetic shift, git -C @P@ commit then commit" \
  'echo $((1<<2)); git -C @P@ commit -m a; git commit -m b'
gc_case unres fix "c13 stdin shell text with two commits, one -C" \
  "echo 'git commit -m a; git -C @P@ commit -m b' | sh"
# Over-count guard: "commit" inside a message is not a second commit.
gc_case gated:p keep "c14 arithmetic shift, one git -C @P@ commit, message says commit" \
  'echo $((1<<2)); git -C @P@ commit -m "fix commit bug"'

echo "#899 stdin-fed shell, non-literal source: whole text as the baseline (review-fix cycle 2)"
gc_case gated:cwd keep "c15 var then echo \$C | sh" \
  'C='"'"'git commit -m x'"'"'; echo "$C" | sh'
gc_case gated:cwd keep "c16 printf > file; sh < file" \
  "printf 'git commit -m x' > s.sh; sh < s.sh"
gc_case gated:cwd keep "c17 subshell var then echo | sh" \
  '( C='"'"'git commit -m x'"'"'; echo "$C" | sh )'
gc_case gated:cwd keep "c18 sh < f written earlier" \
  "echo 'ls' > s.sh; echo 'git commit -m x' >> s.sh; sh < s.sh"
gc_case gated:cwd keep "c19 sh <<< \$C" \
  'C='"'"'git commit -m x'"'"'; sh <<< "$C"'
gc_case gated:cwd keep "c20 bash -s < f" \
  "printf 'git commit -m x' > s.sh; bash -s < s.sh"
gc_case gated:cwd keep "c21 cat f | sh" \
  "printf 'git commit -m x' > s.sh; cat s.sh | sh"
gc_case gated:cwd keep "c22 exec sh < f" \
  "printf 'git commit -m x' > s.sh; exec sh < s.sh"
gc_case gated:cwd keep "c23 source /dev/stdin <<< \$C" \
  'C='"'"'git commit -m x'"'"'; source /dev/stdin <<< "$C"'
gc_case gated:cwd keep "c24 echo \$C | \$(command -v sh)" \
  'C='"'"'git commit -m x'"'"'; echo "$C" | $(command -v sh)'
gc_case gated:cwd keep "c25 exec < f; sh" \
  "printf 'git commit -m x' > s.sh; exec < s.sh; sh"
gc_case gated:cwd keep "c26 unquoted heredoc whose body is \$C" \
  'C='"'"'git commit -m x'"'"'; sh <<Z'"${NL}"'$C'"${NL}"'Z'
gc_case gated:cwd keep "c27 echo \$C | . /dev/stdin" \
  'C='"'"'git commit -m x'"'"'; echo "$C" | . /dev/stdin'
gc_case gated:cwd keep "c28 echo literal | tee | sh" \
  "echo 'git commit' | tee /dev/null | sh"
# Baseline gated cwd; refusing is allowed under never-weaker.
gc_case unres keep "c29 var with cd, here-string to bash" \
  'X='"'"'cd @P@; git commit'"'"'; bash <<< "$X"'
# A shell with no pipe starts from whole text: a later direct commit is seen.
gc_case gated:cwd fix "c30 plain sh then git -c a=b commit" \
  "sh; git -c a=b commit"

echo "#899 known shared gap: the baseline also skips these (separate follow-up)"
gc_case none keep "c31 xargs sh -c (known gap, baseline also none)" \
  'C='"'"'git commit -m x'"'"'; echo "$C" | xargs sh -c'
gc_case none keep "c32 pipe into \"\$SHELL\" (known gap, baseline also none)" \
  'C='"'"'git commit -m x'"'"'; echo "$C" | "$SHELL"'
gc_case none keep "c33 sed between echo and sh (known gap, baseline also none)" \
  'echo '"'"'git co'"'"' | sed '"'"'s/$/mmit -m x/'"'"' | sh'

# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "c34 echo -e hex escape builds commit, piped to sh" \
  "echo -e 'git -C @P@ c\\x6fmmit -m a' | sh; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "c35 printf octal escape builds commit, piped to sh" \
  "printf 'git -C @P@ c\\157mmit -m a' | sh; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "c36 printf %c builds commit, piped to sh" \
  "printf 'git -C @P@ c%cmmit -m a' o | sh; echo commit"

gc_finish "#899 matcher-gap (part c)"

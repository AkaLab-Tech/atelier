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
gc_case gated:p keep "c1 (echo 'git -C p commit') | sh" \
  "(echo 'git -C @P@ commit') | sh"
gc_case gated:p keep "c2 { echo 'git -C p commit'; } | sh" \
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
gc_case unres fix "c11 arithmetic shift, commit then git -C p commit" \
  'echo $((1<<2)); git commit -m a; git -C @P@ commit -m b'
gc_case unres fix "c12 arithmetic shift, git -C p commit then commit" \
  'echo $((1<<2)); git -C @P@ commit -m a; git commit -m b'
gc_case unres fix "c13 stdin shell text with two commits, one -C" \
  "echo 'git commit -m a; git -C @P@ commit -m b' | sh"
# Over-count guard: "commit" inside a message is not a second commit.
gc_case gated:p keep "c14 arithmetic shift, one git -C p commit, message says commit" \
  'echo $((1<<2)); git -C @P@ commit -m "fix commit bug"'

gc_finish "#899 matcher-gap (part c)"

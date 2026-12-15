#!/usr/bin/env bash
#
# Regression test for #899 (part d: review-fix cycle 3) — escape and format text
# in a pipe source (printf, echo -e, echo under sh) is not literal: the text as
# written can hide a commit, a `cd` or a second `-C`. See hooks/safe-commit.sh
# (cf_pipe_literal). Covers:
#   1. a stdin shell (`| sh`) whose source spells `cd`, `-C` or `commit` through
#      an escape or a format directive,
#   2. the interpreter path (`| python3`, `| node`, tee/cat chains) with the same
#      shapes (differential findings against the pinned baseline),
#   3. plain escape/format sources with no commit anywhere (must stay `none`).
#
# Every case runs the current hook AND the pinned pre-#899 baseline
# (hooks/tests/fixtures/safe-commit-baseline); see
# hooks/tests/lib/safe-commit-matcher-common.sh.
#
# bash-3.2 compatible. Run:  hooks/tests/safe-commit-matcher-gaps-d.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail
# shellcheck source=lib/safe-commit-matcher-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/safe-commit-matcher-common.sh"

echo "#899 stdin shell: escape/format spells cd, -C or commit"
# Baseline also gated cwd (the written text holds a literal commit and no visible
# cd): same tree as the baseline, a shared limit, not a regression.
gc_case gated:cwd keep "d1 printf octal spells cd, then commit" \
  "printf '\\143d @P@; git commit -m a' | sh"
# Both the cd and the commit are spelled by escapes: no literal commit survives
# in the text, the baseline skipped too (known shared gap).
gc_case none keep "d2 echo -e hex spells cd, commit spelled too" \
  "echo -e '\\x63d @P@; git c\\x6fmmit -m a' | sh"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:cwd.
gc_case unres fix "d3 printf %s spells -C, then commit" \
  "printf 'git %s @P@ commit -m a' -C | sh"
# The path comes from a format argument: not literal, refused as unresolved
# (the baseline refused too).
gc_case unres keep "d4 printf %s spells the path of a -C commit" \
  "printf 'git -C %s commit -m a' @P@ | sh"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "d5 tee chain, escape spells commit" \
  "printf 'git -C @P@ c\\157mmit -m a' | tee /dev/null | sh; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "d6 cat chain, format spells commit" \
  "printf 'git -C @P@ c%cmmit -m a' o | cat | sh; echo commit"
gc_case gated:p keep "d7 literal commit and an escape in the same source" \
  "printf 'git -C @P@ commit -m a\\n' | sh"

echo "#899 interpreter path: the same shapes (the full-text check now gates them)"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "d8 printf escape spells commit in python3 code" \
  "printf 'import os; os.system(\"git -C @P@ c\\157mmit -m a\")' | python3; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "d9 echo -e escape spells commit, piped to node" \
  "echo -e 'require(\"child_process\").execSync(\"git -C @P@ c\\x6fmmit -m a\")' | node; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "d10 printf format spells commit, tee then python3" \
  "printf 'import os; os.system(\"git -C @P@ c%cmmit -m a\")' o | tee /dev/null | python3; echo commit"
gc_case gated:p keep "d11 printf escape through cat then node" \
  "printf 'x c\\157mmit' | cat | node; git -C @P@ commit -m a"

echo "#899 negatives: escapes and formats with no commit anywhere stay as they were"
gc_case none keep "d12 printf %s hi | sh" \
  "printf '%s\\n' hi | sh"
gc_case none keep "d13 echo -e tab | sh" \
  "echo -e 'a\\tb' | sh"
gc_case none keep "d14 printf tab | python3" \
  "printf 'a\\tb' | python3"
gc_case none keep "d15 printf format | tee | node" \
  "printf '%s' x | tee /dev/null | node"

echo "#899 combos: a direct commit stays detected next to an escaped source"
gc_combo gated:cwd gated:cwd keep "d16 printf octal source" \
  "printf 'ls \\157' | sh"
gc_combo gated:cwd gated:cwd keep "d17 echo -e source" \
  "echo -e 'ls\\tx' | sh"

gc_finish "#899 matcher-gap (part d)"

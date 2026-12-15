#!/usr/bin/env bash
#
# Regression test for #902 — the `Y` branch of resolve_commit_targets (code a
# shell or interpreter reads from stdin) binds a single -C/--git-dir/--work-tree
# to the commit run, like the direct path. With -c/--no-pager/other global
# options between `git` and `-C`, or a -C that is not a literal path, the
# result is `unres` (never the cwd); a lone literal -C/--work-tree gates that
# path; no -C at all gates the cwd.
#
# Every case runs the current hook AND the pinned pre-#899 baseline
# (hooks/tests/fixtures/safe-commit-baseline); see
# hooks/tests/lib/safe-commit-matcher-common.sh.
#
# bash-3.2 compatible. Run:  hooks/tests/safe-commit-matcher-gaps-g.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail
# shellcheck source=lib/safe-commit-matcher-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/safe-commit-matcher-common.sh"

echo "#902 stdin shell: -C bound to the commit run"
gc_case unres keep "g1 git -c a=b -C p commit, into sh" \
  'echo '\''git -c a=b -C @P@ commit -m x'\'' | sh'
# Real outcome: unres (the baseline skipped it), the same as g1: a global
# option before -C is not bound to the commit run.
gc_case unres keep "g2 git --no-pager -C p commit, into bash" \
  'echo '\''git --no-pager -C @P@ commit -m x'\'' | bash'
gc_case unres keep "g3 tar -C p earlier, a stdin commit without -C" \
  'tar -C @P@ -cf /dev/null .; echo '\''git commit -m x'\'' | sh'
gc_case unres keep "g4 -C \"\$X\" is not a literal path" \
  'echo '\''git -C "$X" commit -m x'\'' | sh'
gc_case unres keep "g5 -C \$(pwd) is not a literal path" \
  'echo '\''git -C $(pwd) commit -m x'\'' | sh'
# --work-tree and --git-dir are refused earlier by the gate-bypass signature
# (rc 2, no marker, not a target-unresolved block), baseline and current alike;
# the case pins that they stay blocked.
gc_case "other(rc=2,marker=[])" keep "g6 --work-tree=\$P is not a literal path" \
  'echo '\''git --work-tree=$P commit -m x'\'' | sh'
gc_case "other(rc=2,marker=[])" keep "g7 --git-dir=\"\$D\" is not a literal path" \
  'echo '\''git --git-dir="$D" commit -m x'\'' | sh'

echo "#902 controls"
gc_case gated:p keep "g8 lone literal -C p, into sh" \
  'echo '\''git -C @P@ commit -m x'\'' | sh'
gc_case "other(rc=2,marker=[])" keep "g9 lone literal --work-tree=p, into sh" \
  'echo '\''git --work-tree=@P@ commit -m x'\'' | sh'
gc_case gated:cwd keep "g10 no -C at all, into sh" \
  'echo '\''git commit -m x'\'' | sh'

echo "#902 stdin interpreter"
gc_case unres keep "g11 python3 code with git -c a=b -C p commit" \
  'echo '\''import os; os.system("git -c a=b -C @P@ commit -m a")'\'' | python3'

gc_finish "#902 matcher-gap (part g)"

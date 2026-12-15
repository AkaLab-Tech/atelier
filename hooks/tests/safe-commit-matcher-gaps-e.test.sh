#!/usr/bin/env bash
#
# Regression test for #899 (part e: review-fix cycle 4) — a stdin-fed shell inside
# a re-lexed `bash -c`/`sh -c` payload falls back to the TOP-LEVEL command text,
# not to the payload's: a variable assigned outside the payload must stay visible
# to the match (hooks/safe-commit.sh, CF_TOP). Covers:
#   1. `| sh`, `| sh` after a `cd`, and `<<<` fed shells inside a payload,
#   2. a heredoc-fed shell inside a payload,
#   3. `| bash` inside a nested `bash -c 'sh -c ...'`,
#   4. the interpreter path (`| python3`) inside a payload,
#   5. negatives (no commit anywhere stays `none`).
#
# Every case runs the current hook AND the pinned pre-#899 baseline
# (hooks/tests/fixtures/safe-commit-baseline); see
# hooks/tests/lib/safe-commit-matcher-common.sh.
#
# bash-3.2 compatible. Run:  hooks/tests/safe-commit-matcher-gaps-e.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail
# shellcheck source=lib/safe-commit-matcher-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/safe-commit-matcher-common.sh"

echo "#899 variable-fed shell inside a payload (the variable is set outside)"
gc_case gated:cwd keep "e1 echo \$C | sh in bash -c" \
  'export C="git commit -m x"; bash -c '\''echo "$C" | sh'\'
# The hidden text holds a `cd` before the commit: the hook refuses it as
# unresolved (stricter than the baseline, which gated the cwd).
gc_case unres fix "e2 cd then echo \$C | sh in bash -c" \
  'export C="git commit -m x"; bash -c '\''cd @P@; echo "$C" | sh'\'
gc_case gated:cwd keep "e3 here-string in sh -c" \
  'export C="git commit -m x"; sh -c '\''sh <<< "$C"'\'
gc_case gated:cwd keep "e4 heredoc-fed shell in a payload" \
  $'export C="git commit -m x"; bash -c \'sh <<EOF\n$C\nEOF\n\''
gc_case gated:cwd keep "e5 | bash in a nested bash -c 'sh -c'" \
  'export C="git commit -m x"; bash -c '\''sh -c "echo \"\$C\" | bash"'\'

echo "#899 interpreter path inside a payload"
# Baseline skipped too (the interpreter path has no variable resolution: shared gap).
gc_case none keep "e6 echo \$C | python3 in bash -c" \
  'export C="git commit -m x"; bash -c '\''echo "$C" | python3'\'

echo "#899 negatives: no commit anywhere stays none"
gc_case none keep "e7 variable without a commit in a payload" \
  'export C="ls"; bash -c '\''echo "$C" | sh'\'
gc_case none keep "e8 literal payload without a commit" \
  "bash -c 'echo hi | sh'"

gc_finish "#899 matcher-gap (part e)"

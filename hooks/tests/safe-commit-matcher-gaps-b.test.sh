#!/usr/bin/env bash
#
# Regression test for #899 (part b: forms 4-6) — the commit matcher gaps left
# after #508.
#   Form 4  skipped commits: a stdin-fed shell (`echo ls | bash; git -c a=b
#           commit`) discarded every lexed commit, and a commit in or after a
#           `case` arm was skipped
#   Form 5  interpreter code fed through a longer pipe (`echo CODE | tee x |
#           python3`) was not detected
#   Form 6  `helper() { git commit; }; cd p; helper` validated the directory
#           where the function was defined, not the one it was called in
#
# Every case runs the current hook AND the pinned pre-#899 baseline
# (hooks/tests/fixtures/safe-commit-baseline, main at 9505606) on the same
# payload; see hooks/tests/lib/safe-commit-matcher-common.sh for the outcome
# classes and for the two asserted properties: the expected outcome, and
# "never weaker than the baseline" (mode keep) except on rows the baseline got
# wrong (mode fix).
#
# Row names (4a, 5c, 6d ...) are the rows of the #899 plan's table.
#
# bash-3.2 compatible. Run:  hooks/tests/safe-commit-matcher-gaps-b.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail
# shellcheck source=lib/safe-commit-matcher-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/safe-commit-matcher-common.sh"

echo "#899 form 4 — stdin-fed shell and case arms"
gc_case gated:cwd fix "4a echo ls | bash; git -c a=b commit" \
  'echo ls | bash; git -c a=b commit'
gc_case gated:cwd keep "4a' echo ls | bash; git commit" \
  'echo ls | bash; git commit'
gc_case gated:cwd fix "4a'' echo ls | sh; git --no-pager commit" \
  'echo ls | sh; git --no-pager commit'
gc_case gated:p fix "4c echo ls | bash; cd p && git commit" \
  'echo ls | bash; cd @P@ && git commit'
gc_case gated:p keep "4 git -C p commit after a stdin-fed shell" \
  'echo ls | bash; git -C @P@ commit'
# The shell's stdin carries a cd: the hidden code can change directory, so a
# commit in it is refused. The baseline gated cwd (wrong tree).
gc_case unres fix "4i echo 'cd p && git commit' | sh" \
  "echo 'cd @P@ && git commit' | sh"
# Existing behaviour that must not move.
gc_case gated:p keep "4 echo 'git -C p commit' | sh" \
  "echo 'git -C @P@ commit' | sh"
gc_case gated:p keep "4 bash heredoc carrying git -C p commit" \
  "bash <<'EOF'${NL}git -C @P@ commit${NL}EOF"
gc_case unres keep "4 bash heredoc with a cd then commit" \
  "bash <<'EOF'${NL}cd @P@${NL}git commit${NL}EOF"
gc_case gated:p keep "4 bash <<< 'git -C p commit'" \
  "bash <<< 'git -C @P@ commit'"
# `case`: a commit inside an arm, after the whole case, and with a cd.
gc_case gated:cwd fix "4d commit inside a case arm (git -c a=b commit)" \
  'case a in a) git -c a=b commit;; esac'
gc_case gated:cwd keep "4d' commit inside a case arm (git commit)" \
  'case a in a) git commit;; esac'
gc_case gated:cwd fix "4h commit after case ... esac" \
  'case a in a) :;; esac; git -c a=b commit'
gc_case gated:cwd keep "4h' plain commit after case ... esac" \
  'case a in a) :;; esac; git commit'
# 4f: the fallback refuses a `cd` that is not the first command. The baseline
# gated cwd (wrong tree).
gc_case unres fix "4f cd p && git commit inside a case arm" \
  'case a in a) cd @P@ && git commit;; esac'
# A cd that starts the text is the one construct, so the fallback reads it.
gc_case gated:p keep "4f' cd p first, then a case, then commit" \
  'cd @P@; case a in a) :;; esac; git commit'
# Nothing commits: nothing triggers.
gc_case none keep "4 none: echo ls | bash" \
  'echo ls | bash'
gc_case none keep "4 none: case arm without a commit" \
  'case a in a) echo hi;; esac'
gc_case none keep "4 none: echo ls | bash; git log" \
  'echo ls | bash; git log --oneline'
gc_case none keep "4 none: case arm with cd, no commit" \
  'case a in a) cd @P@;; esac'
gc_combo gated:cwd gated:cwd fix "4a" \
  'echo ls | bash; git -c a=b commit'
gc_combo gated:cwd gated:cwd fix "4d" \
  'case a in a) git -c a=b commit;; esac'
gc_combo gated:cwd gated:cwd fix "4h" \
  'case a in a) :;; esac; git -c a=b commit'
gc_combo unres unres fix "4f" \
  'case a in a) cd @P@ && git commit;; esac'
gc_combo unres unres fix "4i" \
  "echo 'cd @P@ && git commit' | sh"
gc_combo gated:cwd gated:cwd keep "4 none-form (echo ls | bash)" \
  'echo ls | bash'
gc_combo gated:cwd gated:cwd keep "4 none-form (case arm)" \
  'case a in a) echo hi;; esac'

echo "#899 form 5 — interpreter code through a longer pipe"
# CODE runs `git -C p commit`; the pipe has an extra stage between the echo and
# the interpreter. `|&` is treated as a pipe.
PY='import os; os.system("git -C @P@ commit")'
JS='require("child_process").execSync("git -C @P@ commit")'
gc_case gated:p fix "5a echo CODE | tee /dev/null | python3" \
  "echo '$PY' | tee /dev/null | python3"
gc_case gated:p fix "5c echo CODE | cat | node" \
  "echo '$JS' | cat | node"
gc_case gated:p fix "5d printf CODE | tee /dev/null | python3 -" \
  "printf '%s' '$PY' | tee /dev/null | python3 -"
gc_case gated:p fix "5 three stages before python3" \
  "echo '$PY' | tee /dev/null | cat | python3"
gc_case gated:p fix "5 echo CODE |& python3 - (|& is a pipe)" \
  "echo '$PY' |& python3 -"
gc_case gated:p keep "5 one-stage control: echo CODE | python3" \
  "echo '$PY' | python3"
gc_case gated:p keep "5 one-stage control: echo CODE | node" \
  "echo '$JS' | node"
# The interpreter's code is hidden but the lexed commit stays authoritative.
gc_case unres keep "5 pipe-fed code on p plus a lexed commit on cwd (two trees)" \
  "echo '$PY' | tee /dev/null | python3; git -c a=b commit"
gc_case unres keep "5 lexed commit on cwd before pipe-fed code on p (two trees)" \
  "git -c a=b commit; echo '$PY' | tee /dev/null | python3"
gc_case none keep "5 none: longer pipe, code without a commit" \
  "echo 'print(1)' | tee /dev/null | python3"
gc_case none keep "5 none: longer pipe into cat" \
  "echo hi | tee /dev/null | cat"
gc_case gated:cwd keep "5 pipe chain without an interpreter, then a direct commit" \
  'echo hi | tee /dev/null | cat; git -c a=b commit'
gc_combo unres unres keep "5a" \
  "echo '$PY' | tee /dev/null | python3"
gc_combo gated:cwd gated:cwd keep "5 none-form (no interpreter commit)" \
  "echo 'print(1)' | tee /dev/null | python3"

echo "#899 form 6 — a function whose body commits, called after a cd"
# 6a/6e/6d: the call site refuses (the base changed since the definition and
# the body's commit depended on it). The baseline gated the definition tree.
gc_case unres fix "6a helper() { git commit; }; cd p; helper" \
  'helper() { git commit; }; cd @P@; helper'
gc_case unres fix "6e function helper { git commit; }; cd p; helper" \
  'function helper { git commit; }; cd @P@; helper'
gc_case unres fix "6d cd p; helper() {...}; cd q; helper" \
  'cd @P@; helper() { git commit; }; cd @Q@; helper'
gc_case unres fix "6 function helper() { ... } spelling" \
  'function helper() { git commit; }; cd @P@; helper'
gc_case unres keep "6 f called inside a (cd p; f) subshell" \
  'f() { git commit; }; ( cd @P@; f )'
# 6b: no directory change between definition and call.
gc_case gated:cwd keep "6b helper() { git commit; }; helper" \
  'helper() { git commit; }; helper'
gc_case gated:cwd keep "6b' helper() { git -c a=b commit; }; helper" \
  'helper() { git -c a=b commit; }; helper'
# 6c: defined and never called still gates the definition tree (accepted
# over-trigger, as on the baseline).
gc_case gated:cwd keep "6c helper() { git commit; } never called" \
  'helper() { git commit; }; true'
gc_case gated:cwd keep "6c' helper() { git commit; }; cd p, never called" \
  'helper() { git commit; }; cd @P@; true'
# An absolute -C in the body does not depend on the base, so the call is fine.
gc_case gated:p keep "6 absolute -C in the body, called after cd q" \
  'f() { git -C @P@ commit; }; cd @Q@; f'
# A pipe after the body must not change how the body is read.
gc_case gated:cwd keep "6 f() { git commit; } | cat" \
  'f() { git commit; } | cat'
gc_case none keep "6 none: helper() { echo; }; cd p; helper" \
  'helper() { echo; }; cd @P@; helper'
gc_case none keep "6 none: helper without a commit, called after cd" \
  'helper() { git log --oneline; }; cd @P@; helper'
gc_combo unres unres fix "6a" \
  'helper() { git commit; }; cd @P@; helper'
gc_combo unres unres fix "6e" \
  'function helper { git commit; }; cd @P@; helper'
gc_combo unres unres fix "6d" \
  'cd @P@; helper() { git commit; }; cd @Q@; helper'
gc_combo gated:cwd gated:cwd keep "6b" \
  'helper() { git commit; }; helper'
# Before: the direct commit runs in cwd. After: the cd p ran before it.
gc_combo gated:cwd gated:p keep "6 none-form (helper() { echo; }; cd p; helper)" \
  'helper() { echo; }; cd @P@; helper'

gc_finish "#899 matcher-gap (part b)"

# safe-commit baseline fixture

Frozen copy of hooks/safe-commit.sh, hooks/lib/log-decision.sh and
hooks/lib/baseline-override-record.sh from commit
9505606 (main after #508 / PR #898, before #899). Used by
hooks/tests/safe-commit-matcher-gaps-{a,b,c,d}.test.sh (harness in
hooks/tests/lib/safe-commit-matcher-common.sh) as the fixed baseline for the
never-weaker comparison. Taken with `git show 9505606:<path>`; never a git ref
at test time.
Do not edit these files.

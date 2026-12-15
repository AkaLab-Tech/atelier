#!/usr/bin/env bash
#
# Regression test for #899 (part a: forms 1-3) — the commit matcher gaps left
# after #508.
#   Form 1  function body closed with `fi }` / `done }` / `} }` (the #898
#           regression: the body was not seen as closed, so a `cd` inside it
#           leaked into the commit's target tree)
#   Form 2  `<<` inside `$((...))` / `((...))` read as a heredoc, which skipped
#           the commit
#   Form 3  an unquoted heredoc containing `$(...)` sent the whole command to
#           the text match, which skipped the commit or guessed the wrong tree
#
# Every case runs the current hook AND the pinned pre-#899 baseline
# (hooks/tests/fixtures/safe-commit-baseline, main at 9505606) on the same
# payload; see hooks/tests/lib/safe-commit-matcher-common.sh for the outcome
# classes and for the two asserted properties: the expected outcome, and
# "never weaker than the baseline" (mode keep) except on rows the baseline got
# wrong (mode fix).
#
# Row names (1a, 2d, 3c ...) are the rows of the #899 plan's table.
#
# bash-3.2 compatible. Run:  hooks/tests/safe-commit-matcher-gaps-a.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail
# shellcheck source=lib/safe-commit-matcher-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/safe-commit-matcher-common.sh"

echo "#899 form 1 — function body closed with 'fi }' / 'done }' / '} }'"
# The function is never called: the commit targets the current directory.
gc_case gated:cwd fix "1a if/fi } then commit" \
  'f() { if true; then cd @Q@; fi }; git commit'
gc_case gated:cwd fix "1b same with git -c a=b commit" \
  'f() { if true; then cd @Q@; fi }; git -c a=b commit'
gc_case gated:cwd fix "1c while/done } then commit" \
  'f() { while true; do cd @Q@; break; done }; git commit'
gc_case gated:cwd fix "1c' for/done } then commit" \
  'f() { for i in 1; do cd @Q@; done }; git commit'
gc_case gated:cwd fix "1i nested braces '} }'" \
  'f() { { cd @Q@; } }; git commit'
# Called before the commit: the base after the call is unknown (the body may
# or may not have run its cd) so the commit is refused.
gc_case unres fix "1f if/fi } called, then commit" \
  'f() { if true; then cd @Q@; fi }; f; git commit'
gc_case unres keep "1f' while/done } called, then commit" \
  'f() { while true; do cd @Q@; break; done }; f; git commit'
gc_case unres keep "1f'' nested braces called, then commit" \
  'f() { { cd @Q@; } }; f; git commit'
# Controls that already worked on the baseline.
gc_case gated:cwd keep "1d 'fi; }' control" \
  'f() { if true; then cd @Q@; fi; }; git commit'
gc_case gated:cwd keep "1e 'cd q; }' control" \
  'f() { cd @Q@; }; git commit'
gc_case gated:cwd keep "1g subshell '(cd q) }' control" \
  'f() { (cd @Q@) }; git commit'
# 1h: the lexer gives up on the case arm ')', and the fail-closed fallback
# refuses a `cd` that is not the first command of the text. The baseline
# gated cwd; refusing is allowed by never-weaker, and is the rule-derived
# outcome of #899 (not the plan table's cwd).
gc_case unres keep "1h case/esac } then commit (fallback refuses the non-first cd)" \
  'f() { case a in a) cd @Q@;; esac }; git commit'
# No commit anywhere: nothing triggers.
gc_case none keep "1 none: 'fi }' body, no commit" \
  'f() { if true; then cd @Q@; fi }'
gc_case none keep "1 none: 'done }' body called, no commit" \
  'f() { while true; do cd @Q@; break; done }; f'
# A pipe after a body must not be confused with the closer: f() { git commit; } | cat
# is pinned as the commit in the body gating the definition tree.
gc_case gated:cwd keep "1 f() { git commit; } | cat (P record does not disturb name() detection)" \
  'f() { git commit; } | cat'
gc_case gated:cwd keep "1 f() { git commit; } | cat; git -c a=b commit" \
  'f() { git commit; } | cat; git -c a=b commit'
# Each closer shape combined with a direct `git -c k=v commit` on either side.
gc_combo gated:cwd gated:cwd fix "1a" \
  'f() { if true; then cd @Q@; fi }; git commit'
gc_combo gated:cwd gated:cwd fix "1c" \
  'f() { while true; do cd @Q@; break; done }; git commit'
gc_combo gated:cwd gated:cwd fix "1i" \
  'f() { { cd @Q@; } }; git -c a=b commit'
gc_combo unres unres fix "1f" \
  'f() { if true; then cd @Q@; fi }; f; git commit'
gc_combo gated:cwd gated:cwd fix "1 none-form (function only)" \
  'f() { if true; then cd @Q@; fi }'

echo "#899 form 2 — '<<' inside arithmetic is not a heredoc"
gc_case gated:cwd fix "2a quoted \"\$((1<<2))\" then git -c a=b commit" \
  'echo "$((1<<2))"; git -c a=b commit'
gc_case gated:cwd fix "2b unquoted \$((1<<2)) then git -c a=b commit" \
  'echo $((1<<2)); git -c a=b commit'
gc_case gated:cwd fix "2f (( x = 1<<2 )) then git -c a=b commit" \
  '(( x = 1<<2 )); git -c a=b commit'
gc_case gated:cwd fix "2 plain commit after arithmetic" \
  'echo $((1<<2)); git commit'
gc_case gated:cwd fix "2 arithmetic then git --no-pager commit" \
  'echo $((1<<2)); git --no-pager commit'
# 2d: the fallback refuses a `cd` that is not the first command; the baseline
# gated cwd (wrong tree). Refusing is the rule-derived outcome.
gc_case unres fix "2d arithmetic then cd p && git commit" \
  'echo $((1<<2)); cd @P@ && git commit'
gc_case unres fix "2d' quoted arithmetic then cd p && git commit" \
  'echo "$((1<<2))"; cd @P@ && git commit'
# A cd that is the first command, and a literal -C inside the commit run,
# resolve on the fallback path.
gc_case gated:p keep "2 cd p first, then arithmetic, then commit" \
  'cd @P@ && echo $((1<<2)) && git commit'
gc_case gated:p keep "2 arithmetic then git -C p -c a=b commit" \
  'echo $((1<<2)); git -C @P@ -c a=b commit'
# `-c k=v` before `-C`: the fallback's `-C` reader does not skip the separate
# argument of `-c`, so it refuses (fail closed) rather than resolving p.
gc_case unres keep "2 arithmetic then git -c a=b -C p commit (refused, never skipped)" \
  'echo $((1<<2)); git -c a=b -C @P@ commit'
gc_case none keep "2 none: quoted arithmetic only" \
  'echo "$((1<<2))"'
gc_case none keep "2 none: unquoted arithmetic only" \
  'echo $((1<<2))'
gc_case none keep "2 none: (( )) only" \
  '(( x = 1<<2 )); echo $x'
gc_case none keep "2 none: arithmetic and git log" \
  'echo $((1<<2)); git log --oneline'
gc_combo gated:cwd gated:cwd fix "2a" \
  'echo "$((1<<2))"; git -c a=b commit'
gc_combo gated:cwd gated:cwd fix "2f" \
  '(( x = 1<<2 )); git -c a=b commit'
gc_combo unres unres fix "2d" \
  'echo $((1<<2)); cd @P@ && git commit'
gc_combo gated:cwd gated:cwd keep "2 none-form (arithmetic only)" \
  'echo "$((1<<2))"'

echo "#899 form 3 — unquoted heredoc containing \$(...)"
# 3a: the baseline gated p (the `-C p` of an earlier `git log`); the commit
# has no -C, so the fallback refuses (the -C is not inside the commit run).
gc_case unres fix "3a git -C p log; heredoc with \$(pwd); git commit" \
  'git -C @P@ log; cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git commit'
# 3c: the commit used to be skipped.
gc_case gated:cwd fix "3c heredoc with \$(pwd); git -c a=b commit" \
  'cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git -c a=b commit'
gc_case gated:cwd fix "3 heredoc with \$(pwd); git commit" \
  'cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git commit'
gc_case gated:cwd fix "3 heredoc with backticks; git -c a=b commit" \
  'cat <<EOF'"$NL"'`pwd`'"$NL"'EOF'"$NL"'git -c a=b commit'
gc_case gated:cwd fix "3 heredoc <<-EOF with \$(pwd); git -c a=b commit" \
  'cat <<-EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git -c a=b commit'
# 3b: the baseline gated p; the fallback now refuses a non-first `cd`. The
# plan names this cost; unres is allowed by never-weaker.
gc_case unres keep "3b heredoc with \$(pwd); cd p && git commit (now refused)" \
  'cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'cd @P@ && git commit'
gc_case gated:p keep "3d heredoc with \$(pwd); git -C p commit" \
  'cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git -C @P@ commit'
gc_case gated:p keep "3e cd p first, heredoc with \$(pwd), git commit" \
  'cd @P@ && cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git commit'
# 3f: a heredoc whose only text is `git commit` still over-triggers on the
# fallback path and gates cwd (accepted over-trigger, as on the baseline).
gc_case gated:cwd keep "3f heredoc containing only the text 'git commit' (accepted over-trigger)" \
  'cat <<EOF'"$NL"'$(pwd) git commit'"$NL"'EOF'
gc_case none keep "3 none: heredoc with \$(pwd), no commit" \
  'cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'
gc_case none keep "3 none: heredoc with \$(pwd), then git log" \
  'cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git log --oneline'
# A quoted delimiter keeps the body literal; the lexer handles it, no fallback.
gc_case gated:cwd keep "3 quoted-delimiter heredoc then git -c a=b commit" \
  'cat <<'"'EOF'""$NL"'$(pwd)'"$NL"'EOF'"$NL"'git -c a=b commit'
gc_combo gated:cwd gated:cwd fix "3c" \
  'cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git -c a=b commit'
gc_combo unres unres fix "3a" \
  'git -C @P@ log; cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'"$NL"'git commit'
gc_combo gated:cwd gated:cwd keep "3 none-form (heredoc only)" \
  'cat <<EOF'"$NL"'$(pwd)'"$NL"'EOF'

gc_finish "#899 matcher-gap (part a)"

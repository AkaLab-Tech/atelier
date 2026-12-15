#!/usr/bin/env bash
#
# Regression test for #899 (part f: the 2026-12-15 plan amendment) — code a shell
# or interpreter reads from stdin is checked against the FULL top-level command
# text (CF_TOP), including inside nested `bash -c`/`sh -c` payloads. Target rule:
# `unres` when the full text holds a cd/pushd/popd word or more than one
# -C/--git-dir/--work-tree, otherwise the legacy target. Covers:
#   1. Form 4: a stdin-fed shell followed by `cd p && git commit` (gates p or unres),
#   2. Form 5: interpreter code through a longer pipe with a literal `-C p`
#      (gates p or unres, never cwd, never skipped),
#   3. the shapes the PR #900 reviewers raised: printf escapes and %c formats,
#      `echo -e`, an outer-variable `bash -c '... | sh'` payload, and
#      `echo | cat s.sh | sh`,
#   4. a run-time bound for the 3 KB and 18 KB synthetic commands of #508.
#
# Every case runs the current hook AND the pinned pre-#899 baseline
# (hooks/tests/fixtures/safe-commit-baseline); see
# hooks/tests/lib/safe-commit-matcher-common.sh.
#
# bash-3.2 compatible. Run:  hooks/tests/safe-commit-matcher-gaps-f.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail
# shellcheck source=lib/safe-commit-matcher-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/safe-commit-matcher-common.sh"

echo "#899 Form 4: stdin-fed shell, then cd p and a commit"
gc_case unres keep "f1 echo ls | bash; cd p && git commit" \
  'echo ls | bash; cd @P@ && git commit'
gc_case unres keep "f2 echo ls | sh; pushd p; git commit" \
  'echo ls | sh; pushd @P@; git commit'
gc_case unres keep "f3 cd p; echo ls | bash; git commit" \
  'cd @P@; echo ls | bash; git commit'

echo "#899 Form 5: interpreter code through a longer pipe, literal -C p"
gc_case gated:p keep "f4 echo CODE | tee | cat | python3" \
  'echo '\''import os; os.system("git -C @P@ commit -m a")'\'' | tee /dev/null | cat | python3'
gc_case gated:p keep "f5 printf CODE | cat | cat | tee | node" \
  'printf '\''require("child_process").execSync("git -C @P@ commit -m a")'\'' | cat | cat | tee /dev/null | node'
gc_case gated:p keep "f6 CODE through a pipe, a decoy commit after it" \
  'echo '\''import os; os.system("git -C @P@ commit -m a")'\'' | tee /dev/null | python3; echo commit'

echo "#899 reviewer shapes: escapes, %c formats and echo -e spelling commit (a literal commit word elsewhere triggers the hook, as in gaps-d)"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "f7 printf %c spells commit, -C literal, into sh" \
  "printf 'git -C @P@ c%cmmit -m a' o | sh; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "f8 printf octal spells commit, -C literal, tee then sh" \
  "printf 'git -C @P@ c\\157mmit -m a' | tee /dev/null | sh; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "f9 echo -e hex spells commit, -C literal, into bash" \
  "echo -e 'git -C @P@ c\\x6fmmit -m a' | bash; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "f10 printf %c spells commit, python3 through cat" \
  "printf 'import os; os.system(\"git -C @P@ c%cmmit -m a\")' o | cat | python3; echo commit"
# #902: now unres (stricter), the stdin-shell/interpreter text holds -C/--git-dir/--work-tree plus a commit word; was gated:p.
gc_case unres keep "f11 echo -e into node, literal -C p" \
  "echo -e 'require(\"child_process\").execSync(\"git -C @P@ c\\x6fmmit -m a\")' | node; echo commit"

echo "#899 reviewer shape: the variable is set OUTSIDE the nested payload"
gc_case gated:cwd keep "f12 C set outside, bash -c 'echo \$C | sh'" \
  'C="git commit -m x"; bash -c '\''echo "$C" | sh'\'
gc_case gated:p keep "f13 C with a literal -C p set outside, bash -c | sh" \
  'C="git -C @P@ commit -m x"; bash -c '\''echo "$C" | sh'\'
gc_case unres keep "f14 cd p outside, C set outside, bash -c | sh" \
  'cd @P@; C="git commit -m x"; bash -c '\''echo "$C" | sh'\'
gc_case unres keep "f15 C set outside, cd inside the payload, | sh" \
  'C="git commit -m x"; bash -c '\''cd @P@; echo "$C" | sh'\'
gc_case unres keep "f16 C with -C p outside, a second -C p inside the payload" \
  'C="git -C @P@ commit -m x"; bash -c '\''git -C @Q@ status; echo "$C" | sh'\'
gc_case gated:cwd keep "f17 outer variable through two payload levels" \
  'C="git commit -m x"; bash -c '\''sh -c "echo \"\$C\" | bash"'\'

echo "#899 reviewer shape: echo | cat s.sh | sh (the shell reads a file through cat)"
gc_case gated:cwd keep "f18 echo | cat s.sh | sh, direct commit after" \
  'echo hi | cat s.sh | sh; git commit -m a'
gc_case gated:p keep "f19 echo | cat s.sh | sh, git -C p commit after" \
  'echo hi | cat s.sh | sh; git -C @P@ commit -m a'
gc_case unres keep "f20 echo | cat s.sh | sh, cd p then commit" \
  'echo hi | cat s.sh | sh; cd @P@ && git commit -m a'
gc_case none keep "f21 echo | cat s.sh | sh, no commit anywhere" \
  'echo hi | cat s.sh | sh'

echo "#899 run time: the 3 KB and 18 KB synthetic commands of #508 stay bounded"
# A long chain of harmless segments ending in a commit. Timed on the normal path
# and with a stdin-fed shell in front (the whole-text check).
gc_time() {
  local label="$1" size="$2" with_pipe="$3" cmd="" seg="echo segment-padding-0123456789; " t0 t1 secs
  while [ "${#cmd}" -lt "$size" ]; do cmd="$cmd$seg"; done
  [ "$with_pipe" = 1 ] && cmd="echo ls | sh; $cmd"
  [ "$with_pipe" = 2 ] && cmd="echo \"unbalanced; $cmd"
  cmd="${cmd}git -C @P@ commit -m a"
  cases=$((cases + 1))
  t0=$(date +%s)
  gc_classify "$GC_NEW_ROOT" "$cmd"
  t1=$(date +%s)
  secs=$((t1 - t0))
  printf '  TIME: %s: %d bytes, %ds, outcome=%s\n' "$label" "${#cmd}" "$secs" "$GC_RESULT"
  if [ "$GC_RESULT" != "gated:p" ] && [ "$GC_RESULT" != "unres" ] && [ "$GC_RESULT" != "gated:cwd" ]; then
    fail "$label — outcome $GC_RESULT (expected a gate or a refusal)"
  elif [ "$secs" -gt 20 ]; then
    fail "$label — took ${secs}s (bound 20s)"
  else
    pass "$label [${secs}s, $GC_RESULT]"
  fi
}
gc_time "t5 3 KB, forced fallback (unbalanced quote)" 3000 2
gc_time "t6 18 KB, forced fallback (unbalanced quote)" 18000 2
gc_time "t1 3 KB command, lexed path" 3000 0
gc_time "t2 18 KB command, lexed path" 18000 0
gc_time "t3 3 KB command with a stdin shell in front" 3000 1
gc_time "t4 18 KB command with a stdin shell in front" 18000 1

gc_finish "#899 matcher-gap (part f)"

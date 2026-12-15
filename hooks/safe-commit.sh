#!/usr/bin/env bash
#
# atelier — PreToolUse hook on Bash. Runs the push gate (lint → typecheck
# → tests) before every `git commit` and blocks the commit when any of
# the three is red.
#
# Layered defence (PLAN.md §3 "Defense-in-depth", §6 push gate):
#   - Operators reach the push gate two ways:
#       1. Deliberately, via the `atelier:safe-commit` skill —
#          invoked by `pr-author` agent / `/atelier:finish-task` slash command.
#       2. Reflexively, when an agent just runs `git commit` without
#          first invoking the skill.
#   - This hook is the runtime safety net for case (2). It re-runs the
#     gate even when the skill already ran a moment ago — the cost is
#     duplicated work in the green path, but the alternative is a
#     skip-marker scheme that would be easy to spoof.
#
# Performance / timeout:
#   Lint + typecheck + tests can take minutes in real projects. Claude
#   Code's default hook timeout is 60s; this hook's hooks.json entry
#   bumps it to 600 s (10 minutes) to fit medium-sized projects.
#   For very long suites, the operator has three escape hatches:
#     - Override the timeout in the operator's own settings.local.json.
#     - Export `ATELIER_SKIP_SAFE_COMMIT=1` for a single shell session
#       (e.g. when the operator has just run the gate manually and wants
#       to commit a docs-only follow-up without re-running it).
#     - Use `git commit --no-verify` — already covered by the global
#       no-verify guardrail in operator-rules.md; that requires explicit
#       operator confirmation.
#
# Test scope (#399):
#   The agent chain commits two or three times per PR (implementer WIP,
#   pr-author, review-fix), and the full suite also runs in the deliberate
#   gate (`safe-commit` skill, run by pr-author before the push and by
#   tester) and in CI — so this reflexive net alone charges a project
#   several full suites per PR. A project may scope the `test` step of
#   THIS hook via `.atelier.json`:
#       "safeCommit": { "testScope": "full" | "changed" }
#   "full" (default, absent key, unknown value) runs `<pm> run test` as
#   before. "changed" runs `<pm> run test:changed` when package.json
#   defines that script (e.g. `vitest run --changed`, `jest --onlyChanged`)
#   and falls back to `test` — logged — when it does not. `lint` and
#   `typecheck` are never scoped. The push precondition in PLAN.md §6
#   is unchanged: the full suite still gates the push and the PR.
#
# Contract per Claude Code hooks reference (PreToolUse):
#   stdin  — JSON: { tool_name, tool_input: { command } }
#   exit 0 — allow the commit
#   exit 2 — block (stderr goes to Claude's context with the explanation)

# shellcheck disable=SC1003,SC2016 # the #504 lexer matches literal `\`, `$(` and backtick
set -uo pipefail

# shellcheck source=lib/log-decision.sh
source "${CLAUDE_PLUGIN_ROOT:?CLAUDE_PLUGIN_ROOT must be set by Claude Code}/hooks/lib/log-decision.sh"
# shellcheck source=lib/baseline-override-record.sh
source "${CLAUDE_PLUGIN_ROOT}/hooks/lib/baseline-override-record.sh"

HOOK_NAME="safe-commit"

# Escape hatch — operator-only, out-of-band affordance. This checks the
# hook's *environment* (a var the operator exported before invoking
# Claude Code, or set for a single shell session — see the header
# comment). It is NOT a substitute for the in-command bypass-signature
# refusal below: an inline `ATELIER_SKIP_SAFE_COMMIT=1 git commit …` never
# reaches this check (the hook runs as a separate process and receives
# the command as JSON on stdin — the Bash-tool shell's env does not
# persist into the hook), so an agent cannot smuggle the flag through
# here. Logged so a post-mortem can show every skip event.
if [ "${ATELIER_SKIP_SAFE_COMMIT:-0}" = "1" ]; then
  log_decision "$HOOK_NAME" "?" "" "allow" "skipped via ATELIER_SKIP_SAFE_COMMIT=1"
  exit 0
fi

# Read the payload.
input="$(cat 2>/dev/null || true)"

if ! command -v jq >/dev/null 2>&1; then
  log_decision "$HOOK_NAME" "?" "" "allow" "jq missing — hook degraded to allow"
  exit 0
fi

tool_name="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null || true)"
command_str="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null || true)"

# Only inspect Bash.
if [ "$tool_name" != "Bash" ]; then
  exit 0
fi
if [ -z "$command_str" ]; then
  exit 0
fi

# #504 — decide whether this command REALLY invokes `git … commit`, and
# which tree it commits to.
#
# History: the matcher used to be a glob over the whole command string
# (`*"git -C "*"commit"*` and friends), which fired on any text that merely
# contained those words — a `--jq '.commit_id'` filter, a heredoc, an
# `echo "git commit"` — and then guessed the target tree with regexes that
# silently fell back to `$PWD` whenever the path was unexpanded (`"$W"`,
# `~/wt`, `$(pwd)/wt`) or missing. The gate then validated the wrong tree and
# a red branch could be committed. Both halves are replaced:
#
#   1. A small pure-bash (3.2-compatible) lexer, `lx_*`, splits the command
#      into segments (`;` `&&` `||` `|` `&` newline, `(` `)`, `$(` and
#      backticks), honouring quotes and backslashes, dropping heredoc bodies,
#      and emitting dequoted words with an "expansion" flag (unquoted or
#      double-quoted `$`, a backtick, or a leading `~`). `bash|sh|zsh -c`
#      payloads and `eval` strings are lexed again, up to a small depth.
#   2. A segment is a commit when it has a word `git` (or `…/git`) and the
#      first non-option word after it is exactly `commit`; the git global
#      options that take an argument (-C, -c, --git-dir, --work-tree,
#      --namespace, --config-env, plus =value forms) are consumed so they can
#      sit in between. `git` need not be first (`FOO=1 git commit`, `env`,
#      `xargs`, `nohup`). Quoted text, heredoc bodies and `--jq` arguments
#      are single words / dropped, so they never match.
#   3. When the lexer is unsure (unbalanced quote, unterminated heredoc or
#      `$(`, nesting too deep) the text match (`legacy_matches`, any non-word
#      character after `commit`) decides, so a real commit is never skipped —
#      running the gate needlessly is accepted. Separately (#508), code the
#      lexer cannot see into does not make the whole command unsure: the lexed
#      commits stay authoritative. The body of an unquoted `${…}` is read as a
#      word (`lx_brace`), not as commands: every character is literal except
#      quotes, escapes, a nested `${…}` and `$(…)` / backtick parts, which are
#      lexed (so `git -c …` and `cd` apply there); `}` ends it. A body that
#      cannot be read (unterminated, too deep, a substitution that fails, a heredoc
#      left pending) never discards the segments lexed outside it: the outer
#      result follows the old rule (the body ends at the first `}`) and its text
#      is kept as an `X` record. The same holds for what only shows up later: a
#      shell reading stdin, or a `bash -c` / `eval` payload the lexer cannot
#      read, inside a body keeps the body's text as an `X` record instead of
#      making the whole command unsure. An interpreter (python/node/ruby/perl with inline code `-c`, `-e`, `-p`,
#      `-E`, `--eval`, `--print`, or a script from stdin: `-`, heredoc, pipe; an
#      option's argument such as `-r json` does not hide the flag, see
#      `cf_interpreter_code`) leaves an `X` record with its words (plus the pipe
#      source and heredoc bodies) in the segment stream. `resolve_commit_targets`
#      text-matches it (`legacy_matches`) where it runs: the target is its own
#      `-C`/`--git-dir`/`--work-tree`, resolved against the base in effect there
#      (cd/pushd/popd/subshells), else that base; an unresolved base refuses
#      (`target-unresolved`). Two different targets are refused by tgt_note.
#   4. `cd` and `pushd` set the base for later commits, also after a leading
#      reserved word (`if cd p; then`, `while cd p; do`, `{ cd p;`); `popd`
#      restores the previous base. A non-literal target, `pushd` without a
#      plain directory, or `popd` with no `pushd` leaves the base unresolved
#      (refused below, never `$PWD`). The base changes in a function body
#      (`name() { … }` or `function name { … }`, found by the `{` up to its `}`) are
#      undone at its `}`: defining a function does not move the base; calling
#      by name (`name`, as a command) a function whose body ran `cd`, `pushd`
#      or `popd` in its own shell (not inside a `( … )` of the body) leaves the
#      base unresolved; a body that changes no directory leaves it alone.
#   5. #899 — what the lexer cannot read never guesses a tree:
#        - `legacy_matches` also recognises `git <anything without ; & | newline>
#          commit` (`git -c k=v commit`, `git --no-pager commit`, `git  commit`).
#        - The whole-command fallback (`legacy_target` with cd=1) counts the
#          directory-selecting constructs (words `cd`/`pushd`/`popd`, options `-C`/
#          `--git-dir`/`--work-tree`, `lg_count`): none targets `$PWD`; exactly one
#          is read only when it is a `-C`/`--git-dir`/`--work-tree` inside the same
#          `git … commit` run or a `cd` that starts the text; anything else is
#          `target-unresolved`.
#        - A shell reading its script from stdin (`echo … | sh`, `bash <<EOF`)
#          leaves a `Y` record like the `X` one, additive to the lexed segments: a
#          `cd`/`pushd`/`popd` word or several `-C`/`--git-dir`/`--work-tree` in it
#          refuse, else its own option or the base in effect applies.
#        - A single `|` leaves a `P` record (skipped by `resolve_commit_targets`):
#          the segments joined by `P` are one pipeline, whose words are the source
#          text of an `X`/`Y` record. When the pipe source is not a plain run of
#          simple commands (a `( … )`/`{ … }` group, a closing `fi`/`done`, a
#          `<(…)`, a group after the pipe) its text cannot be rebuilt: the `Y`
#          record then carries the whole command text, as before #899.
#        - `legacy_target` refuses (target-unresolved) text with more than one
#          `git … commit` piece and any `-C`/`--git-dir`/`--work-tree` (and, for the
#          whole-command fallback, `cd`): which commit it selects cannot be told.
#        - In a function body the leading words `fi` `done` `esac` `}` of a segment
#          are consumed, each `}` closing a body (`if …; fi }`, `{ … } }`).
#        - A body whose commit depends on the base (no absolute `-C`/`--git-dir`/
#          `--work-tree`) is remembered with the base at its definition; calling it
#          (`name`) when the base differs, or is unresolved, refuses. It is not
#          re-resolved at the call: the definition tree is still gated as before.
#   6. Run time: a pre-filter exits early when `commit` is not a substring of
#      the command with quotes and backslashes removed; matching runs in byte
#      mode (`LC_ALL=C`, restored before the gate); the lexer scans for closing
#      delimiters in bounded chunks (`lx_find`) instead of copying the tail.
#
# The target tree is resolved from the matched segment and FAILS CLOSED: a
# value carrying an expansion, or a literal path that is not a directory, is
# "unresolved" and the commit is refused (see the `target-unresolved` block
# below) instead of validating `$PWD`. Commits in one command that resolve to
# different trees are refused the same way. A plain `git commit` (no -C, no
# `cd`) still targets `$PWD`.
# Any non-word character may follow `commit` (`)`, `"`, `'`, `}`, `;`, …) so
# `os.system("git commit")`, `$(git commit)` and `${X:-$(git commit)}` match.
LG_TXT=""
legacy_matches() {
  case "$LG_TXT" in
    *"git commit"|*"git commit"[!A-Za-z0-9_.-]*) return 0 ;;
    *"git -C "*"commit"|*"git -C "*"commit"[!A-Za-z0-9_.-]*) return 0 ;;
    *"--git-dir"*"commit"|*"--git-dir"*"commit"[!A-Za-z0-9_.-]*) return 0 ;;
    *"--work-tree"*"commit"|*"--work-tree"*"commit"[!A-Za-z0-9_.-]*) return 0 ;;
  esac
  # #899: a `git` word, then (within one piece: no `;` `&` `|` newline) a `commit`
  # word — `git -c k=v commit`, `git --no-pager commit`, `git  commit`.
  [[ "$LG_TXT" =~ $LG_RE ]]
}
LG_NL=$'\n'
LG_RE="(^|[[:space:](;&|\"'\`])([^[:space:];&|]*/)?git[^;&|${LG_NL}]*[^A-Za-z0-9_.-]commit(\$|[^A-Za-z0-9_.-])"
LG_RE_OPT="git[^;&|${LG_NL}]*(-C|--git-dir|--work-tree)[^;&|${LG_NL}]*[^A-Za-z0-9_.-]commit(\$|[^A-Za-z0-9_.-])"
LG_RE_REL="(-C|--git-dir|--work-tree)(=|[[:space:]]+)[^/[:space:]]"

# lg_count — count the directory-selecting constructs of LG_TXT (#899): the words
# `cd`/`pushd`/`popd` in LG_NCD, the options `-C`/`--git-dir`/`--work-tree`
# (`=` forms too) in LG_NOPT. Over-counting (a quoted word, `make -C`) only
# makes the callers refuse more, never less.
LG_NCD=0
LG_NOPT=0
LG_NCM=0
lg_count() {
  local toks
  toks="$(printf '%s' "$LG_TXT" | LC_ALL=C tr -cs 'A-Za-z0-9_.-' '\n')"
  LG_NCD="$(printf '%s\n' "$toks" | grep -cxE 'cd|pushd|popd')"
  LG_NOPT="$(printf '%s\n' "$toks" | grep -cxE -- '-C|--git-dir|--work-tree')"
  # `git … commit` pieces (one per `;` `&` `|` newline piece): the target of one
  # of several commits cannot be told from the text alone.
  LG_NCM=$(($(printf '%s\n' "$LG_TXT" | LC_ALL=C grep -oE 'git[^;&|]*[^A-Za-z0-9_.-]commit($|[^A-Za-z0-9_.-])' | wc -l)))
}

# Not \001: bash 3.2 does not split on it when it is in IFS.
US=$'\002'
TAB=$'\t'
SQ=$'\047'
LX_S=""
LX_I=0
LX_LEN=0
LX_POS=-1
LX_FAIL=0
LX_DEPTH=0
LX_OUT=()
LX_HD=()

# lx_find <char> <start> — set LX_POS to the index of the first <char> at or
# after <start> and return 0, or return 1 when there is none. Scans in bounded
# chunks instead of copying the whole tail of LX_S (that copy made lexing
# quadratic in the command size).
lx_find() {
  local ch="$1" p="$2" chunk head
  LX_POS=-1
  while [ "$p" -lt "$LX_LEN" ]; do
    chunk="${LX_S:p:512}"
    case "$chunk" in
      *"$ch"*)
        head="${chunk%%"$ch"*}"
        LX_POS=$((p + ${#head}))
        return 0
        ;;
    esac
    p=$((p + 512))
  done
  return 1
}

# lx_word_end / lx_seg_end act on the calling lx_body frame's locals
# (w wf winw segw) through bash's dynamic scoping. A segment's words are kept in
# an array and joined once: appending to one growing string copied it per word.
# shellcheck disable=SC2154
lx_word_end() {
  if [ "$winw" = 1 ]; then segw[${#segw[@]}]="$wf$w"; fi
  w=""
  wf=0
  winw=0
}

lx_seg_end() {
  local IFS="$US"
  lx_word_end
  if [ "${#segw[@]}" -gt 0 ]; then LX_OUT[${#LX_OUT[@]}]="S${segw[*]}"; fi
  segw=()
}

# Substitution `$( … )` / `` ` … ` ``: its body becomes its own segments
# (bracketed by "(" ")" markers); the raw source text is kept in the word so
# an unresolved value can be shown as written.
lx_subst() {
  local kind="$1" start="$LX_I"
  LX_OUT[${#LX_OUT[@]}]="("
  if [ "$kind" = paren ]; then
    LX_I=$((LX_I + 2))
    lx_body paren
  else
    LX_I=$((LX_I + 1))
    lx_body btick
  fi
  LX_OUT[${#LX_OUT[@]}]=")"
  w="$w${LX_S:start:LX_I-start}"
  wf=1
  winw=1
}

# Consume the bodies of the heredocs registered on the line just finished.
lx_heredocs() {
  local n=${#LX_HD[@]} k spec strip quoted delim line cmp found bstart=$LX_I
  for ((k = 0; k < n; k++)); do
    spec="${LX_HD[k]}"
    strip="${spec%%|*}"
    spec="${spec#*|}"
    quoted="${spec%%|*}"
    delim="${spec#*|}"
    found=0
    while [ "$LX_I" -lt "$LX_LEN" ]; do
      if lx_find $'\n' "$LX_I"; then
        line="${LX_S:LX_I:LX_POS-LX_I}"
        LX_I=$((LX_POS + 1))
      else
        line="${LX_S:LX_I}"
        LX_I=$LX_LEN
      fi
      cmp="$line"
      if [ "$strip" = 1 ]; then
        while [ "${cmp#"$TAB"}" != "$cmp" ]; do cmp="${cmp#"$TAB"}"; done
      fi
      if [ "$cmp" = "$delim" ]; then
        found=1
        break
      fi
      if [ "$quoted" = 0 ]; then
        case "$line" in
          *'$('* | *'`'*) LX_FAIL=1 ;;
        esac
      fi
    done
    [ "$found" = 1 ] || LX_FAIL=1
  done
  # The bodies, raw, for cf_collect (an interpreter may read them as code).
  LX_OUT[${#LX_OUT[@]}]="H${LX_S:bstart:LX_I-bstart}"
  LX_HD=()
}

# At `<<` (not `<<<`): read the delimiter word and register the heredoc.
lx_heredoc_start() {
  local p=$((LX_I + 2)) len=$LX_LEN strip=0 quoted=0 delim="" ch inner
  if [ "${LX_S:p:1}" = "-" ]; then
    strip=1
    p=$((p + 1))
  fi
  while [ "$p" -lt "$len" ]; do
    case "${LX_S:p:1}" in ' ' | "$TAB") p=$((p + 1)) ;; *) break ;; esac
  done
  while [ "$p" -lt "$len" ]; do
    ch="${LX_S:p:1}"
    case "$ch" in
      ' ' | "$TAB" | $'\n' | ';' | '|' | '&' | '(' | ')' | '<' | '>') break ;;
      "$SQ" | '"')
        if ! lx_find "$ch" $((p + 1)); then
          LX_FAIL=1
          return 0
        fi
        inner="${LX_S:p+1:LX_POS-p-1}"
        delim="$delim$inner"
        quoted=1
        p=$((LX_POS + 1))
        ;;
      '\')
        delim="$delim${LX_S:p+1:1}"
        quoted=1
        p=$((p + 2))
        ;;
      *)
        delim="$delim$ch"
        p=$((p + 1))
        ;;
    esac
  done
  if [ -z "$delim" ]; then
    LX_FAIL=1
    return 0
  fi
  LX_HD[${#LX_HD[@]}]="$strip|$quoted|$delim"
  LX_I=$p
}

# lx_brace <brace|dq> — LX_I at an unquoted `${` (brace) or inside a double-quoted
# string within one (dq). The body is a word, not a command list: every
# character is literal except `$(…)` and backtick parts (lexed by lx_subst) and
# quotes; the first unquoted, unescaped `}` ends a brace body. Returns 1 when
# the body cannot be read (unterminated, too deep, or a substitution failed).
LX_BRFAIL=0
LX_PB=$'["\\\\$`\'}]'
LX_PD=$'["\\\\$`]'
LX_PL=$'[\\\\\'"$`~# \t\n;|&()<]'
# lx_subst writes w/wf/winw of this frame (dynamic scoping); they are discarded.
# shellcheck disable=SC2034
lx_brace() {
  local mode="$1" w="" wf=0 winw=0 c n chunk plain
  LX_DEPTH=$((LX_DEPTH + 1))
  [ "$LX_DEPTH" -le 8 ] || return 1
  if [ "$mode" = brace ]; then LX_I=$((LX_I + 2)); else LX_I=$((LX_I + 1)); fi
  while [ "$LX_I" -lt "$LX_LEN" ]; do
    chunk="${LX_S:LX_I:512}"
    if [ "$mode" = brace ]; then plain="${chunk%%$LX_PB*}"; else plain="${chunk%%$LX_PD*}"; fi
    if [ -n "$plain" ]; then
      LX_I=$((LX_I + ${#plain}))
      continue
    fi
    c="${LX_S:LX_I:1}"
    case "$c" in
      '\') LX_I=$((LX_I + 2)) ;;
      "$SQ")
        lx_find "$SQ" $((LX_I + 1)) || return 1
        LX_I=$((LX_POS + 1))
        ;;
      '"')
        if [ "$mode" = dq ]; then
          LX_I=$((LX_I + 1))
          LX_DEPTH=$((LX_DEPTH - 1))
          return 0
        fi
        lx_brace dq || return 1
        ;;
      '}')
        LX_I=$((LX_I + 1))
        LX_DEPTH=$((LX_DEPTH - 1))
        return 0
        ;;
      '`')
        lx_subst btick
        [ "$LX_FAIL" = 1 ] && return 1
        ;;
      '$')
        n="${LX_S:LX_I+1:1}"
        if [ "$n" = "(" ]; then
          lx_subst paren
          [ "$LX_FAIL" = 1 ] && return 1
        elif [ "$n" = "{" ] && [ "$mode" = brace ]; then
          lx_brace brace || return 1
        else
          LX_I=$((LX_I + 1))
        fi
        ;;
    esac
  done
  return 1
}

# lx_body <top|paren|btick> — lex from LX_I until EOF / the closing `)` / the
# closing backtick, appending segment records to LX_OUT.
lx_body() {
  local mode="$1" w="" wf=0 winw=0 segw=() c n inner len=$LX_LEN chunk plain
  local start out0 hd0 dep0 wsave rest adv hdsave=()
  LX_DEPTH=$((LX_DEPTH + 1))
  if [ "$LX_DEPTH" -gt 8 ]; then
    LX_FAIL=1
    return 0
  fi
  while :; do
    [ "$LX_FAIL" = 1 ] && return 0
    if [ "$LX_I" -ge "$len" ]; then
      [ "$mode" = top ] || LX_FAIL=1
      break
    fi
    # Runs of ordinary characters and the spaces between them go in bulk
    # (per-character lexing was seconds on an 18 KB body; every substring of
    # LX_S costs time in proportion to its size, so words are peeled off the
    # small chunk instead).
    chunk="${LX_S:LX_I:512}"
    plain="${chunk%%$LX_PL*}"
    if [ -n "$plain" ]; then
      rest="$chunk"
      adv=0
      while :; do
        w="$w$plain"
        winw=1
        rest="${rest:${#plain}}"
        adv=$((adv + ${#plain}))
        [ "${rest:0:1}" = " " ] || break
        lx_word_end
        rest="${rest:1}"
        adv=$((adv + 1))
        plain="${rest%%$LX_PL*}"
        [ -n "$plain" ] || break
      done
      LX_I=$((LX_I + adv))
      continue
    fi
    c="${chunk:0:1}"
    case "$c" in
      '\')
        n="${chunk:1:1}"
        if [ -z "$n" ]; then
          LX_I=$((LX_I + 1))
        elif [ "$n" = $'\n' ]; then
          LX_I=$((LX_I + 2))
        else
          w="$w$n"
          winw=1
          LX_I=$((LX_I + 2))
        fi
        ;;
      "$SQ")
        if ! lx_find "$SQ" $((LX_I + 1)); then
          LX_FAIL=1
          return 0
        fi
        inner="${LX_S:LX_I+1:LX_POS-LX_I-1}"
        w="$w$inner"
        winw=1
        LX_I=$((LX_POS + 1))
        ;;
      '"')
        winw=1
        LX_I=$((LX_I + 1))
        while :; do
          [ "$LX_FAIL" = 1 ] && return 0
          if [ "$LX_I" -ge "$len" ]; then
            LX_FAIL=1
            return 0
          fi
          # Plain text up to the next special character goes in one step
          # (a per-character loop was seconds on an 18 KB message).
          chunk="${LX_S:LX_I:512}"
          plain="${chunk%%[\"\\\$\`]*}"
          if [ -n "$plain" ]; then
            w="$w$plain"
            LX_I=$((LX_I + ${#plain}))
            continue
          fi
          c="${LX_S:LX_I:1}"
          case "$c" in
            '"')
              LX_I=$((LX_I + 1))
              break
              ;;
            '\')
              n="${LX_S:LX_I+1:1}"
              case "$n" in
                '$' | '"' | '\' | '`')
                  w="$w$n"
                  LX_I=$((LX_I + 2))
                  ;;
                $'\n') LX_I=$((LX_I + 2)) ;;
                *)
                  w="$w\\"
                  LX_I=$((LX_I + 1))
                  ;;
              esac
              ;;
            '$')
              if [ "${LX_S:LX_I+1:1}" = "(" ]; then
                lx_subst paren
              else
                w="$w\$"
                wf=1
                LX_I=$((LX_I + 1))
              fi
              ;;
            '`') lx_subst btick ;;
            *)
              w="$w$c"
              LX_I=$((LX_I + 1))
              ;;
          esac
        done
        ;;
      '$')
        n="${chunk:1:1}"
        if [ "$n" = "(" ]; then
          lx_subst paren
        elif [ "$n" = "{" ]; then
          # The body is a word (see lx_brace). When it cannot be read, fall back
          # to the first `}` as before and keep its text as an `X` record.
          start=$LX_I
          out0=${#LX_OUT[@]}
          hd0=${#LX_HD[@]}
          dep0=$LX_DEPTH
          wsave="$w"
          if [ "$hd0" -gt 0 ]; then hdsave=("${LX_HD[@]}"); fi
          # B/E bracket the body's records for cf_collect (see there). The body
          # is readable only when it leaves the pending heredocs as it found
          # them: one it started (`<<` in `$((1<<2))`) would swallow the text
          # after it, and a newline in a `$(…)` in it would consume one that was
          # pending before.
          LX_OUT[${#LX_OUT[@]}]="B"
          if [ "$LX_BRFAIL" = 0 ] && lx_brace brace && [ "${#LX_HD[@]}" -eq "$hd0" ]; then
            LX_DEPTH=$dep0
            LX_OUT[${#LX_OUT[@]}]="E${LX_S:start:LX_I-start}"
            w="$wsave${LX_S:start:LX_I-start}"
          else
            LX_FAIL=0
            # Stays set: later bodies take the old rule at once, so a command
            # of many unreadable bodies is not re-scanned from each `${`.
            LX_BRFAIL=1
            LX_DEPTH=$dep0
            while [ "${#LX_OUT[@]}" -gt "$out0" ]; do unset "LX_OUT[${#LX_OUT[@]}-1]"; done
            LX_HD=()
            if [ "$hd0" -gt 0 ]; then LX_HD=("${hdsave[@]}"); fi
            if ! lx_find '}' "$start"; then
              LX_FAIL=1
              return 0
            fi
            inner="${LX_S:start:LX_POS-start+1}"
            LX_OUT[${#LX_OUT[@]}]="X$inner"
            w="$wsave$inner"
            LX_I=$((start + ${#inner}))
          fi
          wf=1
          winw=1
        else
          w="$w\$"
          wf=1
          winw=1
          LX_I=$((LX_I + 1))
        fi
        ;;
      '`')
        if [ "$mode" = btick ]; then
          LX_I=$((LX_I + 1))
          break
        fi
        lx_subst btick
        ;;
      '~')
        if [ "$winw" = 0 ]; then wf=1; fi
        w="$w~"
        winw=1
        LX_I=$((LX_I + 1))
        ;;
      '#')
        if [ "$winw" = 0 ]; then
          if lx_find $'\n' "$LX_I"; then LX_I=$LX_POS; else LX_I=$len; fi
        else
          w="$w#"
          LX_I=$((LX_I + 1))
        fi
        ;;
      ' ' | "$TAB")
        lx_word_end
        LX_I=$((LX_I + 1))
        ;;
      $'\n')
        lx_seg_end
        LX_I=$((LX_I + 1))
        if [ "${#LX_HD[@]}" -gt 0 ]; then lx_heredocs; fi
        ;;
      ';' | '|' | '&')
        lx_seg_end
        # A single `|` (also the one of `|&`) feeds the next segment's stdin: a `P`
        # record tells cf_collect which segments form one pipeline.
        if [ "$c" = '|' ] && [ "${chunk:1:1}" != '|' ] && [ "$LX_I" -gt 0 ] && [ "${LX_S:LX_I-1:1}" != '|' ]; then
          LX_OUT[${#LX_OUT[@]}]="P"
        fi
        LX_I=$((LX_I + 1))
        ;;
      '(')
        lx_seg_end
        LX_OUT[${#LX_OUT[@]}]="("
        LX_I=$((LX_I + 1))
        lx_body paren
        LX_OUT[${#LX_OUT[@]}]=")"
        ;;
      ')')
        if [ "$mode" = paren ]; then
          LX_I=$((LX_I + 1))
          break
        fi
        LX_FAIL=1
        return 0
        ;;
      '<')
        if [ "${chunk:0:3}" = "<<<" ]; then
          w="$w<<<"
          winw=1
          LX_I=$((LX_I + 3))
        elif [ "${chunk:0:2}" = "<<" ]; then
          lx_word_end
          lx_heredoc_start
        else
          w="$w<"
          winw=1
          LX_I=$((LX_I + 1))
        fi
        ;;
      *)
        w="$w$c"
        winw=1
        LX_I=$((LX_I + 1))
        ;;
    esac
  done
  lx_seg_end
  LX_DEPTH=$((LX_DEPTH - 1))
}

lx_run() {
  LX_S="$1"
  # A raw $US byte in the input must not act as a word separator (main's lexer
  # used \001 there, so a raw \002 was an ordinary character): make it ordinary.
  case "$LX_S" in *"$US"*) LX_S="${LX_S//"$US"/$'\001'}" ;; esac
  LX_LEN=${#LX_S}
  LX_I=0
  LX_FAIL=0
  LX_DEPTH=0
  LX_BRFAIL=0
  LX_OUT=()
  LX_HD=()
  lx_body top
  if [ "${#LX_HD[@]}" -gt 0 ]; then LX_FAIL=1; fi
}

# Split one "S" record body into SW_T (dequoted text) / SW_F (expansion flag).
SW_N=0
SW_T=()
SW_F=()
cf_split() {
  local s="$1" word IFS="$US" words=()
  SW_N=0
  SW_T=()
  SW_F=()
  [ -n "$s" ] || return 0
  # Every word has its flag character, so none is empty; splitting on $US in one
  # step is linear (peeling words off the front was quadratic on a long segment).
  set -f
  # shellcheck disable=SC2206
  words=($s)
  set +f
  for word in "${words[@]}"; do
    SW_F[SW_N]="${word:0:1}"
    SW_T[SW_N]="${word:1}"
    SW_N=$((SW_N + 1))
  done
}

# cf_base <word> — basename of a command word in CF_B. `##*/` is quadratic on
# a huge word (a long `$(…)` body); the basename of a huge word is its last 40
# characters up to a `/`, so a long path to a shell or interpreter is still
# recognised (a basename over 40 is no command name).
CF_B=""
cf_base() {
  CF_B="$1"
  if [ "${#CF_B}" -gt 1024 ]; then CF_B="${CF_B: -40}"; fi
  CF_B="${CF_B##*/}"
}

# If the split segment runs `bash|sh|zsh … -c <payload>` or `eval …`, set
# CF_PAYLOAD to the string to lex again and return 0.
CF_PAYLOAD=""
cf_shell_payload() {
  local k j t rest
  for ((k = 0; k < SW_N; k++)); do
    t="${SW_T[k]}"
    cf_base "$t"
    t="$CF_B"
    case "$t" in
      bash | sh | zsh | dash | ksh)
        for ((j = k + 1; j < SW_N; j++)); do
          case "${SW_T[j]}" in
            -c | -[!-]*c*)
              if [ $((j + 1)) -lt "$SW_N" ]; then
                CF_PAYLOAD="${SW_T[j+1]}"
                return 0
              fi
              return 1
              ;;
            -*) ;;
            *) return 1 ;;
          esac
        done
        return 1
        ;;
      eval)
        rest=""
        for ((j = k + 1; j < SW_N; j++)); do rest="$rest ${SW_T[j]}"; done
        CF_PAYLOAD="$rest"
        return 0
        ;;
    esac
  done
  return 1
}

# Does the split segment run a shell that reads its script from stdin (a
# heredoc, a pipe, `-s`, `-`, `< file`, `source /dev/stdin`)? The script text
# is then not visible to the lexer, so the caller keeps its text as a hidden `Y`
# record (legacy matcher + fail-closed target). Over-triggering is fine.
cf_reads_stdin_shell() {
  local k j t o
  for ((k = 0; k < SW_N; k++)); do
    case "${SW_T[k]}" in
      /dev/stdin | /dev/fd/0 | /proc/self/fd/0) return 0 ;;
    esac
  done
  for ((k = 0; k < SW_N; k++)); do
    t="${SW_T[k]}"
    cf_base "$t"
    t="$CF_B"
    case "$t" in
      bash | sh | zsh | dash | ksh)
        for ((j = k + 1; j < SW_N; j++)); do
          o="${SW_T[j]}"
          case "$o" in
            -c | -[!-]*c*) continue 2 ;;
            -s | -[!-]*s* | -) return 0 ;;
            -o | +o | -O | +O | --rcfile | --init-file) j=$((j + 1)) ;;
            -* | +*) ;;
            '<' | '>' | '<<<' | '>>' | [0-9]'<' | [0-9]'>') j=$((j + 1)) ;;
            [0-9]*[\<\>]* | \<* | \>*) ;;
            *) continue 2 ;;
          esac
        done
        return 0
        ;;
    esac
  done
  return 1
}

# Does the split segment run python/node/ruby/perl with inline code (`-c`,
# `-e`, `-p`, `-E`, `--eval`, `--print`) or with a script read from stdin (`-`,
# a heredoc or pipe, no script-path argument)? That code can shell out to
# `git commit` in a way the lexer cannot see. The code is not shell and is never
# re-lexed: the caller keeps its text as "hidden" (see cf_collect). Sets
# CF_ISTDIN=1 when the code comes from stdin. Over-triggering is fine.
CF_ISTDIN=0
cf_interpreter_code() {
  local k j t o kind
  CF_ISTDIN=0
  for ((k = 0; k < SW_N; k++)); do
    cf_base "${SW_T[k]}"
    t="$CF_B"
    case "$t" in
      python | python[0-9]* | pypy*) kind=py ;;
      node | nodejs) kind=node ;;
      ruby) kind=rb ;;
      perl) kind=pl ;;
      *) continue ;;
    esac
    for ((j = k + 1; j < SW_N; j++)); do
      o="${SW_T[j]}"
      case "$kind:$o" in
        py:-c | py:-[!-]*c*) return 0 ;;
        node:-e | node:-p | node:--eval | node:--print | node:--eval=* | node:--print=* | node:-[!-]*[ep]*) return 0 ;;
        rb:-e | rb:-[!-]*e*) return 0 ;;
        pl:-e | pl:-E | pl:-[!-]*[eE]*) return 0 ;;
        # An option with a separate argument must not hide the code flag after it.
        py:-W | py:-X | node:-r | node:--require | node:--import | node:--loader | node:--experimental-loader | node:--conditions | rb:-r | rb:-I | rb:-C | rb:-E | rb:-F | pl:-I)
          j=$((j + 1))
          continue
          ;;
      esac
      case "$o" in
        -)
          CF_ISTDIN=1
          return 0
          ;;
        -m) continue 2 ;;
        -* | +*) ;;
        '<' | '>' | '<<<' | '>>' | [0-9]'<' | [0-9]'>') j=$((j + 1)) ;;
        [0-9]*[\<\>]* | \<* | \>*) ;;
        *) continue 2 ;;
      esac
    done
    CF_ISTDIN=1
    return 0
  done
  return 1
}

# CF_WTXT = the words of the split segment (SW_*) joined by spaces.
CF_WTXT=""
cf_words() {
  local k
  CF_WTXT=""
  for ((k = 0; k < SW_N; k++)); do CF_WTXT="$CF_WTXT ${SW_T[k]}"; done
}

# CF_STXT = the words of the raw `S` records given as arguments, joined by spaces.
CF_STXT=""
cf_pipe_text() {
  local r
  CF_STXT=""
  for r in "$@"; do
    cf_split "${r#S}"
    cf_words
    CF_STXT="$CF_STXT$CF_WTXT"
  done
}

# Lex <string> and append its records to CF_REC, re-lexing shell payloads.
# Sets CF_FAIL=1 when the lexer is unsure (the text match then decides).
#
# Code the lexer cannot see into (#508) does NOT set CF_FAIL: the lexed commit
# segments stay authoritative and the hidden code's text is kept in the stream as
# an `X<text>` record, right after the segment that runs it, so
# `resolve_commit_targets` matches it (`legacy_matches`) against the base in
# effect there. The text is the interpreter segment's words (inline `-c`/`-e`
# code); for an interpreter that reads stdin also the previous segment's words (a
# pipe source) and the heredoc bodies that follow (`H` lexer records, appended to
# the pending `X` records; over-triggering is fine).
#
# #899: a shell that reads its script from stdin is treated the same way, with its
# own tag `Y` (the hidden code is shell, so it may change directory). The pipe
# source of an `X`/`Y` record is the whole pipeline before it: the lexer marks every
# single `|` with a `P` record, and the `S` segments joined by `P` records are the
# pipeline (`echo CODE | tee x | python3`).
CF_FAIL=0
CF_XPEND=()
CF_REC=()
CF_YN=()
CF_YW=()
CF_TOP=""

# Is the text plain literal (no expansion, backtick or input redirect)?
cf_lit() {
  case "$1" in *'$'* | *'`'* | *'<'*) return 1 ;; esac
  return 0
}

# Do the raw `S` records given feed text through unchanged: the first one
# echo/printf, the rest tee/cat, all literal? Anything else may build the script
# from a file or a transform, so the caller keeps the whole command text.
cf_pipe_literal() {
  local r idx=0
  for r in "$@"; do
    cf_split "${r#S}"
    cf_words
    cf_lit "$CF_WTXT" || return 1
    # echo -e, echo under sh and printf rewrite backslash escapes and `%` formats,
    # so the written text is not what the shell reads.
    case "$CF_WTXT" in *'\'* | *'%'*) return 1 ;; esac
    [ "$SW_N" -ge 1 ] || return 1
    cf_base "${SW_T[0]}"
    if [ "$idx" = 0 ]; then
      case "$CF_B" in echo | printf) ;; *) return 1 ;; esac
    else
      case "$CF_B" in tee | cat) ;; *) return 1 ;; esac
    fi
    idx=$((idx + 1))
  done
  return 0
}
cf_collect() {
  local str="$1" depth="$2" recs=() n i j rec payload prev="" x bd=0 bfail=0
  local chain=() pcont=0 pbrk=0 pclose=0
  if [ "$depth" -gt 3 ]; then
    CF_FAIL=1
    return 0
  fi
  [ "$depth" = 0 ] && CF_TOP="$str"
  lx_run "$str"
  if [ "$LX_FAIL" = 1 ]; then
    CF_FAIL=1
    return 0
  fi
  n=${#LX_OUT[@]}
  for ((i = 0; i < n; i++)); do recs[i]="${LX_OUT[i]}"; done
  for ((i = 0; i < n; i++)); do
    rec="${recs[i]}"
    if [ "${rec:0:1}" = H ]; then
      for j in ${CF_XPEND[@]+"${CF_XPEND[@]}"}; do
        if [ "${CF_REC[j]:0:1}" = Y ]; then
          # A heredoc body feeds the shell: narrow only when both are literal.
          if [ -n "${CF_YN[j]:-}" ] && cf_lit "${rec#H}"; then
            CF_REC[j]="${CF_YN[j]} ${rec#H}"
          else
            CF_REC[j]="${CF_YW[j]}"
          fi
        else
          CF_REC[j]="${CF_REC[j]} ${rec#H}"
        fi
      done
      CF_XPEND=()
      continue
    fi
    # B / E bracket the records of an unquoted `${…}` body (lx_body). Whatever
    # makes the whole command unsure inside it (a shell reading its script from
    # stdin, a payload the lexer cannot read) only keeps the body's text as an
    # `X` record at its E: the commands lexed outside it stay authoritative.
    case "$rec" in
      B)
        bd=$((bd + 1))
        continue
        ;;
      E*)
        bd=$((bd - 1))
        if [ "$bfail" = 1 ]; then
          bfail=0
          CF_REC[${#CF_REC[@]}]="X${rec#E}"
        fi
        continue
        ;;
      P)
        # A pipe: the segment before it feeds the next one's stdin.
        CF_REC[${#CF_REC[@]}]="P"
        # A pipe source that is not a plain run of simple commands (a group, a
        # closing `fi`/`done`/`}`, a `<(…)`) cannot be rebuilt as text: a shell
        # reading its script from stdin after it falls back to the whole text.
        if [ -z "$prev" ] || [ "$pclose" = 1 ]; then pbrk=1; fi
        pcont=1
        continue
        ;;
    esac
    CF_REC[${#CF_REC[@]}]="$rec"
    case "$rec" in
      S*)
        cf_split "${rec#S}"
        case "${SW_T[0]:-}" in '}' | fi | done | 'esac') pclose=1 ;; *) pclose=0 ;; esac
        if cf_shell_payload; then
          payload="$CF_PAYLOAD"
          CF_REC[${#CF_REC[@]}]="("
          cf_collect "$payload" $((depth + 1))
          CF_REC[${#CF_REC[@]}]=")"
          if [ "$CF_FAIL" = 1 ]; then
            [ "$bd" -gt 0 ] || return 0
            CF_FAIL=0
            bfail=1
          fi
        elif cf_reads_stdin_shell; then
          # The script is not visible to the lexer (#899): like interpreter code it
          # is kept as hidden text (`Y`, a shell: it may change directory), right
          # after the segment, with the whole pipeline that feeds it and any heredoc
          # bodies. The lexed segments stay authoritative.
          cf_words
          x="Y$CF_WTXT"
          yn=""
          CF_XPEND[${#CF_XPEND[@]}]=${#CF_REC[@]}
          # The narrow text (shell words + the pipe that feeds it + heredoc
          # bodies) is used only when all of it is plain literal text. Anything
          # that could bring the script from elsewhere (a `$` expansion, a backtick,
          # a `<` input redirect or `<(…)`, a source that is not echo/printf
          # through tee/cat) keeps the whole command text, as before #899.
          if [ "$pbrk" = 1 ] || ! cf_lit "$CF_WTXT"; then
            x="Y$CF_TOP"
          elif [ "$pcont" = 1 ]; then
            cf_pipe_text ${chain[@]+"${chain[@]}"}
            if cf_pipe_literal ${chain[@]+"${chain[@]}"}; then
              yn="$x$CF_STXT"
              x="$yn"
            else
              x="Y$CF_TOP"
            fi
          else
            # No pipe: the stdin is the caller's, a redirect or `exec` before it
            # may name a file. Narrow only once a literal heredoc body arrives.
            yn="$x"
            x="Y$CF_TOP"
          fi
          CF_YN[${#CF_REC[@]}]="$yn"
          CF_YW[${#CF_REC[@]}]="Y$CF_TOP"
          CF_REC[${#CF_REC[@]}]="$x"
          [ "$bd" -gt 0 ] && bfail=1
        elif cf_interpreter_code; then
          cf_words
          x="X$CF_WTXT"
          if [ "$CF_ISTDIN" = 1 ]; then
            CF_XPEND[${#CF_XPEND[@]}]=${#CF_REC[@]}
            if [ "$pcont" = 1 ]; then
              cf_pipe_text ${chain[@]+"${chain[@]}"}
              x="$x$CF_STXT"
            elif [ -n "$prev" ]; then
              cf_pipe_text "$prev"
              x="$x$CF_STXT"
            fi
          fi
          CF_REC[${#CF_REC[@]}]="$x"
        fi
        if [ "$pcont" = 1 ]; then chain[${#chain[@]}]="$rec"; else chain=("$rec"); fi
        pcont=0
        prev="$rec"
        ;;
      *)
        [ "$pcont" = 1 ] && pbrk=1
        prev=""
        chain=()
        pcont=0
        ;;
    esac
  done
}

# Is the split segment (SW_*) a `git … commit`? Fills CM_* with the path
# options found between `git` and `commit`, in order.
CM_CN=0
CM_CV=()
CM_CF=()
CM_WT=""
CM_WTF=0
CM_GD=""
CM_GDF=0
cf_find_commit() {
  local k j t
  for ((k = 0; k < SW_N; k++)); do
    case "${SW_T[k]}" in git | */git) ;; *) continue ;; esac
    CM_CN=0
    CM_CV=()
    CM_CF=()
    CM_WT=""
    CM_WTF=0
    CM_GD=""
    CM_GDF=0
    j=$((k + 1))
    while [ "$j" -lt "$SW_N" ]; do
      t="${SW_T[j]}"
      case "$t" in
        -C)
          [ $((j + 1)) -lt "$SW_N" ] || break
          CM_CV[CM_CN]="${SW_T[j+1]}"
          CM_CF[CM_CN]="${SW_F[j+1]}"
          CM_CN=$((CM_CN + 1))
          j=$((j + 2))
          ;;
        --work-tree)
          [ $((j + 1)) -lt "$SW_N" ] || break
          CM_WT="${SW_T[j+1]}"
          CM_WTF="${SW_F[j+1]}"
          j=$((j + 2))
          ;;
        --git-dir)
          [ $((j + 1)) -lt "$SW_N" ] || break
          CM_GD="${SW_T[j+1]}"
          CM_GDF="${SW_F[j+1]}"
          j=$((j + 2))
          ;;
        -c | --namespace | --config-env)
          [ $((j + 1)) -lt "$SW_N" ] || break
          j=$((j + 2))
          ;;
        --work-tree=*)
          CM_WT="${t#*=}"
          CM_WTF="${SW_F[j]}"
          j=$((j + 1))
          ;;
        --git-dir=*)
          CM_GD="${t#*=}"
          CM_GDF="${SW_F[j]}"
          j=$((j + 1))
          ;;
        -*) j=$((j + 1)) ;;
        [0-9]*[\<\>]* | \<* | \>*) j=$((j + 1)) ;;
        commit) return 0 ;;
        *) break ;;
      esac
    done
  done
  return 1
}

# rp_resolve <base> <value> <expansion-flag> — canonical directory in RP_OUT,
# or return 1 when the value is unresolvable (expansion, relative to an
# unknown base, or not an existing directory).
RP_OUT=""
rp_resolve() {
  local b="$1" v="$2" f="$3" p
  [ "$f" = 0 ] || return 1
  if [ -z "$v" ]; then
    RP_OUT="$b"
    [ -n "$b" ]
    return
  fi
  case "$v" in
    /*) p="$v" ;;
    *)
      [ -n "$b" ] || return 1
      p="$b/$v"
      ;;
  esac
  [ -d "$p" ] || return 1
  RP_OUT="$(cd "$p" 2>/dev/null && pwd)" || return 1
  [ -n "$RP_OUT" ]
}

TGT_DIR=""
TGT_UNRES=0
TGT_RAW=""
TGT_N=0
tgt_note() {
  # <dir> — record a resolved target; differing trees are unresolved.
  if [ "$TGT_N" -eq 0 ]; then
    TGT_DIR="$1"
  elif [ "$TGT_UNRES" = 0 ] && [ "$TGT_DIR" != "$1" ]; then
    TGT_UNRES=1
    TGT_RAW="commits in one command target different trees: $TGT_DIR, $1"
  fi
  TGT_N=$((TGT_N + 1))
}
tgt_fail() {
  # <raw> — record an unresolved target (first raw wins).
  if [ "$TGT_UNRES" = 0 ]; then
    TGT_UNRES=1
    TGT_RAW="$1"
  fi
  TGT_N=$((TGT_N + 1))
}

# hidden_dep — a matching hidden-code record (`X`/`Y`) in a function body, at the
# body's own shell level, whose target depends on the base: marks the body (`fcm`
# of resolve_commit_targets, through dynamic scoping).
# shellcheck disable=SC2154
hidden_dep() {
  if [ "$fsp" -gt 0 ] && [ "$sp" = "${fsub[fsp-1]}" ]; then
    lg_count
    if [ "$LG_NOPT" = 0 ] || [[ "$LG_TXT" =~ $LG_RE_REL ]]; then fcm[fsp-1]=1; fi
  fi
}

# Walk the lexed records: track `cd` (scoped by subshell markers) and resolve
# each commit segment's target.
resolve_commit_targets() {
  local base braw rec i n j v f ok cur raw pok fd=0 pr="" prev=""
  local fbase=() fbraw=() fpsp=() fsub=() fnest=() fname=() fsp=0 lname="" fdn=""
  local fcd=() fnn=() fnk=0 fcm=() fmn=() fmb=() fmk=0 s0 dep
  local bstack=() rstack=() psstack=() sp=0 pstack=() prstack=() psp=0 s fs0 cmd ccmd chg
  base="$(cd "$PWD" 2>/dev/null && pwd)" || base="$PWD"
  braw=""
  TGT_DIR=""
  TGT_UNRES=0
  TGT_RAW=""
  TGT_N=0
  n=${#CF_REC[@]}
  for ((i = 0; i < n; i++)); do
    rec="${CF_REC[i]}"
    # A pipe marker is not a command: it must not disturb the `name()` detection.
    [ "$rec" = P ] && continue
    pr="$prev"
    prev="$rec"
    case "$rec" in
      "(")
        fd=0
        bstack[sp]="$base"
        rstack[sp]="$braw"
        psstack[sp]="$psp"
        sp=$((sp + 1))
        continue
        ;;
      ")")
        # `name()` just closed: a `{` right after it opens a function body.
        fd=0
        if [ "$pr" = "(" ]; then
          case "$lname" in "" | *[=\$\"\'\`/\\]*) ;; *) fd=1 ;; esac
        fi
        fdn="$lname"
        if [ "$sp" -gt 0 ]; then
          sp=$((sp - 1))
          base="${bstack[sp]}"
          braw="${rstack[sp]}"
          psp="${psstack[sp]}"
        fi
        while [ "$fsp" -gt 0 ] && [ "${fsub[fsp-1]}" -gt "$sp" ]; do fsp=$((fsp - 1)); done
        continue
        ;;
      X*)
        fd=0
        # Hidden code (interpreter, or an unreadable `${…}` body): its target is its own `-C`, else the base here.
        LG_TXT="${rec#X}"
        if legacy_matches; then
          legacy_target "$base" 0 "$braw"
          if [ "$LT_UNRES" = 1 ]; then tgt_fail "$LT_RAW"; else tgt_note "$LT_DIR"; fi
          hidden_dep
        fi
        continue
        ;;
      Y*)
        fd=0
        # A shell reading its script from stdin: it may change directory, so a
        # `cd`/`pushd`/`popd`, or several `-C`/`--git-dir`/`--work-tree`, refuse.
        LG_TXT="${rec#Y}"
        if legacy_matches; then
          lg_count
          if [ "$LG_NCD" -gt 0 ] || [ "$LG_NOPT" -gt 1 ]; then
            tgt_fail "a shell reading its script from stdin changes directory"
          else
            legacy_target "$base" 0 "$braw"
            if [ "$LT_UNRES" = 1 ]; then tgt_fail "$LT_RAW"; else tgt_note "$LT_DIR"; fi
            hidden_dep
          fi
        fi
        continue
        ;;
    esac
    cf_split "${rec#S}"
    lname=""
    [ "$SW_N" -ge 1 ] && lname="${SW_T[SW_N-1]}"
    # Inside a function body, leading `fi` `done` `esac` `}` words are consumed
    # (#899): `}` may follow them without a `;` (`if …; fi }`), and `} }` closes two.
    s0=0
    if [ "$fsp" -gt 0 ]; then
      while [ "$s0" -lt "$SW_N" ]; do
        case "${SW_T[s0]}" in
          fi | done | 'esac') ;;
          '}')
            [ "$fsp" -gt 0 ] || break
            fnest[fsp-1]=$((fnest[fsp-1] - 1))
            if [ "${fnest[fsp-1]}" -le 0 ]; then
              fsp=$((fsp - 1))
              # A later call `name` leaves the base unresolved when the body changed directory.
              if [ "${fcd[fsp]:-0}" = 1 ]; then
                fnn[fnk]="${fname[fsp]}"
                fnk=$((fnk + 1))
              fi
              # A later call after the base changed refuses when the body's commit depended on it.
              if [ "${fcm[fsp]:-0}" = 1 ]; then
                fmn[fmk]="${fname[fsp]}"
                fmb[fmk]="${fbase[fsp]}"
                fmk=$((fmk + 1))
              fi
              fcd[fsp]=0
              fcm[fsp]=0
              base="${fbase[fsp]}"
              braw="${fbraw[fsp]}"
              psp="${fpsp[fsp]}"
              sp="${fsub[fsp]}"
            fi
            ;;
          *) break ;;
        esac
        s0=$((s0 + 1))
      done
      if [ "$s0" -gt 0 ] && [ "$s0" -ge "$SW_N" ]; then
        fd=0
        continue
      fi
    fi
    # Skip leading reserved/prefix words so `if cd p; then …`, `while cd p`
    # and `{ cd p; … }` update the base like a bare `cd p`.
    s=$s0
    fs0=$s0
    while [ "$s" -lt "$SW_N" ]; do
      case "${SW_T[s]}" in
        function)
          # `function name {` is the other spelling of `name() {`.
          [ $((s + 2)) -lt "$SW_N" ] && [ "${SW_T[s+2]}" = '{' ] || break
          fd=1
          fdn="${SW_T[s+1]}"
          s=$((s + 2))
          fs0=$s
          ;;
        '{')
          # `name() {` opens a function body: the base changes in it are undone
          # at its closing `}`. Any other `{` only counts nesting within it.
          if [ "$fd" = 1 ] && [ "$s" = "$fs0" ]; then
            fbase[fsp]="$base"
            fbraw[fsp]="$braw"
            fpsp[fsp]="$psp"
            fsub[fsp]="$sp"
            fnest[fsp]=1
            fcd[fsp]=0
            fcm[fsp]=0
            fname[fsp]="$fdn"
            fsp=$((fsp + 1))
          elif [ "$fsp" -gt 0 ]; then
            fnest[fsp-1]=$((fnest[fsp-1] + 1))
          fi
          s=$((s + 1))
          ;;
        if | then | elif | else | while | until | do | '!' | time) s=$((s + 1)) ;;
        *) break ;;
      esac
    done
    fd=0
    cmd=""
    [ "$s" -lt "$SW_N" ] && cmd="${SW_T[s]}"
    # Calling a function whose body changed directory leaves the base unresolved;
    # a cd/pushd/popd (or such a call) in a body's own shell marks that body.
    chg=0
    case "$cmd" in cd | pushd | popd) chg=1 ;; esac
    ccmd=""
    for ((j = s; j < SW_N; j++)); do
      case "${SW_T[j]}" in [A-Za-z_]*=*) continue ;; esac
      ccmd="${SW_T[j]}"
      break
    done
    for ((j = 0; j < fmk; j++)); do
      if [ -n "$ccmd" ] && [ "${fmn[j]}" = "$ccmd" ] && { [ -z "$base" ] || [ "$base" != "${fmb[j]}" ]; } && ! { [ "${CF_REC[i+1]:-}" = "(" ] && [ "${CF_REC[i+2]:-}" = ")" ]; }; then
        tgt_fail "call to $ccmd after a directory change (its body commits)"
      fi
    done
    for ((j = 0; j < fnk; j++)); do
      if [ -n "$ccmd" ] && [ "${fnn[j]}" = "$ccmd" ] && ! { [ "${CF_REC[i+1]:-}" = "(" ] && [ "${CF_REC[i+2]:-}" = ")" ]; }; then
        chg=1
        base=""
        braw="call to $ccmd (its body changes directory)"
      fi
    done
    if [ "$chg" = 1 ] && [ "$fsp" -gt 0 ] && [ "$sp" = "${fsub[fsp-1]}" ]; then fcd[fsp-1]=1; fi
    if [ "$cmd" = popd ]; then
      pok=1
      for ((j = s + 1; j < SW_N; j++)); do
        case "${SW_T[j]}" in
          '>' | '>>' | '<' | [0-9]'>' | [0-9]'>>') j=$((j + 1)) ;;
          [0-9]*[\<\>]* | \<* | \>*) ;;
          *)
            pok=0
            break
            ;;
        esac
      done
      if [ "$psp" -gt 0 ] && [ "$pok" = 1 ]; then
        psp=$((psp - 1))
        base="${pstack[psp]}"
        braw="${prstack[psp]}"
      else
        base=""
        braw="popd (no matching pushd)"
      fi
      continue
    fi
    if [ "$cmd" = cd ] || [ "$cmd" = pushd ]; then
      j=$((s + 1))
      if [ "$cmd" = pushd ]; then
        case "${SW_T[j]:-}" in
          "" | [+-]*)
            base=""
            braw="pushd (no usable argument)"
            continue
            ;;
        esac
        pstack[psp]="$base"
        prstack[psp]="$braw"
        psp=$((psp + 1))
      else
        while [ "$j" -lt "$SW_N" ]; do
          case "${SW_T[j]}" in -?*) j=$((j + 1)) ;; *) break ;; esac
        done
      fi
      if [ "$j" -ge "$SW_N" ]; then
        base=""
        braw="$cmd (no argument)"
      elif [ "${SW_T[j]}" = "-" ]; then
        base=""
        braw="cd -"
      elif rp_resolve "$base" "${SW_T[j]}" "${SW_F[j]}"; then
        base="$RP_OUT"
        braw=""
      else
        base=""
        braw="${SW_T[j]}"
      fi
      continue
    fi
    cf_find_commit || continue
    cur="$base"
    raw="$braw"
    ok=1
    if [ "$CM_CN" -gt 0 ]; then
      for ((j = 0; j < CM_CN; j++)); do
        v="${CM_CV[j]}"
        f="${CM_CF[j]}"
        if rp_resolve "$cur" "$v" "$f"; then
          cur="$RP_OUT"
        else
          ok=0
          raw="$v"
          break
        fi
      done
    elif [ -n "$CM_WT" ]; then
      if rp_resolve "$cur" "$CM_WT" "$CM_WTF"; then cur="$RP_OUT"; else ok=0; raw="$CM_WT"; fi
    elif [ -n "$CM_GD" ]; then
      if rp_resolve "$cur" "$CM_GD" "$CM_GDF"; then cur="$RP_OUT"; else ok=0; raw="$CM_GD"; fi
    elif [ -z "$cur" ]; then
      ok=0
    fi
    # In a function body: does this commit's target depend on the base in effect?
    if [ "$fsp" -gt 0 ] && [ "$sp" = "${fsub[fsp-1]}" ]; then
      dep=1
      if [ "$CM_CN" -gt 0 ]; then
        case "${CM_CV[0]}" in /*) dep=0 ;; esac
      elif [ -n "$CM_WT" ]; then
        case "$CM_WT" in /*) dep=0 ;; esac
      elif [ -n "$CM_GD" ]; then
        case "$CM_GD" in /*) dep=0 ;; esac
      fi
      [ "$dep" = 1 ] && fcm[fsp-1]=1
    fi
    if [ "$ok" = 1 ] && [ -n "$cur" ]; then
      tgt_note "$cur"
    else
      tgt_fail "${raw:-$cur}"
    fi
  done
}

# Regex target extraction from LG_TXT: the "lexer unsure" path (whole command,
# leading `cd` honoured) and hidden interpreter code (`X` records). <base> is the
# directory a relative target resolves against, <cd> 1 to honour a leading `cd`,
# <braw> says why <base> is empty. Fail-closed: an unresolvable target (or no
# base) sets LT_UNRES instead of falling back to $PWD.
LT_DIR=""
LT_UNRES=0
LT_RAW=""
legacy_target() {
  local v="" f=0 tot=0
  LT_DIR="$1"
  LT_UNRES=0
  LT_RAW=""
  lg_count
  # Several commits and a directory-selecting construct: which commit it belongs
  # to cannot be told from the text, so the target is unresolved.
  if [ "$LG_NCM" -gt 1 ] && [ $((LG_NOPT + (LG_NCD * $2))) -ge 1 ]; then
    LT_UNRES=1
    LT_RAW="several commits and a directory change in a command that could not be read safely"
    return 0
  fi
  if [ "$2" = 1 ]; then
    # The whole-command fallback (#899) never guesses: with more than one
    # directory-selecting construct, or one that is not clearly the commit's own,
    # the target is unresolved. Exactly one is read: a `-C`/`--git-dir`/
    # `--work-tree` inside a `git … commit` run, or a `cd` that starts the text.
    tot=$((LG_NCD + LG_NOPT))
    if [ "$tot" -gt 1 ]; then
      LT_UNRES=1
      LT_RAW="several directory changes in a command that could not be read safely"
      return 0
    elif [ "$tot" = 1 ]; then
      if [ "$LG_NOPT" = 1 ]; then
        [[ "$LG_TXT" =~ $LG_RE_OPT ]] || tot=-1
      else
        [[ "$LG_TXT" =~ ^[[:space:]]*cd[[:space:]] ]] || tot=-1
      fi
      if [ "$tot" = -1 ]; then
        LT_UNRES=1
        LT_RAW="a directory change that is not clearly the commit's own, in a command that could not be read safely"
        return 0
      fi
    fi
  fi
  if printf '%s' "$LG_TXT" | grep -qE 'git[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-C[[:space:]]'; then
    v="$(printf '%s' "$LG_TXT" | sed -nE "s/.*git[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-C[[:space:]]+(\"([^\"]+)\"|'([^']+)'|([^[:space:]]+)).*/\3\4\5/p")"
  elif printf '%s' "$LG_TXT" | grep -qE -- '--work-tree(=|[[:space:]])'; then
    v="$(printf '%s' "$LG_TXT" | sed -nE "s/.*--work-tree(=|[[:space:]]+)(\"([^\"]+)\"|'([^']+)'|([^[:space:]]+)).*/\3\4\5/p")"
  elif printf '%s' "$LG_TXT" | grep -qE -- '--git-dir(=|[[:space:]])'; then
    v="$(printf '%s' "$LG_TXT" | sed -nE "s/.*--git-dir(=|[[:space:]]+)(\"([^\"]+)\"|'([^']+)'|([^[:space:]]+)).*/\3\4\5/p")"
  elif [ "$2" = 1 ] && printf '%s' "$LG_TXT" | grep -qE '^[[:space:]]*cd[[:space:]]'; then
    v="$(printf '%s' "$LG_TXT" | sed -nE "s/^[[:space:]]*cd[[:space:]]+(\"([^\"]+)\"|'([^']+)'|([^[:space:]&;|]+)).*/\2\3\4/p")"
  fi
  if [ -z "$v" ]; then
    if [ "$tot" = 1 ]; then
      LT_UNRES=1
      LT_RAW="a directory change that could not be read, in a command that could not be read safely"
    elif [ -z "$LT_DIR" ]; then
      LT_UNRES=1
      LT_RAW="$3"
    fi
    return 0
  fi
  case "$v" in *'$'* | *'`'* | '~'*) f=1 ;; esac
  if rp_resolve "$LT_DIR" "$v" "$f"; then
    LT_DIR="$RP_OUT"
  else
    LT_UNRES=1
    LT_RAW="$v"
  fi
}

# Byte-mode matching: multibyte substring indexing made the lexer slow on large
# commands. Restored below, before the gate runs project tooling.
if [ "${LC_ALL+set}" = set ]; then LC_ALL_SAVED="$LC_ALL"; else unset LC_ALL_SAVED; fi
LC_ALL=C

# Cheap pre-filter: no `commit` once quotes, backslashes and newlines are
# removed (a backslash-newline joins the word) means no spelling of a commit
# (`git co''mmit`, `git co\mmit`, `com\<nl>mit` still contain it). Exits only
# on a clean `tr` and no match; a `tr` error (or any doubt) falls through to
# the lexer. `LC_ALL=C` is set per call because the shell-level assignment
# above is not exported. (`tr`: bash's `${var//pattern/}` is quadratic on large
# strings; capturing + `case` avoids `grep -q` closing the pipe early, which
# under `pipefail` made a real match look like a failure.)
if pf_stripped="$(printf '%s' "$command_str" | LC_ALL=C tr -d '\047"\\\n')"; then
  case "$pf_stripped" in
    *commit*) ;;
    *) exit 0 ;;
  esac
fi
unset pf_stripped

cf_collect "$command_str" 0
if [ "$CF_FAIL" = 1 ]; then
  LG_TXT="$command_str"
  legacy_matches || exit 0
  legacy_target "$(cd "$PWD" 2>/dev/null && pwd || printf '%s' "$PWD")" 1 ""
  TGT_DIR="$LT_DIR"
  TGT_UNRES="$LT_UNRES"
  TGT_RAW="$LT_RAW"
  TGT_N=1
else
  resolve_commit_targets
  [ "$TGT_N" -gt 0 ] || exit 0
fi

if [ "${LC_ALL_SAVED+set}" = set ]; then LC_ALL="$LC_ALL_SAVED"; else unset LC_ALL; fi

if [ "$TGT_UNRES" = 1 ]; then
  target_dir="$PWD"
  target_label="(unresolved: $TGT_RAW)"
else
  target_dir="$TGT_DIR"
  target_label="$target_dir"
fi

# #277 review-fix cycle 1 — strip the commit-message PAYLOAD before the
# signature scan below. The scan must run on command SHAPE (option
# tokens), not on arbitrary text a developer typed into `-m`/`--message`
# (or `-F`/`--file`): a message like `-m "explain --git-dir redirection"`
# is legitimate content, not an attempt to redirect the commit. Without
# this, the grep-over-the-whole-string scan false-blocked any commit
# whose message happened to mention a bypass-flag spelling.
#
# `strip_message_payload` removes only the flag+value pair for -m /
# --message / -F / --file, requiring a real separator (`=`, whitespace,
# or a directly-attached quote — i.e. `-m"msg"` / `-m'msg'`) right after
# the flag so an unrelated option that merely starts with the same
# letters (e.g. a hypothetical `-max`) is never mistaken for `-m`. This
# deliberately does NOT touch `-c`/`-C` reuse-message forms on the
# `commit` subcommand — that flag spelling collides with the top-level
# `git -C <path>` worktree-selection flag resolved above, and
# disambiguating the two positionally is not worth the risk of breaking
# that resolution for this fix.
strip_message_payload() {
  local s="$1" sq out pat prev_len flag_pair m p
  sq=$'\047'
  local value_any="(\"[^\"]*\"|${sq}[^${sq}]*${sq}|[^[:space:]]*)"
  local value_quoted="(\"[^\"]*\"|${sq}[^${sq}]*${sq})"
  out="$s"
  for flag_pair in '-m|--message' '-F|--file'; do
    pat="(^|[[:space:]])(${flag_pair})(=${value_any}|[[:space:]]+${value_any}|${value_quoted})"
    while [[ "$out" =~ $pat ]]; do
      prev_len=${#out}
      # #277 cycle 2 — "$m" is quoted inside ${out%%"$m"*} so the pattern
      # operand is a literal string, not a glob. Unquoted, matched text
      # containing glob metacharacters (`[core]`, `*`, `?`, parens) would
      # fail to match, so `out` would never shrink and the loop would spin
      # forever. Quoted, it always removes the matched text.
      # #868: ${out/"$m"/ } is quadratic in bash 3.2 for a long literal
      # pattern; prefix-and-slice gives the same result in linear time.
      m="${BASH_REMATCH[0]}"
      p="${out%%"$m"*}"
      out="$p ${out:$((${#p} + ${#m}))}"
      # Belt-and-braces anti-hang guard: bail if an iteration ever fails
      # to shrink $out, so no future non-progress bug in this loop can
      # hang the hook regardless of input.
      if [ "${#out}" -ge "$prev_len" ]; then
        break
      fi
    done
  done
  printf '%s' "$out"
}
scan_str="$(strip_message_payload "$command_str")"

# gate-bypass signature refusal, placed BEFORE every green-path allow
# below (including the F48 docs-only and no-package-json N/A
# short-circuits). The bypass check runs on command SHAPE, not content:
# an agent smuggling a skip flag, a redirected git-dir/work-tree, or
# `--no-verify` into the commit command itself must never reach a path
# that reports N/A or green — those checks are orthogonal and must stay
# unaffected for legitimate commits. This is distinct from the
# operator's out-of-band `ATELIER_SKIP_SAFE_COMMIT=1` escape hatch above
# (set in the hook's *environment*, never inside the command).
bypass_signature=""
if printf '%s' "$scan_str" | grep -qE '(^|[;&|[:space:]])ATELIER_SKIP_SAFE_COMMIT[[:space:]]*='; then
  bypass_signature="inline ATELIER_SKIP_SAFE_COMMIT= assignment"
elif printf '%s' "$scan_str" | grep -qE -- '--git-dir(=|[[:space:]])'; then
  bypass_signature="--git-dir"
elif printf '%s' "$scan_str" | grep -qE -- '--work-tree(=|[[:space:]])'; then
  bypass_signature="--work-tree"
elif printf '%s' "$scan_str" | grep -qE -- '(^|[[:space:]])--no-verify([[:space:]]|;|&|$)'; then
  bypass_signature="--no-verify"
fi

if [ -n "$bypass_signature" ]; then
  cat >&2 <<MSG
🚫 atelier:safe-commit BLOCKED
   Tool:   Bash(git commit)
   Reason: gate-bypass attempt refused — the push gate cannot be routed around; fix the red gate or hand back to tester
   Signature: $bypass_signature
   Target: $target_label
   Rule:   PLAN.md §6 push gate — lint + typecheck + tests must pass before every commit; this signature would route the commit around that gate.
   Action: fix the underlying red check, or hand back to tester. The operator's out-of-band ATELIER_SKIP_SAFE_COMMIT=1 escape hatch must be set in the shell environment — never inline it in the commit command.
MSG

  log_decision "$HOOK_NAME" "Bash" "bypass-attempt" "block" "gate-bypass signature: $bypass_signature"
  exit 2
fi

# #504 — fail closed when the target tree could not be determined. Placed
# after the bypass refusal (so #277 output is unchanged) and BEFORE the F48
# docs-only and no-package-json N/A allows, which would otherwise judge the
# wrong tree.
if [ "$TGT_UNRES" = 1 ]; then
  cat >&2 <<MSG
🚫 atelier:safe-commit BLOCKED
   Tool:   Bash(git commit)
   Reason: could not determine the target tree; pass the literal absolute path
   Value:  $TGT_RAW
   Rule:   PLAN.md §6 push gate — the gate must validate the tree being committed, never \$PWD by default.
   Action: re-run with the literal absolute worktree path, e.g. git -C /abs/path/to/worktree commit …
MSG

  log_decision "$HOOK_NAME" "Bash" "target-unresolved" "block" "could not resolve the commit target tree: $TGT_RAW"
  exit 2
fi

# M7.1.F48 — docs-only short-circuit.
#
# If every file the commit will touch is documentation, the push gate
# (lint + typecheck + tests) has nothing to validate. Running it under a
# worktree with missing deps produces the F48 symptom: the gate fails
# with `turbo: command not found` (or similar), the operator gets asked
# whether to skip — but the gate would not have rejected anything even
# if it could run.
#
# Detection rule: every staged file matches at least one of
#   - extension in {.md, .markdown, .txt, .rst, .adoc, .asciidoc}
#   - path prefix docs/ or documentation/
#   - basename in {LICENSE, NOTICE, CHANGELOG, AUTHORS, CONTRIBUTORS, README}
#     with or without an extension
#
# If even one staged file falls outside those patterns, the gate runs as
# before. This is intentionally conservative: a commit that touches both
# README.md and src/index.ts must validate.
#
# `git diff --cached --name-only` lists the staged files. For `git commit
# -a` / `--all` the index is not updated yet at hook time, so we also
# include `git diff --name-only` (modified-tracked files) when the
# command carries `-a` or `--all`.
staged_files="$(git -C "$target_dir" diff --cached --name-only 2>/dev/null || true)"
if printf '%s' "$command_str" | grep -qE '\bcommit\b[^|;&]*( -a\b| --all\b)'; then
  modified_files="$(git -C "$target_dir" diff --name-only 2>/dev/null || true)"
  all_files="$(printf '%s\n%s\n' "$staged_files" "$modified_files" | sort -u | sed '/^$/d')"
else
  all_files="$staged_files"
fi

# When there's nothing staged, we have nothing to short-circuit; fall
# through to the gate (it will surface the empty-commit case in its own
# voice).
if [ -n "$all_files" ]; then
  is_docs_only=true
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    matched=false
    # Extension match
    case "$f" in
      *.md|*.markdown|*.txt|*.rst|*.adoc|*.asciidoc) matched=true ;;
    esac
    # Path prefix match
    if ! $matched; then
      case "$f" in
        docs/*|documentation/*) matched=true ;;
      esac
    fi
    # Exact filename match (with or without trailing extension)
    if ! $matched; then
      base="$(basename "$f")"
      case "$base" in
        LICENSE|LICENSE.*|NOTICE|NOTICE.*|CHANGELOG|CHANGELOG.*|AUTHORS|AUTHORS.*|CONTRIBUTORS|CONTRIBUTORS.*|README|README.*) matched=true ;;
      esac
    fi
    if ! $matched; then
      is_docs_only=false
      break
    fi
  done <<EOF
$all_files
EOF

  if $is_docs_only; then
    file_count="$(printf '%s\n' "$all_files" | wc -l | tr -d ' ')"
    log_decision "$HOOK_NAME" "Bash" "docs-only" "allow" "all $file_count staged file(s) are documentation — push gate N/A (F48)"
    exit 0
  fi
fi

# Find the project root by walking up from the commit's target worktree
# (NOT $PWD — see F57 above) looking for package.json. If we never find
# one, this is not a JS/TS project — allow.
project_root="$target_dir"
while [ "$project_root" != "/" ] && [ ! -f "$project_root/package.json" ]; do
  project_root="$(dirname "$project_root")"
done

if [ ! -f "$project_root/package.json" ]; then
  log_decision "$HOOK_NAME" "Bash" "no-package-json" "allow" "no package.json in target worktree tree — push gate N/A"
  exit 0
fi

# M7.1.F57 — detect the package manager by lockfile instead of assuming
# pnpm. pnpm is the atelier default (PLAN.md §2) when no lockfile is
# present, but a workspace member on npm/yarn/bun must be gated with its
# own tool or the scripts mis-run / fail.
detect_pm() {
  if   [ -f "$project_root/pnpm-lock.yaml" ];   then echo pnpm
  elif [ -f "$project_root/yarn.lock" ];        then echo yarn
  elif [ -f "$project_root/bun.lockb" ] || [ -f "$project_root/bun.lock" ]; then echo bun
  elif [ -f "$project_root/package-lock.json" ]; then echo npm
  else echo pnpm
  fi
}
pm="$(detect_pm)"

# Helper: returns 0 if `scripts.<name>` exists in package.json.
has_script() {
  jq -e --arg s "$1" '.scripts[$s] // empty' "$project_root/package.json" >/dev/null 2>&1
}

# Helper: run a script, return 0 on success, non-zero on failure.
# Captures combined stdout/stderr into a variable so we can show the
# tail to Claude. The caller decides what to do with the exit code.
run_pm_step() {
  local script="$1"
  ( cd "$project_root" && "$pm" run "$script" 2>&1 )
}

# #399 — per-project scope for the `test` step (see the header). Reads
# `safeCommit.testScope` from the project's `.atelier.json`: the one next
# to package.json first, else the one at the git toplevel of the commit's
# target worktree (a `git -C <subdir> commit` inside a workspace member).
# Anything other than "full" / "changed" — missing file, unreadable JSON,
# absent key, unknown value — resolves to "full"; an unknown value is
# also logged so a typo never silently widens or narrows the gate.
resolve_test_scope() {
  local cfg="" top="" raw=""
  if [ -f "$project_root/.atelier.json" ]; then
    cfg="$project_root/.atelier.json"
  else
    top="$(git -C "$target_dir" rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "$top" ] && [ -f "$top/.atelier.json" ]; then
      cfg="$top/.atelier.json"
    fi
  fi
  if [ -z "$cfg" ]; then
    echo full
    return 0
  fi
  raw="$(jq -r '.safeCommit.testScope // "full"' "$cfg" 2>/dev/null || true)"
  case "$raw" in
    full|changed)
      echo "$raw"
      ;;
    "")
      echo full
      ;;
    *)
      log_decision "$HOOK_NAME" "Bash" "test-scope-invalid" "allow" "safeCommit.testScope \"$raw\" is neither \"full\" nor \"changed\" — treating as full"
      echo full
      ;;
  esac
}
test_scope="$(resolve_test_scope)"

# #747 (#744 part 2) — accept a red `test` step only when a signed baseline
# override record (bor_lookup) covers every failing test. Re-runs the suite once
# with a JSON reporter and compares identifiers byte-exact against record.waived.
# Returns 0 to allow; otherwise sets bo_reason (and bo_detail) and returns 1.
bo_reason=""; bo_detail=""
try_baseline_override() {
  local script="$1" remote slug branch rec cmd first rflags sep="" failed outside out n
  remote="$(git -C "$target_dir" remote get-url origin 2>/dev/null || true)"
  slug="$(printf '%s' "$remote" | sed -E 's#^(https?://[^/]+/|git@[^:]+:|ssh://[^/]+/)##; s#\.git$##')"
  branch="$(git -C "$target_dir" symbolic-ref --short HEAD 2>/dev/null || true)"
  case "$slug" in */*) ;; *) return 1 ;; esac
  [ -n "$branch" ] || return 1
  rec="$(bor_lookup "$slug" "$branch")" || return 1

  cmd="$(jq -r --arg s "$script" '.scripts[$s] // ""' "$project_root/package.json" 2>/dev/null || true)"
  first="${cmd%% *}"
  case "$first" in
    jest) rflags="--json --outputFile" ;;
    vitest) rflags="--reporter=json --outputFile" ;;
    *) bo_reason="runner-unsupported"; return 1 ;;
  esac
  # npm/pnpm need `--` to forward flags; yarn and bun forward them as-is.
  case "$pm" in npm|pnpm) sep="--" ;; esac

  out="$(mktemp)"
  # shellcheck disable=SC2086
  ( cd "$project_root" && "$pm" run "$script" $sep $rflags "$out" >/dev/null 2>&1 ) || true
  if [ ! -s "$out" ]; then rm -f "$out"; bo_reason="reporter-missing"; return 1; fi
  if ! jq -e 'type == "object" and (.testResults | type == "array")' "$out" >/dev/null 2>&1; then
    rm -f "$out"; bo_reason="reporter-unparsable"; return 1
  fi
  if [ "$(jq -r '(.numRuntimeErrorTestSuites // 0)' "$out")" != "0" ]; then
    rm -f "$out"; bo_reason="runtime-error"; return 1
  fi
  if jq -e '[.testResults[] | select(.status == "failed") | select(([.assertionResults[]? | select(.status == "failed")] | length) == 0)] | length > 0' "$out" >/dev/null 2>&1; then
    rm -f "$out"; bo_reason="suite-error"; return 1
  fi
  failed="$(jq -r --arg root "$project_root/" '.testResults[] | (.name | ltrimstr($root)) as $f
    | .assertionResults[]? | select(.status == "failed")
    | ([$f] + .ancestorTitles + [.title]) | join(" › ")' "$out" 2>/dev/null)" || failed=""
  rm -f "$out"
  [ -n "$failed" ] || { bo_reason="empty-set"; return 1; }
  failed="$(printf '%s\n' "$failed" | sort -u)"
  outside="$(printf '%s\n' "$failed" | while IFS= read -r id; do
    jq -e --arg id "$id" '.waived | index($id)' "$rec" >/dev/null 2>&1 || printf '%s\n' "$id"
  done)"
  if [ -n "$outside" ]; then
    bo_reason="outside-set"; bo_detail="$(printf '%s' "$outside" | head -n 10)"; return 1
  fi
  n="$(printf '%s\n' "$failed" | wc -l | tr -d ' ')"
  log_decision "$HOOK_NAME" "Bash" "test-red-waived" "allow" "$pm run $script red, $n failing test(s) all covered by signed baseline override captured_at=$(jq -r '.captured_at' "$rec")"
  return 0
}

# Walk the three steps in order, stopping (blocking) on the first red.
# A step is N/A if `scripts.<name>` doesn't exist in package.json — we
# log it and continue, which mirrors the `safe-commit` skill. Under
# `testScope: "changed"` the `test` step runs `test:changed` instead,
# falling back to `test` (logged) when the project does not define it.
for step in lint typecheck test; do
  script="$step"
  if [ "$step" = "test" ] && [ "$test_scope" = "changed" ]; then
    if has_script "test:changed"; then
      script="test:changed"
    else
      log_decision "$HOOK_NAME" "Bash" "test-changed-na" "allow" "scripts.test:changed not defined in package.json — falling back to scripts.test"
    fi
  fi

  if ! has_script "$script"; then
    log_decision "$HOOK_NAME" "Bash" "${script}-na" "allow" "scripts.${script} not defined in package.json — step N/A"
    continue
  fi

  output="$(run_pm_step "$script" || printf '__EXIT_%d__' "$?")"
  # Detect our sentinel for failure. We can't capture $? cleanly through
  # a subshell + assignment without losing the output, so we encode it.
  if printf '%s' "$output" | tail -c 80 | grep -qE '__EXIT_[0-9]+__$'; then
    exit_code="$(printf '%s' "$output" | tail -c 80 | grep -oE '__EXIT_[0-9]+__' | grep -oE '[0-9]+')"
    output="$(printf '%s' "$output" | sed -E 's/__EXIT_[0-9]+__$//')"

    bo_line=""
    if [ "$step" = "test" ]; then
      bo_bor=0; try_baseline_override "$script" || bo_bor=$?
      if [ "$bo_bor" -eq 0 ]; then continue; fi
      if [ -n "$bo_reason" ]; then
        bo_line="   Baseline override: not applied — $bo_reason"
        [ -z "$bo_detail" ] || bo_line="$bo_line"$'\n'"   Not waived:"$'\n'"$(printf '%s' "$bo_detail" | sed 's/^/     - /')"
        log_decision "$HOOK_NAME" "Bash" "baseline-override-$bo_reason" "block" "baseline override not applied: $bo_reason"
      fi
    fi

    cat >&2 <<MSG
🚫 atelier:safe-commit BLOCKED
   Tool:   Bash(git commit)
   Reason: \`$pm run $script\` failed with exit $exit_code
   Output (last 30 lines):
$(printf '%s' "$output" | tail -n 30)
${bo_line:+$bo_line
}   Rule:   PLAN.md §6 push gate — lint + typecheck + tests must pass before commit.
   Action: fix the failing $script, then commit again. The hook re-runs automatically.
   Override: set ATELIER_SKIP_SAFE_COMMIT=1 only when the operator confirms the gate has been validated another way.
MSG

    log_decision "$HOOK_NAME" "Bash" "${script}-red" "block" "$pm run $script failed (exit $exit_code)"
    exit 2
  fi

  log_decision "$HOOK_NAME" "Bash" "${script}-green" "allow" "$pm run $script passed"
done

log_decision "$HOOK_NAME" "Bash" "push-gate-green" "allow" "push gate green — commit allowed"
exit 0

#!/usr/bin/env bash
#
# atelier — PreToolUse hook on Bash. Blocks any `git push` that targets a
# protected branch (main/master/develop/staging) or carries a hard force,
# in any refspec/flag form the static permission globs cannot express.
#
# Why this hook exists (#194 / #195 board findings):
#   Claude Code's Bash permission globs are prefix/suffix-anchored string
#   matches. `Bash(git push * main)` and `Bash(git push --force*)` in
#   settings.template.json genuinely CANNOT express "protected branch
#   named anywhere in the refspec" or "force flag anywhere in the args" —
#   `git push origin HEAD:main`, `git push origin +HEAD:main`,
#   `git push origin main --force`, and `git push origin refs/heads/main`
#   all slip past those globs untouched. This hook is the categorical
#   mechanism (Layer 2, PLAN.md §3 defense-in-depth); the static globs in
#   the template are belt-and-suspenders for the common literal shapes.
#
# Hardened in #808:
#   - the command is parsed with the shared quote-aware lexer
#     (hooks/lib/shell-lex.sh), recursing into $(...) / backtick
#     substitutions and `bash -c` / `eval` bodies, instead of word-splitting;
#   - git invocations are resolved by hooks/lib/git-invocation.sh: global
#     options with their value arity, in-invocation and persistent aliases,
#     push-related config, push plumbing commands — so an invocation with no
#     literal `push` subcommand is still recognised;
#   - destinations are normalised the way git's ref lookup reads them, and a
#     non-tag destination whose last path component is protected is blocked;
#   - unresolved shell expansion in a push's command word, refspecs or options
#     fails closed (only for segments that could be a push).
#   - a command word outside the recognised set that is not data-only is a
#     possible runner: later git / shell tokens are scanned as commands and
#     whitespace-bearing tokens are rescanned as scripts; a shell reading stdin
#     has its statically known payload (here-string, heredoc, echo/printf args)
#     rescanned.
#   - an empty-source refspec (`:<dst>`, a colon delete) is blocked whatever
#     the destination, branch or tag (#841); it depends only on the shape.
#
# Deep-scan resolution added in #907 (each only adds blocks):
#   - producer text is also rescanned as the stream the producers really print:
#     escapes decoded left to right (\\ \n \c, octal, hex), printf formats reused
#     for extra arguments, echo's newline, and no separator between printf pieces,
#     so a trailing backslash joins the next piece the way the stdin shell reads it
#     (echo's escape decoding is unknown, so plain and decoded forms are both tried);
#   - a command substitution made only of literal echo / printf is evaluated
#     statically, and literal NAME=value assignments of the script are kept; a
#     command word or argument built from them is rescanned expanded, whether it
#     reaches eval, a shell -c body or the command position;
#   - producer text reaching a shell, eval, source or runner started by xargs is
#     rescanned like text piped straight into it;
#   - a command word that starts with an expansion, next to another argument with
#     an expansion (the subcommand slot) and an argument shaped like a push
#     destination, force flag or delete refspec, fails closed.
# Residual gaps (PLAN.md §3): scripts written first and run later, obfuscation
# through files or encoded payloads, text fed to a shell that is not in the
# command itself, and server-side protection (a separate control).
#
# Contract per Claude Code hooks reference (PreToolUse):
#   stdin  — JSON: { tool_name, tool_input: { command } }
#   exit 0 — allow the tool call
#   exit 2 — block (stderr goes to Claude's context with the explanation)
#   jq missing — fail OPEN (exit 0): a missing hook dependency must never
#   turn into a blanket block of every Bash call.

# shellcheck disable=SC2016,SC2088,SC1003,SC2018,SC2019,SC2153,SC2020
# (literal $ / backtick / backslash in patterns are intentional: lexer-level matching)
set -uo pipefail

# shellcheck source=lib/log-decision.sh
source "${CLAUDE_PLUGIN_ROOT:?CLAUDE_PLUGIN_ROOT must be set by Claude Code}/hooks/lib/log-decision.sh"

HOOK_NAME="block-protected-push"

input="$(cat 2>/dev/null || true)"

if ! command -v jq >/dev/null 2>&1; then
  printf '⚠️  atelier:%s — jq missing; hook safety layer degraded, failing open (allow)\n' "$HOOK_NAME" >&2
  log_decision "$HOOK_NAME" "?" "" "allow" "jq missing — hook degraded to allow"
  exit 0
fi

tool_name="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null || true)"
command_str="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null || true)"

if [ "$tool_name" != "Bash" ]; then
  exit 0
fi
if [ -z "$command_str" ]; then
  exit 0
fi

# Fast path. Invariant: it exits 0 only when no deep-scan block path (the layer
# 1 floor, scan_script / scan_segment / gi_process / scan_runner_tokens and the
# fail-closed size, depth and stdin-payload paths) can fire. Inventory of what
# each block path needs in the command text, after quotes, backslashes and
# newlines are removed and letters are lower-cased (the filesystem may fold case,
# and the lexer joins `g"i"t` / `g\it` / a line continuation into one word):
#   - a `git` or `git-*` command word (gi_process, git-push, git-send-pack,
#     git-http-push, git-*, legacy_layer1, the oversize and depth fail-closed
#     paths): the text `git`;
#   - a word names_push accepts (an unresolved or glob command word, a runner
#     argument next to an expansion): the text `push` or `send-pack`, whatever
#     expansion, glob or brace characters surround it;
#   - the depth and heredoc-failure fail-closed paths (could_be_push): `push` or
#     `send-pack`;
#   - text a literal payload producer feeds to a shell reading stdin (payload_add:
#     `echo` args, `printf` format and arguments, `<<<` here-string words). The
#     deep scan joins every producer into one payload, one newline after each piece,
#     and re-lexes it, so a trailing backslash on one piece joins the next and
#     `git` / `push` can be built across pieces or from `printf` `%s` / `%b` / `%q`
#     with no single piece naming them: the text `echo`, `printf` or `<<<`, whether
#     or not a `%` appears. The stdin shell may be any bash/sh/zsh/dash/ksh/ash,
#     `source`, `.`, `eval` or a runner, so no narrower test on the shell word is
#     made. (A heredoc body is not a producer: it is command text, already covered
#     by the first two items.)
#   - a command word built from expansions with a push-shaped argument, or a
#     command built from literal assignments (#907): an expansion (`$`, backtick
#     or `{`) together with an `=`, a protected branch name, `force`, ` -f`, ` +` or
#     ` :`. A static substitution is a literal echo / printf, covered above.
# The oversize messages below report the arm that forwarded the command
# (FORWARD_REASON), so a new arm has to set its own phrase.
# Anything else is allowed here. (tr, not ${var//x/}: bash 3.2 substitution is
# quadratic on long commands)
norm="$(printf '%s' "$command_str" | tr -d "\\\\\"'\n" | LC_ALL=C tr 'A-Z' 'a-z')"
case "$norm" in
  *git*|*push*|*send-pack*) FORWARD_REASON="names git, push or send-pack" ;;
  *echo*|*printf*|*'<<<'*) FORWARD_REASON="contains a literal echo/printf/here-string producer" ;;
  *'$'*|*'`'*|*'{'*)
    case "$norm" in
      *=*|*main*|*master*|*develop*|*staging*|*force*|*' -f'*|*' +'*|*' :'*)
        FORWARD_REASON="builds a command from an expansion next to an assignment or a push-shaped argument" ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac

# Analysis cost is linear in command size and segment count (the bash lexer and
# per-segment resolver cost milliseconds per segment, several times that on a
# loaded host); an input past these bounds that names git fails closed instead
# of risking the hook timeout (which Claude Code treats as a non-blocking error,
# i.e. fail open). Every bound is checked before any lexing. The bounds sit well
# below what a legitimate Bash call needs; ANALYSIS_BUDGET_S is the backstop for
# inputs under the bounds that are still slow to analyse.
MAX_CMD_BYTES=100000
MAX_SEGMENTS=1500
ANALYSIS_BUDGET_S=5
DEADLINE=$((SECONDS + ANALYSIS_BUDGET_S))
oversize() { # reason detail
  printf '🚫 atelier:%s BLOCKED — %s (failing closed). Split it into smaller commands.\n' "$HOOK_NAME" "$1" >&2
  log_decision "$HOOK_NAME" "Bash" "$1" "block" "$2"
  exit 2
}
if [ "${#command_str}" -gt "$MAX_CMD_BYTES" ]; then
  oversize "command is ${#command_str} bytes and $FORWARD_REASON; too large to analyse for a push" "failing closed past $MAX_CMD_BYTES bytes"
fi

ORIG_COMMAND_STR="$command_str"

# Drop lines that are provably not a push before any lexing: a whole line that
# is `git <builtin non-push subcommand> <plain words>` — no quote, escape,
# expansion, glob, separator or redirection characters, no global option (so no
# -c alias / -C repo selection), and not the continuation of a backslash line.
# Git never lets an alias shadow these builtins, and a line with none of those
# characters cannot change how the surrounding text parses, so removing it
# changes neither the quoting nor the segmentation of the lines that remain.
IFS= read -r -d '' AWK_BENIGN <<'AWK' || true
BEGIN {
  ORS = "\n"; cont = 0
  re = "^[ \t]*git[ \t]+(status|log|diff|show|add|commit|fetch|pull|checkout|switch|branch|stash|rev-parse|ls-files|merge|reset|tag|remote|describe|blame|clean|restore|rm|mv|rev-list|cat-file|show-ref|for-each-ref|worktree|ls-remote|shortlog|cherry-pick|revert)([ \t]+[A-Za-z0-9_./=:@%,+-]+)*[ \t]*$"
}
{
  if (!cont && $0 ~ re) { cont = 0; next }
  print $0
  cont = ($0 ~ /\\$/)
}
AWK
command_str="$(printf '%s\n' "$command_str" | awk "$AWK_BENIGN")"
[ -n "$command_str" ] || exit 0
# the separators that start a new segment, counted without the bash lexer
# (newlines are not counted: quoted prose has many and costs little to lex)
seps="$(printf '%s' "$command_str" | tr -cd ';&|()`' | wc -c)"
if [ "${seps// /}" -gt "$MAX_SEGMENTS" ]; then
  oversize "command has about ${seps// /} segments and $FORWARD_REASON; too many to analyse for a push" "failing closed past $MAX_SEGMENTS segments"
fi

# shellcheck source=lib/shell-lex.sh
source "$CLAUDE_PLUGIN_ROOT/hooks/lib/shell-lex.sh"
# shellcheck source=lib/git-invocation.sh
source "$CLAUDE_PLUGIN_ROOT/hooks/lib/git-invocation.sh"

CUR_SEG_TEXT=""
MAX_DEPTH=4
ASSIGN_RE='^[A-Za-z_][A-Za-z0-9_]*='
REDIR_RE='^[0-9]*(>>|>\||&>|>|<)(.*)$'

block() {
  local reason="$1" detail="$2" segment="${3:-$CUR_SEG_TEXT}"
  segment="${segment:0:300}"
  cat >&2 <<MSG
🚫 atelier:block-protected-push BLOCKED
   Tool:    Bash(git push)
   Command: $segment
   Reason:  $reason
   Detail:  $detail
   Rule:    PLAN.md §3 / operator-rules.md — pushes to main/master/develop/staging and any hard-force push are denied categorically, regardless of the refspec or flag form used to express them.
   Action:  push only to \`origin task/<id>-<slug>\`; use \`--force-with-lease origin task/<id>-<slug>\` (never a plain \`+refspec\` or \`--force\`) to reconcile a diverged task branch.
   Override: none from inside this session — a genuine protected-branch or force push is the operator's call, made manually outside Claude Code.
MSG
  log_decision "$HOOK_NAME" "Bash" "$reason" "block" "$detail"
  exit 2
}

# --- single-quote masking ----------------------------------------------------
# The lexer drops quote information, so a `$(...)` or backtick that sat inside
# single quotes (a commit/PR body quoting `git push origin main` in backticks)
# would be rescanned as code. Mask `$` and backtick inside single quotes first
# (\002 / \003); bodies handed to a nested shell are unmasked before rescanning.
# Comments are skipped so an apostrophe in a comment cannot open a quote.
IFS= read -r -d '' AWK_MASK <<'AWK' || true
BEGIN { RS = "\001"; ORS = "" }
{
  s = $0; n = length(s); sq = 0; dq = 0; out = ""; prev = "\n"
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (sq) {
      if (c == "\047") { sq = 0; out = out c }
      else if (c == "$") out = out "\002"
      else if (c == "`") out = out "\003"
      else out = out c
      continue
    }
    if (dq) {
      if (c == "\\") { out = out c substr(s, i + 1, 1); i++ }
      else { if (c == "\"") dq = 0; out = out c }
      continue
    }
    if (c == "\\") { out = out c substr(s, i + 1, 1); i++; prev = "x"; continue }
    if (c == "\047") { sq = 1; out = out c; continue }
    if (c == "\"") { dq = 1; out = out c; continue }
    if (c == "#" && (prev == " " || prev == "\t" || prev == "\n" || prev == ";" || prev == "&" || prev == "|" || prev == "(")) {
      j = index(substr(s, i), "\n")
      if (j == 0) { out = out substr(s, i); i = n } else { out = out substr(s, i, j - 1); i = i + j - 2 }
      prev = "x"; continue
    }
    out = out c; prev = c
  }
  printf "%s", out
}
AWK

mask_sq() { printf '%s' "$1" | awk "$AWK_MASK"; }

unmask() { # echoes text with the masked $ / backtick restored
  local s="$1"
  s="${s//$'\002'/\$}"
  s="${s//$'\003'/\`}"
  printf '%s' "$s"
}

# Could this text be (part of) a git push? Used where recursion stops.
could_be_push() {
  local s
  s="${1//\\/}"; s="${s//\"/}"; s="${s//\'/}"
  gi_lc "$s"; s="$GI_LC"
  case "$s" in *push*|*send-pack*) return 0 ;; esac
  return 1
}

# Does this one word name push, for the unresolved-runner checks? Quotes and
# backslashes are dropped and the word is lower-cased; it is split into runs of
# name characters [a-z0-9_-], every other character ending a run. A run names push
# when it contains the push or send-pack word and one of these holds:
#   A. it starts with the word;
#   B. the text before the word is exactly one of the dashed entry-point
#      prefixes the hook already treats as git or plumbing push commands;
#   C. the character just before the run is an expansion or glob character
#      (masked single-quoted ones included, as a runner may evaluate them again),
#      so the real prefix is only decided when the command runs.
# Otherwise the word sits inside a fixed literal prefix that cannot become an
# entry point, and text to the right of a run never changes its prefix. The
# fail-closed size, depth and stdin-payload paths keep the broad substring test.
names_push() {
  local s c run="" prev=""
  s="${1//\\/}"; s="${s//\"/}"; s="${s//\'/}"
  gi_lc "$s"; s="$GI_LC"
  local n=${#s} k
  for ((k = 0; k <= n; k++)); do
    c="${s:k:1}"
    case "$c" in
      [abcdefghijklmnopqrstuvwxyz0123456789_-]) run+="$c"; continue ;;
    esac
    if [ -n "$run" ]; then
      case "$run" in
        *push*|*send-pack*)
          case "$run" in
            push*|send-pack*|git-push*|http-push*|git-http-push*|git-send-pack*|http-send-pack*|git-http-send-pack*) return 0 ;;
          esac
          case "$prev" in
            '$'|'`'|'{'|'}'|'('|')'|$'\002'|$'\003'|'*'|'?'|'['|']') return 0 ;;
          esac ;;
      esac
      run=""
    fi
    prev="$c"
  done
  return 1
}

# --- push classification ------------------------------------------------------
check_dest() { # refspec-side value (already stripped of '+'), label
  local d="$1" label="$2" nm
  if gi_has_expansion "$d"; then
    block "unresolved shell expansion in push refspec" "$label '$d' still contains a variable, substitution or brace expansion, so its destination cannot be resolved (failing closed)"
  fi
  gi_norm_dest "$d"
  [ "$GI_DST_TAG" -eq 1 ] && return 0
  if nm="$(gi_dest_protected "$GI_DST")"; then
    block "push targets protected branch '$nm'" "$label resolved destination ref to '$nm' (normalised from '$d')"
  fi
  return 0
}

check_refspec() { # refspec, label
  local r="${1#+}" label="$2" dst src cur
  case "$r" in "^"*) return 0 ;; esac
  case "$r" in
    *:*)
      src="${r%%:*}"; dst="${r#*:}"
      if [ -z "$src" ] && [ -z "$dst" ]; then
        block "matching push" "refspec ':' pushes every matching branch, protected ones included"
      fi
      if [ -z "$src" ]; then
        block "remote ref delete (empty-source refspec)" "$label '$r' has an empty source, which deletes '$dst' on the remote; deleting remote refs is denied for every branch and tag"
      fi
      [ -z "$dst" ] && dst="$src"
      ;;
    *) dst="$r" ;;
  esac
  case "$r" in
    HEAD|@)
      cur="$(gi_cur_branch)"
      [ -n "$cur" ] && dst="$cur"
      [ -z "$cur" ] && return 0
      ;;
  esac
  check_dest "$dst" "$label"
}

check_push() {
  local -a args=() pos=() refspecs=()
  local x i n t name hasval body c rest
  local hard=0 bulk=0 plus=0 prune=0 tags=0 delete=0 has_repo=0 endopt=0
  for x in ${GI_REST[@]+"${GI_REST[@]}"}; do args+=("$x"); done
  n=${#args[@]}; i=0
  while [ "$i" -lt "$n" ]; do
    t="${args[$i]}"; i=$((i + 1))
    if [ "$endopt" -eq 1 ]; then pos+=("$t"); continue; fi
    case "$t" in
      --) endopt=1 ;;
      --*)
        name="${t#--}"; hasval=0
        case "$name" in *=*) hasval=1; name="${name%%=*}" ;; esac
        if gi_has_expansion "$name"; then
          block "unresolved shell expansion in push option" "option '$t' still contains a variable, substitution or brace expansion (failing closed)"
        fi
        gi_push_long_opt "$name"
        case "$GI_OPT" in
          force) hard=1 ;;
          lease) : ;;
          all) bulk=1 ;;
          prune) prune=1 ;;
          tags) tags=1 ;;
          delete) delete=1 ;;
          receive-pack)
            # Decision (#808): blocked. It swaps the program that applies the
            # ref updates (a local path runs it through the shell), so no
            # destination reasoning about the push holds any more; no
            # sanctioned flow uses it.
            block "push --receive-pack/--exec override" "the remote-side receive program is replaced, so the resulting ref updates cannot be resolved" ;;
          repo) has_repo=1; [ "$hasval" -eq 0 ] && i=$((i + 1)) ;;
          push-option|recurse) [ "$hasval" -eq 0 ] && i=$((i + 1)) ;;
        esac
        ;;
      -?*)
        body="${t#-}"
        if gi_has_expansion "$body"; then
          block "unresolved shell expansion in push option" "option '$t' still contains a variable, substitution or brace expansion (failing closed)"
        fi
        rest="$body"
        while [ -n "$rest" ]; do
          c="${rest:0:1}"; rest="${rest:1}"
          case "$c" in
            f) hard=1 ;;
            d) delete=1 ;;
            o) [ -z "$rest" ] && i=$((i + 1)); break ;;
          esac
        done
        ;;
      +*) plus=1; pos+=("$t") ;;
      *) pos+=("$t") ;;
    esac
  done

  # Positionals: <remote> <refspec>... (with --repo the remote is not positional).
  for x in ${pos[@]+"${pos[@]}"}; do
    if gi_has_expansion "$x"; then
      block "unresolved shell expansion in push argument" "argument '$x' still contains a variable, substitution or brace expansion (failing closed)"
    fi
  done
  if [ "$has_repo" -eq 1 ]; then
    for x in ${pos[@]+"${pos[@]}"}; do refspecs+=("$x"); done
  elif [ "${#pos[@]}" -ge 2 ]; then
    refspecs=("${pos[@]:1}")
  fi

  for x in ${refspecs[@]+"${refspecs[@]}"}; do check_refspec "$x" "refspec"; done

  # Refspecs supplied by -c remote.<name>.push=... apply whenever git needs them.
  local e
  for e in ${GI_CFG[@]+"${GI_CFG[@]}"}; do
    case "${e%%=*}" in
      remote.*.push) check_refspec "${e#*=}" "config refspec" ;;
      remote.*.receivepack)
        # same decision as --receive-pack: the program that applies the ref updates is replaced
        block "remote receive-program override through -c" "the remote-side receive program is replaced, so the resulting ref updates cannot be resolved" ;;
    esac
  done

  if [ "${#refspecs[@]}" -eq 0 ] && [ "$tags" -eq 0 ] && [ "$delete" -eq 0 ] && [ "$bulk" -eq 0 ]; then
    # Decision (#808): --prune with no explicit refspec is blocked — it deletes
    # remote branches absent locally, protected ones included. With explicit
    # refspecs it is scoped to their destinations, already checked above
    # (a wildcard destination that could match a protected name blocks).
    if [ "$prune" -eq 1 ]; then
      block "push --prune without an explicit refspec" "--prune removes remote branches with no local counterpart, protected ones included"
    fi
    resolve_implicit_push
  fi

  if [ "$bulk" -eq 1 ]; then
    block "bulk push (--all/--mirror)" "bulk push updates every remote ref, including protected branches, without naming one (--mirror additionally deletes remote refs absent locally)"
  fi
  if [ "$hard" -eq 1 ] || [ "$plus" -eq 1 ]; then
    block "hard force push" "segment carries a hard --force/-f flag or a '+' hard-force refspec (--force-with-lease is the only sanctioned force form)"
  fi
}

# `git push` with no refspec: what git pushes comes from push configuration and
# the current branch, resolved read-only in the invocation's repository. An
# unresolvable repository (not a repo, detached HEAD) is tolerated: the push
# itself cannot succeed there.
resolve_implicit_push() {
  local cur pd merge line
  cur="$(gi_cur_branch)"
  if gi_cfg_lookup push.default; then pd="$GI_VAL"; elif gi_config_get push.default; then pd="$GI_VAL"; else pd=""; fi
  gi_lc "$pd"; pd="$GI_LC"

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    check_refspec "${line#* }" "configured push refspec"
  done < <(gi_git config --get-regexp '^remote\..*\.push$')

  case "$pd" in
    matching) block "matching push (push.default=matching)" "pushes every branch that exists on both sides, protected ones included" ;;
    upstream|tracking)
      if [ -n "$cur" ] && gi_config_get "branch.$cur.merge"; then
        merge="$GI_VAL"
        check_dest "$merge" "upstream of '$cur'"
      fi ;;
  esac
  if [ -n "$cur" ] && gi_is_protected_name "${cur##*/}"; then
    block "push targets protected branch '${cur##*/}'" "no refspec given and the current branch '$cur' is protected"
  fi
  return 0
}

# in-command write of alias or push configuration
check_config_write() {
  local -a args=()
  local x key readonly_flag=0 npos=0 keyseen="" add=0
  for x in ${GI_REST[@]+"${GI_REST[@]}"}; do args+=("$x"); done
  for x in ${args[@]+"${args[@]}"}; do
    case "$x" in
      --get|--get-all|--get-regexp|--get-urlmatch|-l|--list|--unset|--unset-all|--remove-section|--rename-section|--show-origin|--get-color|--get-colorbool)
        readonly_flag=1 ;;
      --add|--replace-all) add=1 ;;
      -*) ;;
      *)
        npos=$((npos + 1))
        if [ -z "$keyseen" ]; then
          gi_lc "$x"; key="$GI_LC"
          gi_key_is_push_risk "$key" && keyseen="$key"
        fi ;;
    esac
  done
  if [ "$readonly_flag" -eq 0 ] && [ -n "$keyseen" ] && { [ "$npos" -ge 2 ] || [ "$add" -eq 1 ]; }; then
    block "write of git alias / push configuration" "setting '$keyseen' can turn an innocuous command into a push or redirect where a push lands; agents never write alias or remote-push config"
  fi
  return 0
}

# External git subcommands (git-subtree and friends) can push internally, and
# their argument layout is not known here. Mirror the pre-#808 rule: every
# `push` argument starts a push-shaped tail that gets the same destination
# checks as `git push`; arguments with no `push` token stay allowed.
check_external_push() {
  local -a all=() tail=()
  local x i n lx
  for x in ${GI_REST[@]+"${GI_REST[@]}"}; do all+=("$x"); done
  n=${#all[@]}
  for ((i = 0; i < n; i++)); do
    gi_lc "${all[$i]}"; lx="$GI_LC"
    [ "$lx" = "push" ] || continue
    tail=()
    if [ "$((i + 1))" -lt "$n" ]; then tail=("${all[@]:$((i + 1))}"); fi
    GI_REST=(${tail[@]+"${tail[@]}"})
    check_push
  done
  return 0
}

# Builtins that run a user-supplied command line (submodule foreach, rebase
# --exec, bisect run): rescan it, so a nested push there is judged like a
# top-level one (the pre-#808 hook saw it because it split on `push` tokens).
check_exec_builtin() { # depth
  local depth="$1" i n x lx
  local -a all=()
  for x in ${GI_REST[@]+"${GI_REST[@]}"}; do all+=("$x"); done
  n=${#all[@]}
  for ((i = 0; i < n; i++)); do
    x="${all[$i]}"
    x="${x#--exec=}"
    case "$x" in -x?*) x="${x#-x}" ;; esac
    case "$x" in
      *[[:space:]]*) scan_script "$(unmask "$x")" $((depth + 1)) ;;
      *)
        gi_lc "${x##*/}"; lx="$GI_LC"
        # `git` and the dashed entry points (git-push, git-send-pack, ...) are on
        # PATH for exec children, so they start a command like bare `git` does
        if [ "$lx" = "git" ] || [[ "$lx" == git-* ]]; then
          scan_segment $((depth + 1)) "$x" "${all[@]:$((i + 1))}"
          return 0
        fi ;;
    esac
  done
  return 0
}

# Exec-capable option / config value class: git runs some option values, config
# values and environment values as shell command lines (remote-side program
# options, helper / editor / transport commands). Whitespace-bearing values of
# those are rescanned as scripts, so a nested push there is judged like a
# top-level one. -c values are rescanned whatever their key (the key set that
# runs commands is open-ended); option values only for the program options
# (matched on any prefix git accepts) and the short -u form.
scan_exec_values() { # depth first-cfg-index
  local depth="$1" from="$2" i n t name val hasval e x m pn
  local -a svr=(${GI_REST[@]+"${GI_REST[@]}"}) svo=(${GI_OPTS[@]+"${GI_OPTS[@]}"}) svc=(${GI_CFG[@]+"${GI_CFG[@]}"}) sva=(${SEG_ASSIGNS[@]+"${SEG_ASSIGNS[@]}"})
  local svs="$GI_SUB" sve="$GI_CFG_ENV_RISK" svt="$CUR_SEG_TEXT"
  local -a vals=()
  for ((i = from; i < ${#svc[@]}; i++)); do
    e="${svc[$i]}"; vals+=("${e#*=}")
  done
  if [ "$from" -eq 0 ]; then
    for x in ${sva[@]+"${sva[@]}"}; do
      case "${x%%=*}" in GIT_*|EDITOR|VISUAL|PAGER|SSH_ASKPASS) vals+=("${x#*=}") ;; esac
    done
  fi
  n=${#svr[@]}; i=0
  while [ "$i" -lt "$n" ]; do
    t="${svr[$i]}"; i=$((i + 1))
    case "$t" in
      --) break ;;
      --*)
        name="${t#--}"; hasval=0; val=""
        case "$name" in *=*) hasval=1; val="${name#*=}"; name="${name%%=*}" ;; esac
        [ -n "$name" ] || continue
        m=0
        for pn in upload-pack receive-pack exec; do
          case "$pn" in "$name"*) m=1 ;; esac
        done
        [ "$m" -eq 1 ] || continue
        if [ "$hasval" -eq 0 ]; then val="${svr[$i]:-}"; i=$((i + 1)); fi
        vals+=("$val") ;;
      -u?*) vals+=("${t#-u}") ;;
      -u) vals+=("${svr[$i]:-}"); i=$((i + 1)) ;;
    esac
  done
  for x in ${vals[@]+"${vals[@]}"}; do
    x="${x#!}"
    case "$x" in *[[:space:]]*|*'$('*|*'`'*|*$'\002'*|*$'\003'*) scan_script "$(unmask "$x")" $((depth + 1)) ;; esac
  done
  GI_REST=(${svr[@]+"${svr[@]}"}); GI_OPTS=(${svo[@]+"${svo[@]}"}); GI_CFG=(${svc[@]+"${svc[@]}"})
  SEG_ASSIGNS=(${sva[@]+"${sva[@]}"}); GI_SUB="$svs"; GI_CFG_ENV_RISK="$sve"; CUR_SEG_TEXT="$svt"
  return 0
}

# Resolve the git subcommand (expanding aliases) and classify.
gi_process() { # depth args...
  local depth="$1"; shift
  local hops=0 sub lsub val a x alias_key cfg_done=0
  local -a cur=("$@") rest=()
  gi_reset
  # GIT_DIR / GIT_WORK_TREE assignments select the repository like the options do
  for x in ${SEG_ASSIGNS[@]+"${SEG_ASSIGNS[@]}"}; do
    case "$x" in
      GIT_DIR=*) GI_OPTS+=("--git-dir=${x#*=}") ;;
      GIT_WORK_TREE=*) GI_OPTS+=("--work-tree=${x#*=}") ;;
      GIT_CONFIG_KEY_*=*|GIT_CONFIG_PARAMETERS=*|GIT_CONFIG_COUNT=*)
        gi_lc "${x#*=}"; a="$GI_LC"
        case "$a" in *alias.*|*push.default*|*.push*|*receivepack*|*uploadpack*) block "alias / push configuration through the environment" "$x injects git configuration that can turn a command into a push (failing closed)" ;; esac ;;
    esac
  done
  while :; do
    gi_walk ${cur[@]+"${cur[@]}"}
    if [ "$GI_CFG_ENV_RISK" -eq 1 ]; then
      block "alias / push configuration through --config-env" "the value comes from the environment and cannot be resolved (failing closed)"
    fi
    sub="$GI_SUB"
    [ -n "$sub" ] || return 0
    if gi_has_expansion "$sub"; then
      block "unresolved git subcommand" "git subcommand '$sub' still contains a variable, substitution or brace expansion (failing closed)"
    fi
    gi_lc "$sub"; lsub="$GI_LC"
    scan_exec_values "$depth" "$cfg_done"; cfg_done=${#GI_CFG[@]}
    case "$lsub" in
      push) check_push; return 0 ;;
      send-pack|http-push)
        block "push plumbing command (git $lsub)" "git $lsub updates remote refs directly and bypasses the push destination checks; it is blocked categorically" ;;
      config) check_config_write; return 0 ;;
    esac
    case "$lsub" in submodule|rebase|bisect) check_exec_builtin "$depth"; return 0 ;; esac
    gi_is_builtin_nonpush "$lsub" && return 0

    # alias: in-invocation -c first, then persistent config
    alias_key="alias.$lsub"
    val=""
    if gi_cfg_lookup "$alias_key"; then val="$GI_VAL"
    elif gi_config_get "$alias_key"; then val="$GI_VAL"
    else check_exec_builtin "$depth"; check_external_push; return 0
    fi
    hops=$((hops + 1))
    rest=()
    for x in ${GI_REST[@]+"${GI_REST[@]}"}; do rest+=("$x"); done
    if [ "$hops" -gt "$MAX_DEPTH" ]; then
      block "git alias expansion too deep" "alias chain '$sub' exceeds the recursion bound (failing closed)"
    fi
    case "$val" in
      '!'*)
        # shell alias: the body is re-lexed and rescanned with the arguments appended
        a="$(unmask "${val#!}")"
        for x in ${rest[@]+"${rest[@]}"}; do a+=" $(printf '%q' "$x")"; done
        scan_script "$a" $((depth + 1))
        return 0 ;;
    esac
    mask_and_lex_alias "$val"
    cur=()
    for x in ${TOKS[@]+"${TOKS[@]}"} ${rest[@]+"${rest[@]}"}; do cur+=("$x"); done
    # keep -c/-C collected so far: gi_walk appends, so only reset the sub/rest
  done
}

mask_and_lex_alias() { # alias value → TOKS (first segment only; aliases are one command)
  local v
  v="$(mask_sq "$1")"
  lex "$v"
  local -a segs=()
  IFS="$RS" read -r -d '' -a segs <<< "$LEX_OUT" || true
  split_tokens "${segs[0]:-}"
  local i
  # (index loop, not ${!TOKS[@]+...}: bash 4.4+ reads that as an indirect expansion)
  for ((i = 0; i < ${#TOKS[@]}; i++)); do TOKS[i]="$(unmask "${TOKS[$i]}")"; done
}

# --- segment scan --------------------------------------------------------------
SEG_ASSIGNS=()

# Skip the options of a wrapper command; echoes how many tokens to skip.
wrapper_skip() { # wrapper-name, tokens after it...
  local w="$1"; shift
  local k=0 t
  for t in "$@"; do
    case "$t" in
      --) k=$((k + 1)); break ;;
      -*)
        k=$((k + 1))
        case "$w:$t" in
          env:-u|env:-C|env:-S|nice:-n|sudo:-u|sudo:-g|sudo:-h|sudo:-p|sudo:-C|sudo:-D|sudo:-R|timeout:-s|timeout:-k|xargs:-I|xargs:-n|xargs:-P|xargs:-L|xargs:-s|xargs:-d|xargs:-E|xargs:-J|xargs:-a|xargs:--arg-file|setsid:-x|command:-x)
            k=$((k + 1)) ;;
        esac ;;
      *) break ;;
    esac
  done
  printf '%d' "$k"
}

# Text a shell could later read from stdin, collected from literal producers in
# the current script (echo/printf args, here-string words) regardless of order, so
# `echo X | bash`, `bash <<< X` and `bash <(echo X)` are all judged the same way.
# It is rescanned as a script only when the script also has a shell reading stdin
# (STDIN_SHELL=1). A payload that is not statically known (a file, another
# command's output) stays in the documented residual gaps.
PAYLOAD=""
STDIN_SHELL=0
# Two more views of the same producers, rescanned next to PAYLOAD (#907): the
# text the producers really print, concatenated in order with no separator other
# than the newline an echo adds (a trailing backslash then joins the next piece
# exactly as the stdin shell reads it). PAYLOAD_X decodes echo arguments the way
# `echo -e` / zsh / dash print them, PAYLOAD_R leaves them raw the way bash's
# plain echo prints them. PAYLOAD above stays the lenient per-piece model, so the
# new views only add blocks.
PAYLOAD_X=""
PAYLOAD_R=""

payload_add() { # text — add literal producer text, with printf/echo \n escapes honoured
  local txt="$1"
  if [ "${#txt}" -lt 20000 ]; then
    txt="${txt//\\n/$'\n'}"; txt="${txt//\\t/ }"; txt="${txt//\\r/ }"
  fi
  PAYLOAD+="$txt"$'\n'
}

payload_x_add() { # decoded-stream text [raw-echo-stream text]
  PAYLOAD_X+="$1"; PAYLOAD_R+="${2-$1}"
}

UNM=""
unm() { # text → UNM, the masked $ / backtick restored (no subshell)
  UNM="${1//$'\002'/\$}"
  UNM="${UNM//$'\003'/\`}"
}

# Escape decoder, left to right, as printf (format and %b) and echo -e print the
# text: \\ \n \t \r \a \b \f \v \e, \c (stop), octal (\nnn, \0nnn) and \xHH.
# Any other backslash sequence, and a lone trailing backslash, is kept unchanged.
# $2 = fmt reads a format's octal form (\0 takes at most two more digits).
# Sets DEC, and DEC_STOP=1 when \c cut the output (not in fmt mode: a format keeps \c as text, as bash and dash printf do). Text past the 20000-byte bound
# is not decoded (the callers' own size paths cover it).
DEC=""; DEC_STOP=0
# shellcheck disable=SC2059
# (the escape built here from digits only is the printf format on purpose)
esc_decode() { # text [fmt]
  local s="$1" mode="${2:-b}" out="" c run oct hex n max ch
  DEC_STOP=0
  if [ "${#s}" -ge 20000 ]; then DEC="$s"; return 0; fi
  while :; do
    case "$s" in *'\'*) ;; *) out+="$s"; break ;; esac
    out+="${s%%\\*}"; s="${s#*\\}"
    c="${s:0:1}"
    case "$c" in
      '') out+='\'; break ;;
      '\') out+='\'; s="${s:1}" ;;
      n) out+=$'\n'; s="${s:1}" ;;
      t) out+=$'\t'; s="${s:1}" ;;
      r) out+=$'\r'; s="${s:1}" ;;
      a) out+=$'\a'; s="${s:1}" ;;
      b) out+=$'\b'; s="${s:1}" ;;
      f) out+=$'\f'; s="${s:1}" ;;
      v) out+=$'\v'; s="${s:1}" ;;
      e|E) out+=$'\e'; s="${s:1}" ;;
      c) if [ "$mode" = fmt ]; then out+='\c'; s="${s:1}"; else DEC_STOP=1; break; fi ;;
      [0-7])
        run="${s%%[!0-7]*}"; max=3
        [ "$c" = 0 ] && [ "$mode" = b ] && max=4
        oct="${run:0:$max}"; s="${s:${#oct}}"
        n=$((8#$oct & 255))
        if [ "$n" -ne 0 ]; then printf -v oct '%03o' "$n"; printf -v ch "\\$oct"; out+="$ch"; fi ;;
      x)
        run="${s:1}"; run="${run%%[!0-9a-fA-F]*}"; hex="${run:0:2}"
        if [ -z "$hex" ]; then out+='\x'; s="${s:1}"
        else
          s="${s:$((1 + ${#hex}))}"
          n=$((16#$hex))
          if [ "$n" -ne 0 ]; then printf -v oct '%03o' "$n"; printf -v ch "\\$oct"; out+="$ch"; fi
        fi ;;
      *) out+="\\$c"; s="${s:1}" ;;
    esac
  done
  DEC="$out"
}

# What `printf FORMAT ARGS...` prints (PX): the format is walked left to right,
# escapes decoded in place, each conversion taking the next argument (%b decodes
# it, every other conversion keeps it literal), and the format is reused while
# arguments remain. Text and arguments arrive already unmasked.
PX=""
PF_SPEC_RE='^%[-+ #0-9.*]*([a-zA-Z%])'
printf_expand() { # format args...
  local fmt="$1"; shift
  local -a a=("$@")
  local na=${#a[@]} ai=0 round=0 consumed s pre conv arg out="" stop=0
  while [ "$round" -lt 64 ] && [ "$stop" -eq 0 ] && [ "${#out}" -lt 20000 ]; do
    round=$((round + 1)); consumed=0; s="$fmt"
    while [ -n "$s" ]; do
      pre="${s%%\%*}"
      if [ -n "$pre" ]; then
        esc_decode "$pre" fmt; out+="$DEC"
        if [ "$DEC_STOP" -eq 1 ]; then stop=1; break; fi
        s="${s:${#pre}}"
        continue
      fi
      if [[ "$s" =~ $PF_SPEC_RE ]]; then
        conv="${BASH_REMATCH[1]}"; s="${s:${#BASH_REMATCH[0]}}"
        if [ "$conv" = "%" ]; then out+="%"; continue; fi
        arg=""; [ "$ai" -lt "$na" ] && arg="${a[$ai]}"
        ai=$((ai + 1)); consumed=1
        if [ "$conv" = b ]; then
          esc_decode "$arg"; out+="$DEC"
          if [ "$DEC_STOP" -eq 1 ]; then stop=1; break; fi
        else
          out+="$arg"
        fi
      else
        out+="%"; s="${s:1}"
      fi
    done
    [ "$consumed" -eq 1 ] && [ "$ai" -lt "$na" ] || break
  done
  PX="$out"
}

# echo's leading options and joined arguments: EC_TXT, EC_NL (0 for -n), EC_MODE
# (0 plain, 1 -e, 2 -E).
EC_TXT=""; EC_NL=1; EC_MODE=0
EC_FLAG_RE='^-[neE]+$'
echo_parse() { # args...
  local x
  EC_TXT=""; EC_NL=1; EC_MODE=0
  while [ "$#" -gt 0 ] && [[ "$1" =~ $EC_FLAG_RE ]]; do
    x="$1"
    case "$x" in *n*) EC_NL=0 ;; esac
    case "$x" in *E*) EC_MODE=2 ;; esac
    case "$x" in *e*) EC_MODE=1 ;; esac
    shift
  done
  while [ "$#" -gt 0 ]; do
    EC_TXT+="$1"; shift
    [ "$#" -gt 0 ] && EC_TXT+=" "
  done
}

# Static evaluation of a command substitution made only of literal echo / printf
# commands with no expansion, glob or redirection. SE_OUT is the text the
# substitution yields (trailing newlines dropped); the return status is 0 only
# when the whole script was static. An echo whose text has a backslash and no
# -e / -E prints differently in bash and in sh / zsh: SE_AMBIG=1 then, and a
# second evaluation with SE_ECHO_DEC=1 gives the decoding shells' text.
SE_OUT=""; SE_AMBIG=0; SE_ECHO_DEC=0; SE_UNRES=0
se_script() { # inner script
  local script="$1" seg w lw a out="" txt
  local -a segs=() tk=()
  [ "${#script}" -lt 4000 ] || return 1
  case "$script" in *'<'*|*'>'*) return 1 ;; esac
  lex "$script"
  IFS="$RS" read -r -d '' -a segs <<< "$LEX_OUT" || true
  [ "${#segs[@]}" -le 16 ] || return 1
  for seg in ${segs[@]+"${segs[@]}"}; do
    [ -n "$seg" ] || continue
    split_tokens "$seg"
    tk=(${TOKS[@]+"${TOKS[@]}"})
    [ "${#tk[@]}" -gt 0 ] || continue
    for a in "${tk[@]}"; do
      case "$a" in *'$'*|*'`'*|*'{'*|*'*'*|*'?'*|*'['*) return 1 ;; esac
    done
    gi_lc "${tk[0]}"; lw="$GI_LC"
    case "$lw" in
      echo)
        echo_parse "${tk[@]:1}"
        unm "$EC_TXT"; txt="$UNM"
        if [ "$EC_MODE" -eq 1 ] || { [ "$EC_MODE" -eq 0 ] && [ "$SE_ECHO_DEC" -eq 1 ]; }; then
          esc_decode "$txt"; txt="$DEC"
          if [ "$DEC_STOP" -eq 1 ]; then out+="$txt"; continue; fi
        elif [ "$EC_MODE" -eq 0 ]; then
          case "$txt" in *'\'*) SE_AMBIG=1 ;; esac
        fi
        out+="$txt"
        [ "$EC_NL" -eq 1 ] && out+=$'\n' ;;
      printf)
        [ "${#tk[@]}" -ge 2 ] || return 1
        local -a pf=()
        for a in "${tk[@]:1}"; do unm "$a"; pf+=("$UNM"); done
        [ "${pf[0]}" = "-v" ] && return 1
        if [ "${pf[0]}" = "--" ]; then pf=("${pf[@]:1}"); fi
        [ "${#pf[@]}" -ge 1 ] || return 1
        printf_expand "${pf[@]}"; out+="$PX" ;;
      *) return 1 ;;
    esac
  done
  while [ "${out%$'\n'}" != "$out" ]; do out="${out%$'\n'}"; done
  SE_OUT="$out"
  return 0
}

# Literal assignments of the current script (NAME=value segments, and prefix
# assignments of the segment being scanned): a later $NAME / ${NAME} reference is
# replaced by the value when a command word or argument is rescanned. A value that
# is not statically known is stored as the \001 mark, so an older value never
# stands in for it.
LT_N=(); LT_V=()
LT_VAL=""
LT_UNKNOWN=$'\001'
lt_set() { # name value
  [ "${#LT_N[@]}" -lt 256 ] || return 0
  LT_N+=("$1"); LT_V+=("$2")
}
lt_get() { # name → LT_VAL; status 1 when unknown
  local k
  for ((k = ${#LT_N[@]} - 1; k >= 0; k--)); do
    if [ "${LT_N[$k]}" = "$1" ]; then
      LT_VAL="${LT_V[$k]}"
      [ "$LT_VAL" = "$LT_UNKNOWN" ] && return 1
      return 0
    fi
  done
  return 1
}

# Expand statically known substitutions and table variables in one token. SE_OUT
# gets the result; the status is 0 when something was replaced. SE_UNRES=1 when a
# command substitution in the token could not be evaluated statically.
SE_RE_BRACE='^\$\{([A-Za-z_][A-Za-z0-9_]*)\}'
SE_RE_NAME='^\$([A-Za-z_][A-Za-z0-9_]*)'
se_expand() { # token
  local s="$1" out="" pre len inner changed=0 name
  SE_UNRES=0
  while [ -n "$s" ]; do
    pre="${s%%[\$\`]*}"
    if [ "$pre" = "$s" ]; then out+="$s"; break; fi
    out+="$pre"; s="${s:${#pre}}"
    case "$s" in
      '$('*|'`'*)
        if [ "${s:0:1}" = '`' ]; then len="$(_subst_len '`' "$s")"; else len="$(_subst_len '$' "$s")"; fi
        if [ "$len" -eq 0 ]; then out+="$s"; s=""; SE_UNRES=1; break; fi
        if [ "${s:0:1}" = '`' ]; then inner="${s:1:$((len - 2))}"; else inner="${s:2:$((len - 3))}"; fi
        if se_script "$inner"; then
          out+="$SE_OUT"; changed=1
        else
          out+="${s:0:$len}"; SE_UNRES=1
        fi
        s="${s:$len}" ;;
      *)
        if [[ "$s" =~ $SE_RE_BRACE ]] || [[ "$s" =~ $SE_RE_NAME ]]; then
          name="${BASH_REMATCH[1]}"
          if lt_get "$name"; then out+="$LT_VAL"; changed=1; else out+="${BASH_REMATCH[0]}"; fi
          s="${s:${#BASH_REMATCH[0]}}"
        else
          out+='$'; s="${s:1}"
        fi ;;
    esac
  done
  SE_OUT="$out"
  [ "$changed" -eq 1 ]
}

lt_record() { # NAME=value token (masked)
  local name="${1%%=*}" val="${1#*=}"
  if [ "${#val}" -ge 4000 ]; then lt_set "$name" "$LT_UNKNOWN"; return 0; fi
  case "$val" in
    *'$'*|*'`'*)
      if se_expand "$val" && [ "$SE_UNRES" -eq 0 ]; then
        case "$SE_OUT" in *'$'*|*'`'*) lt_set "$name" "$LT_UNKNOWN" ;; *) lt_set "$name" "$SE_OUT" ;; esac
      else
        lt_set "$name" "$LT_UNKNOWN"
      fi ;;
    *) unm "$val"; lt_set "$name" "$UNM" ;;
  esac
  return 0
}

# A word that looks like a push argument: a protected destination (the check_dest
# rules, no block), a force flag, a `+refspec`, or an empty-source delete refspec.
push_shaped_arg() { # word
  local x="$1" dst
  case "$x" in
    --force|--force=*|-f|+?*) return 0 ;;
    :?*) return 0 ;;
  esac
  case "$x" in
    *:*) dst="${x#*:}" ;;
    *) dst="$x" ;;
  esac
  gi_has_expansion "$dst" && return 1
  gi_norm_dest "$dst"
  [ "$GI_DST_TAG" -eq 1 ] && return 1
  gi_dest_protected "$GI_DST" >/dev/null && return 0
  return 1
}

# Rescan a segment whose command word or arguments name table variables or hold a
# statically evaluable substitution, with those replaced. The original segment is
# still judged by the caller afterwards, so this only adds blocks. A command word
# that expands to several words is split like the shell would; one that expands
# to shell syntax is rescanned as a script.
se_rescan_segment() { # depth tokens... (command word first)
  local depth="$1"; shift
  local x pass changed any=0 uw first rest unres0=0
  local -a et=() words=() sva=(${SEG_ASSIGNS[@]+"${SEG_ASSIGNS[@]}"})
  local svt="$*"
  CUR_SEG_TEXT="$svt"
  for x in "$@"; do
    case "$x" in *'$'*|*'`'*) any=1; break ;; esac
  done
  [ "$any" -eq 1 ] || return 0
  [ "$depth" -lt "$MAX_DEPTH" ] || return 0
  # prefix assignments of this segment count as table entries for the rescan only
  local nsave=${#LT_N[@]}
  for x in ${sva[@]+"${sva[@]}"}; do lt_record "$x"; done
  for pass in 0 1; do
    SE_ECHO_DEC="$pass"; SE_AMBIG=0; changed=0; et=(); unres0=0; first=1
    for x in "$@"; do
      if se_expand "$x"; then changed=1; et+=("$SE_OUT"); else et+=("$x"); fi
      if [ "$first" -eq 1 ]; then unres0="$SE_UNRES"; first=0; fi
    done
    SE_ECHO_DEC=0
    if [ "$changed" -eq 1 ]; then
      uw="${et[0]}"
      case "$uw" in
        *[';&|()<>`']*|*$'\n'*)
          rest="${et[*]:1}"
          scan_script "$(unmask "$uw $rest")" $((depth + 1)) ;;
        *)
          read -ra words <<< "$uw"
          if [ "${#words[@]}" -gt 0 ]; then
            scan_segment $((depth + 1)) "${words[@]}" ${et[@]+"${et[@]:1}"}
          fi ;;
      esac
      SEG_ASSIGNS=(${sva[@]+"${sva[@]}"}); CUR_SEG_TEXT="$svt"
    fi
    [ "$pass" -eq 0 ] && [ "$SE_AMBIG" -eq 1 ] || break
  done
  LT_N=(${LT_N[@]+"${LT_N[@]:0:$nsave}"}); LT_V=(${LT_V[@]+"${LT_V[@]:0:$nsave}"})
  if [ "$unres0" -eq 1 ]; then
    case "$1" in *'$('*|*'`'*)
      if could_be_push "$svt"; then
        block "unresolved command substitution in a push" "the command word is a substitution that cannot be evaluated statically and the segment could be a git push (failing closed)" "$svt"
      fi ;;
    esac
  fi
  return 0
}

# Commands whose arguments are data, never executed: a protected-push shape in
# their words is prose (a search pattern, a message, a path) and stays allowed.
# Every other command word is treated as a possible command runner: its remaining
# tokens are scanned for an embedded command (see scan_segment).
is_data_command() { # lowercased basename
  case "$1" in
    echo|printf|cat|gh|rg|grep|egrep|fgrep|ag|ack|head|tail|wc|sort|uniq|tee|ls|diff|cmp|less|more|tr|cut|jq|yq|column|true|false|:|test|'['|'[['|read|cd|pwd|mkdir|rmdir|touch|rm|cp|mv|ln|chmod|chown|stat|file|basename|dirname|realpath|readlink|date|sleep|which|type|whereis|open|pbcopy|pbpaste|curl|wget|mktemp|tar|unzip|zip|gzip|gunzip|shasum|md5|md5sum|sha256sum|base64|printenv|export|unset|alias) return 0 ;;
  esac
  return 1
}

is_shell_name() { # lowercased basename
  case "$1" in bash|sh|zsh|dash|ksh|ash) return 0 ;; esac
  return 1
}

# Unknown command word (caffeinate, stdbuf, arch, script, watch, flock, parallel,
# ssh, pnpm exec, ...): any later token that starts a command is scanned like a
# command of its own, and a token with whitespace that mentions git is rescanned
# as a script (`ssh host 'git push ...'`, `watch 'git push ...'`). The runner is
# blocked when one argument names push (names_push) and another still has
# expansion.
scan_runner_tokens() { # depth tokens... (command word included)
  local depth="$1"; shift
  local -a tk=("$@")
  local n=${#tk[@]} j x nb lx hasexp=0 haspush=0
  for ((j = 0; j < n; j++)); do
    x="${tk[$j]}"
    # a huge argument is not rescanned (per-character lexing is the cost): it
    # fails closed when it names both git and push, and is otherwise skipped
    if [ "${#x}" -ge 4000 ]; then
      # two linear scans: a single `*git*push*` glob is quadratic on long input
      nb="$(printf '%s' "$x" | tr -d "\\\\\"'")"
      case "$nb" in
        *[pP][uU][sS][hH]*)
          case "$nb" in
            *[gG][iI][tT]*) block "oversized command-runner argument that names git push" "a ${#x}-byte argument of an unlisted command runner mentions git and push; too large to analyse (failing closed)" "${tk[0]}" ;;
          esac ;;
      esac
      continue
    fi
    if gi_has_expansion "$x"; then hasexp=1; fi
    if names_push "$x"; then haspush=1; fi
    case "$x" in
      *[[:space:]]*)
        scan_script "$(unmask "$x")" $((depth + 1))
        # `NAME=cmd args` / `--exec=cmd args`: the value is a command line too
        case "$x" in [-A-Za-z_]*=*) scan_script "$(unmask "${x#*=}")" $((depth + 1)) ;; esac
        CUR_SEG_TEXT="${tk[*]-}" ;;
      *)
        nb="${x##*/}"; gi_lc "$nb"; lx="$GI_LC"
        if [ "$lx" = "git" ] || [[ "$lx" == git-* ]] || is_shell_name "$lx" || [ "$lx" = "eval" ]; then
          scan_segment $((depth + 1)) "$x" ${tk[@]+"${tk[@]:$((j + 1))}"}
          return 0
        fi ;;
    esac
  done
  if [ "$hasexp" -eq 1 ] && [ "$haspush" -eq 1 ]; then
    block "unresolved command word in a push" "an unlisted command runner has an argument naming push and another that still contains shell expansion, so the command it runs cannot be resolved (failing closed)"
  fi
  return 0
}

scan_segment() { # depth tokens...
  local depth="$1"; shift
  local -a raw=("$@") t=()
  local x i n skip w base lbase body k nxt sx=0
  CUR_SEG_TEXT="${raw[*]-}"
  [ "${#raw[@]}" -gt 0 ] || return 0

  for x in "${raw[@]}"; do
    case "$x" in *'$('*|*'`'*) scan_subst "$x" "$depth" ;; esac
  done

  # a here-string word is literal stdin text for whatever reads it
  n=${#raw[@]}
  for ((i = 0; i < n; i++)); do
    x="${raw[$i]}"
    case "$x" in
      '<<<') payload_add "$(unmask "${raw[$((i + 1))]:-}")"; unm "${raw[$((i + 1))]:-}"; payload_x_add "$UNM"$'\n' ;;
      '<<<'?*) payload_add "$(unmask "${x#<<<}")"; unm "${x#<<<}"; payload_x_add "$UNM"$'\n' ;;
    esac
  done

  # drop redirections (`> file`, `2>&1`, `< in`, `<<< word`, `<< EOF`)
  i=0
  while [ "$i" -lt "$n" ]; do
    x="${raw[$i]}"; i=$((i + 1))
    case "$x" in '<<<'|'<<'|'<<-') i=$((i + 1)); continue ;; esac
    if [[ "$x" =~ $REDIR_RE ]]; then
      [ -z "${BASH_REMATCH[2]}" ] && i=$((i + 1))
      continue
    fi
    t+=("$x")
  done
  n=${#t[@]}
  [ "$n" -gt 0 ] || return 0

  SEG_ASSIGNS=()
  i=0
  while [ "$i" -lt "$n" ]; do
    w="${t[$i]}"
    if [[ "$w" =~ $ASSIGN_RE ]]; then SEG_ASSIGNS+=("$w"); i=$((i + 1)); continue; fi
    base="${w##*/}"
    gi_lc "$base"; lbase="$GI_LC"
    case "$lbase" in
      '{'|'}'|'!'|if|then|else|elif|do|while|until|time|coproc|exec|nohup|builtin|command|setsid)
        i=$((i + 1))
        skip="$(wrapper_skip "$lbase" ${t[@]+"${t[@]:$i}"})"; i=$((i + skip))
        continue ;;
      nice|sudo|timeout|xargs)
        i=$((i + 1))
        skip="$(wrapper_skip "$lbase" ${t[@]+"${t[@]:$i}"})"
        # the text xargs reads becomes the arguments of what it starts
        [ "$lbase" = "xargs" ] && sx=1
        i=$((i + skip))
        [ "$lbase" = "timeout" ] && i=$((i + 1))
        continue ;;
      env)
        i=$((i + 1))
        while [ "$i" -lt "$n" ]; do
          x="${t[$i]}"
          if [[ "$x" =~ $ASSIGN_RE ]]; then SEG_ASSIGNS+=("$x"); i=$((i + 1))
          else
            skip="$(wrapper_skip env "${t[@]:$i}")"
            [ "$skip" -gt 0 ] && { i=$((i + skip)); continue; }
            break
          fi
        done
        continue ;;
    esac
    break
  done
  if [ "$i" -ge "$n" ]; then
    # only assignments: later segments of this script see the values
    if [ "${#SEG_ASSIGNS[@]}" -eq "$n" ]; then
      for x in "${SEG_ASSIGNS[@]}"; do lt_record "$x"; done
    fi
    return 0
  fi
  w="${t[$i]}"
  base="${w##*/}"
  gi_lc "$base"; lbase="$GI_LC"
  local -a after=()
  if [ "$((i + 1))" -lt "$n" ]; then after=("${t[@]:$((i + 1))}"); fi

  case "$lbase" in
    export|declare|local|readonly|typeset)
      for x in ${after[@]+"${after[@]}"}; do
        if [[ "$x" =~ $ASSIGN_RE ]]; then lt_record "$x"; fi
      done ;;
  esac

  # a command word or argument built from known variables or a static
  # substitution: also judge the command those expand to
  se_rescan_segment "$depth" "$w" ${after[@]+"${after[@]}"}

  # unresolved command word: block only when the command word or an argument
  # names push under the closed rule of names_push, or has the shape of a push
  # argument (a protected destination, a force flag, a delete refspec)
  if gi_has_expansion "$w" || case "$w" in *'*'*|*'?'*|*'['*) true ;; *) false ;; esac; then
    if names_push "$w"; then
      block "unresolved command word in a push" "command word '$w' still contains shell expansion and the segment mentions push (failing closed)"
    fi
    for x in ${after[@]+"${after[@]}"}; do
      if names_push "$x"; then
        block "unresolved command word in a push" "command word '$w' still contains shell expansion and an argument names push (failing closed)"
      fi
    done
    # a command word that starts with an expansion and another argument that
    # still has one (the subcommand slot: `$G $P origin main`) next to an argument
    # shaped like a push destination: nothing names push, the command is unknown
    case "$w" in
      '$'*|'`'*)
        local xexp=0 xshape=""
        for x in ${after[@]+"${after[@]}"}; do
          gi_has_expansion "$x" && xexp=1
          [ -z "$xshape" ] && push_shaped_arg "$x" && xshape="$x"
        done
        if [ "$xexp" -eq 1 ] && [ -n "$xshape" ]; then
          block "unresolved command word with a push-shaped argument" "command word '$w' and another argument still contain shell expansion, and argument '$xshape' has the shape of a push destination, force flag or delete refspec (failing closed)"
        fi ;;
    esac
    return 0
  fi

  case "$lbase" in
    git) gi_process "$depth" ${after[@]+"${after[@]}"} ;;
    git-push)
      gi_reset
      for x in ${after[@]+"${after[@]}"}; do GI_REST+=("$x"); done
      check_push ;;
    git-send-pack|git-http-push)
      block "push plumbing command ($lbase)" "$lbase updates remote refs directly and bypasses the push destination checks; it is blocked categorically" ;;
    git-*)
      gi_reset
      for x in ${after[@]+"${after[@]}"}; do GI_REST+=("$x"); done
      check_exec_builtin "$depth"; check_external_push ;;
    bash|sh|zsh|dash|ksh|ash)
      k=0; body=""; local sflag=0 file=""
      while [ "$k" -lt "${#after[@]}" ]; do
        x="${after[$k]}"; k=$((k + 1))
        case "$x" in
          --) file="${after[$k]:-}"; break ;;
          -o|+o|-O|+O|--rcfile|--init-file) k=$((k + 1)) ;;
          --*) ;;
          -*c*) body="${after[$k]:-}"; break ;;
          -*s*) sflag=1 ;;
          -*|+*) ;;
          *) file="$x"; break ;;
        esac
      done
      [ -n "$body" ] && scan_script "$(unmask "$body")" $((depth + 1))
      # no script file (or -s, or a stdin path): the shell reads its script from
      # stdin, so the literal text feeding it is rescanned when the script ends
      if [ -z "$body" ]; then
        case "$file" in ''|-|/dev/stdin|/dev/fd/*|/proc/self/fd/*) STDIN_SHELL=1 ;; esac
        [ "$sflag" -eq 1 ] && STDIN_SHELL=1
      fi
      # xargs hands the text it reads to this shell as its script or its -c body
      # (an empty body or the replace-string, e.g. `xargs -I X sh -c X`)
      [ "$sx" -eq 1 ] && STDIN_SHELL=1
      ;;
    source|.)
      case "${after[0]:-}" in ''|/dev/*|/proc/*) STDIN_SHELL=1 ;; esac
      [ "$sx" -eq 1 ] && STDIN_SHELL=1
      ;;
    eval)
      body=""
      for x in ${after[@]+"${after[@]}"}; do body+="$x "; done
      [ -n "$body" ] && scan_script "$(unmask "$body")" $((depth + 1))
      [ "$sx" -eq 1 ] && STDIN_SHELL=1
      ;;
    find)
      k=0
      while [ "$k" -lt "${#after[@]}" ]; do
        case "${after[$k]}" in
          -exec|-execdir|-ok|-okdir)
            nxt=("${after[@]:$((k + 1))}")
            scan_segment "$depth" ${nxt[@]+"${nxt[@]}"}
            CUR_SEG_TEXT="${raw[*]-}"
            break ;;
        esac
        k=$((k + 1))
      done ;;
    echo)
      body=""
      for x in ${after[@]+"${after[@]}"}; do
        case "$x" in -n|-e|-E|-ne|-en|-nE|-En|-eE|-Ee) continue ;; esac
        body+="$x "
      done
      payload_add "$(unmask "$body")"
      echo_parse ${after[@]+"${after[@]}"}
      unm "$EC_TXT"
      local etxt="$UNM" erawt
      erawt="$etxt"
      if [ "$EC_MODE" -ne 2 ]; then
        esc_decode "$etxt"; etxt="$DEC"
        [ "$DEC_STOP" -eq 1 ] && EC_NL=0
      fi
      [ "$EC_MODE" -eq 1 ] && erawt="$etxt"
      if [ "$EC_NL" -eq 1 ]; then payload_x_add "$etxt"$'\n' "$erawt"$'\n'; else payload_x_add "$etxt" "$erawt"; fi ;;
    printf)
      local -a pa=() px=()
      local rest acc ai=0 guard=0 pn pre1 arg
      for x in ${after[@]+"${after[@]}"}; do pa+=("$x"); done
      pn=$((${#pa[@]} - 1))
      if [ "$pn" -ge 0 ] && [ "${pa[0]}" != "-v" ]; then
        for x in "${pa[@]}"; do unm "$x"; px+=("$UNM"); done
        printf_expand "${px[@]}"; payload_x_add "$PX"
        rest="${pa[0]}"; acc=""
        while [ "$guard" -lt 64 ]; do
          guard=$((guard + 1))
          case "$rest" in *%[sbq]*) ;; *) break ;; esac
          pre1="${rest%%%[sbq]*}"
          rest="${rest#*%[sbq]}"
          arg=""; [ "$pn" -ge 1 ] && arg="${pa[$((1 + ai % pn))]}"
          ai=$((ai + 1))
          acc+="$pre1$arg"
        done
        payload_add "$(unmask "$acc$rest")"
        for x in "${pa[@]:1}"; do payload_add "$(unmask "$x")"; done
      fi ;;
    *)
      if ! is_data_command "$lbase"; then
        [ "$sx" -eq 1 ] && STDIN_SHELL=1
        scan_runner_tokens "$depth" "${t[@]:$i}"
      fi ;;
  esac
  return 0
}

scan_subst() { # token depth — re-scan every $(...) / `...` inside the token
  local tok="$1" depth="$2" rest kind len inner
  while :; do
    case "$tok" in
      *'$('*) rest="${tok#*'$('}"; rest='$('"$rest"; kind='$' ;;
      *'`'*) rest="${tok#*\`}"; rest='`'"$rest"; kind='`' ;;
      *) return 0 ;;
    esac
    len="$(_subst_len "$kind" "$rest")"
    if [ "$len" -eq 0 ]; then inner="${rest:1}"; tok=""
    else
      if [ "$kind" = '`' ]; then inner="${rest:1:$((len - 2))}"; else inner="${rest:2:$((len - 3))}"; fi
      tok="${rest:$len}"
    fi
    scan_script "$inner" $((depth + 1))
    [ "$len" -eq 0 ] && return 0
  done
}

# strip_heredocs drops heredoc bodies as prose, but the shell expands $(...) and
# backticks in a body whose delimiter is unquoted: rescan those substitutions.
# Quoted-delimiter bodies stay literal and unscanned; bodies feeding a shell are
# kept by strip_heredocs and scanned as script text.
# A heredoc body is prose (inert) unless the line hands it to something that can
# execute stdin: a shell, `source`/`eval`, a remote/container runner, an
# interpreter, or a pipeline whose downstream names one (`cat <<EOF | bash`).
# The delimiter quoting is irrelevant to that: the consumer executes the text
# either way. Words are matched anywhere on the line (conservative: a title that
# says "bash" keeps the body scanned, which only costs a scan).
HD_RUNNER_RE='(^|[[:space:];&|(/])(bash|sh|zsh|dash|ksh|ash|source|eval|ssh|su|docker|podman|kubectl|nsenter|chroot|xargs|parallel|expect|python[0-9.]*|perl|ruby|node|php)([[:space:]]|$)'
hd_feeds_runner() { # line
  local line="$1" pre post g=0
  local mre='^(.*[[:space:]])(--title|--message|--subject|--body|-m|-t|-b)[= ]+("[^"]*"|'"'"'[^'"'"']*'"'"')(.*)$'
  pre="${line%%<<*}"
  # a quoted message/title value is prose: `--title "fix bash eval"` is not a shell
  while [ "$g" -lt 20 ] && [[ "$pre" =~ $mre ]]; do
    pre="${BASH_REMATCH[1]}${BASH_REMATCH[2]} ${BASH_REMATCH[4]}"; g=$((g + 1))
  done
  if [[ "$pre" =~ $HD_RUNNER_RE ]]; then return 0; fi
  post="${line#*<<}"
  case "$post" in
    *'|'*) post="${post#*|}"; if [[ "$post" =~ $HD_RUNNER_RE ]]; then return 0; fi ;;
  esac
  return 1
}

# Like lib strip_heredocs (drop prose bodies) but with the runner predicate above.
strip_heredocs_bpp() { # script
  local line delim="" dash=0 out="" t hd_dash hd_delim
  local re='(^|[^<])<<(-?)[[:space:]]*\\?["'"'"']?([A-Za-z_][A-Za-z0-9_]*)'
  while IFS= read -r line || [ -n "$line" ]; do
    if [ -n "$delim" ]; then
      t="$line"
      if [ "$dash" = 1 ]; then t="${t#"${t%%[!	]*}"}"; fi
      [ "$t" = "$delim" ] && delim=""
      continue
    fi
    out+="$line"$'\n'
    if [[ "$line" =~ $re ]]; then
      hd_dash="${BASH_REMATCH[2]:-}"; hd_delim="${BASH_REMATCH[3]:-}"
      if ! hd_feeds_runner "$line"; then
        delim="$hd_delim"
        if [ -n "$hd_dash" ]; then dash=1; else dash=0; fi
      fi
    fi
  done <<< "$1"
  printf '%s' "$out"
}

scan_heredoc_bodies() { # script depth
  local line delim="" dash=0 t hd_dash hd_delim hd_q body="" collect=0
  local re='(^|[^<])<<(-?)[[:space:]]*(\\?["'"'"']?)([A-Za-z_][A-Za-z0-9_]*)'
  while IFS= read -r line || [ -n "$line" ]; do
    if [ -n "$delim" ]; then
      t="$line"
      if [ "$dash" = 1 ]; then t="${t#"${t%%[!	]*}"}"; fi
      if [ "$t" = "$delim" ]; then
        delim=""
        if [ "$collect" -eq 1 ] && [ -n "$body" ]; then scan_subst "$body" "$2"; fi
        body=""; collect=0
      elif [ "$collect" -eq 1 ]; then
        body+="$line"$'\n'
      fi
      continue
    fi
    if [[ "$line" =~ $re ]]; then
      hd_dash="${BASH_REMATCH[2]:-}"; hd_q="${BASH_REMATCH[3]:-}"; hd_delim="${BASH_REMATCH[4]:-}"
      if ! hd_feeds_runner "$line"; then
        delim="$hd_delim"
        if [ -n "$hd_dash" ]; then dash=1; else dash=0; fi
        if [ -z "$hd_q" ]; then collect=1; else collect=0; fi
        body=""
      fi
    fi
  done <<< "$1"
  [ "$collect" -eq 1 ] && [ -n "$body" ] && scan_subst "$body" "$2"
  return 0
}

scan_script() { # script depth
  local script="$1" depth="$2" seg stripped lx
  local -a segs=()
  if [ "$depth" -gt "$MAX_DEPTH" ]; then
    if could_be_push "$script"; then
      block "nested shell construct too deep" "substitution / eval nesting exceeds the recursion bound and the remaining text could be a git push (failing closed)" "$script"
    fi
    return 0
  fi
  local saved_payload="$PAYLOAD" saved_stdin="$STDIN_SHELL" saved_px="$PAYLOAD_X" saved_pr="$PAYLOAD_R"
  # a nested script sees the caller's literal assignments; its own do not leak back
  local -a saved_ln=(${LT_N[@]+"${LT_N[@]}"}) saved_lv=(${LT_V[@]+"${LT_V[@]}"})
  PAYLOAD=""; PAYLOAD_X=""; PAYLOAD_R=""; STDIN_SHELL=0
  case "$script" in *'<<'*) scan_heredoc_bodies "$script" "$depth" ;; esac
  stripped="$(strip_heredocs_bpp "$script")" || stripped=""
  if [ -z "$stripped" ] && [ -n "$script" ]; then
    if could_be_push "$script"; then
      block "heredoc stripping failed on a command that could be a push" "failing closed" "$script"
    fi
  fi
  script="$(mask_sq "$stripped")"
  lex "$script"
  IFS="$RS" read -r -d '' -a segs <<< "$LEX_OUT" || true
  if [ "${#segs[@]}" -gt "$MAX_SEGMENTS" ]; then
    block "command has too many segments to analyse" "${#segs[@]} segments exceed the bound of $MAX_SEGMENTS and the command names git (failing closed)" "${script:0:200}"
  fi
  for seg in ${segs[@]+"${segs[@]}"}; do
    [ -n "$seg" ] || continue
    if [ "$SECONDS" -ge "$DEADLINE" ]; then
      block "analysis time budget exceeded" "the command could not be analysed within ${ANALYSIS_BUDGET_S}s (failing closed)" "${script:0:200}"
    fi
    split_tokens "$seg"
    scan_segment "$depth" ${TOKS[@]+"${TOKS[@]}"}
  done
  if [ "$STDIN_SHELL" -eq 1 ] && [ -n "$PAYLOAD" ]; then
    local pv_x="$PAYLOAD_X" pv_r="$PAYLOAD_R" pv
    seg="$PAYLOAD"
    PAYLOAD="$saved_payload"; PAYLOAD_X="$saved_px"; PAYLOAD_R="$saved_pr"; STDIN_SHELL="$saved_stdin"
    # the lenient per-piece text first, then what the producers really print
    # (decoded echo, then bash's plain echo when that differs)
    local -a variants=("$seg" "$pv_x")
    [ "$pv_r" != "$pv_x" ] && variants+=("$pv_r")
    for pv in "${variants[@]}"; do
      [ -n "$pv" ] || continue
      if [ "${#pv}" -ge 20000 ]; then
        lx="$(printf '%s' "$pv" | tr -d "\\\\\"'")"
        case "$lx" in
          *[pP][uU][sS][hH]*)
            case "$lx" in
              *[gG][iI][tT]*) block "oversized text piped into a shell names git push" "${#pv} bytes of literal text feed a shell reading stdin and mention git and push; too large to analyse (failing closed)" "${script:0:200}" ;;
            esac ;;
        esac
      else
        scan_script "$pv" $((depth + 1))
      fi
    done
    PAYLOAD="$saved_payload"; PAYLOAD_X="$saved_px"; PAYLOAD_R="$saved_pr"; STDIN_SHELL="$saved_stdin"
    LT_N=(${saved_ln[@]+"${saved_ln[@]}"}); LT_V=(${saved_lv[@]+"${saved_lv[@]}"})
    return 0
  fi
  # a stdin-reading shell inside a nested script (`ssh h "bash -s"`) reads the
  # caller's stdin, so the flag propagates up; the payload does not
  PAYLOAD="$saved_payload"; PAYLOAD_X="$saved_px"; PAYLOAD_R="$saved_pr"; STDIN_SHELL=$((saved_stdin | STDIN_SHELL))
  LT_N=(${saved_ln[@]+"${saved_ln[@]}"}); LT_V=(${saved_lv[@]+"${saved_lv[@]}"})
  return 0
}

# --- layer 1: the pre-#808 detection, kept as an independent floor ------------
# The detection that shipped before #808, carried over unchanged in what it
# blocks (it is deliberately broad: any `git ... push` word sequence anywhere in
# a segment, commit/PR message payloads stripped first). The lexer / resolver
# below (layer 2) can only add blocks on top of it; a command is allowed only
# when both layers allow it. Only the per-segment trimming is done in pure bash
# instead of a sed fork per segment, which does not change the result.
legacy_strip_message_payload() {
  local s="$1" sq out pat prev_len flag_pair m p
  sq=$'\047'
  local value_any="(\"[^\"]*\"|${sq}[^${sq}]*${sq}|[^[:space:]]*)"
  local value_quoted="(\"[^\"]*\"|${sq}[^${sq}]*${sq})"
  out="$s"
  for flag_pair in '-m|--message' '-F|--file'; do
    pat="(^|[[:space:]])(${flag_pair})(=${value_any}|[[:space:]]+${value_any}|${value_quoted})"
    while [[ "$out" =~ $pat ]]; do
      prev_len=${#out}
      # #859: a long literal pattern in ${var/pat/repl} is quadratic in bash 3.2;
      # prefix-and-slice gives the same result in linear time.
      m="${BASH_REMATCH[0]}"
      p="${out%%"$m"*}"
      out="$p ${out:$((${#p} + ${#m}))}"
      if [ "${#out}" -ge "$prev_len" ]; then
        break
      fi
    done
  done
  printf '%s' "$out"
}

legacy_is_protected_name() {
  local name="$1" b
  for b in main master develop staging; do
    [ "$name" = "$b" ] && return 0
  done
  return 1
}

legacy_layer1() { # command
  case "$1" in
    *git*push*) ;;
    *) return 0 ;;
  esac
  local scan_str seg raw raw_tokens push_idx i args hard_force plus_refspec bulk_refspec
  local tok body protected_name ref dst
  local -a push_segments=() tokens=() positionals=()
  scan_str="$(legacy_strip_message_payload "$1")"
  while IFS= read -r seg; do
    seg="${seg#"${seg%%[![:space:]]*}"}"
    seg="${seg%"${seg##*[![:space:]]}"}"
    [ -z "$seg" ] && continue
    case "$seg" in
      *git*push*) push_segments+=("$seg") ;;
    esac
  done < <(printf '%s\n' "$scan_str" | tr ';&|' '\n\n\n')
  [ "${#push_segments[@]}" -eq 0 ] && return 0

  for seg in "${push_segments[@]}"; do
    read -ra raw_tokens <<< "$seg"
    tokens=()
    for raw in ${raw_tokens[@]+"${raw_tokens[@]}"}; do
      raw="${raw//\"/}"
      raw="${raw//\'/}"
      raw="${raw#\\}"
      tokens+=("$raw")
    done
    [ "${#tokens[@]}" -eq 0 ] && continue

    push_idx=-1
    for i in "${!tokens[@]}"; do
      if [ "${tokens[$i]}" = "push" ]; then
        push_idx="$i"
        break
      fi
    done
    [ "$push_idx" -lt 0 ] && continue

    args=()
    if [ "$((push_idx + 1))" -lt "${#tokens[@]}" ]; then
      args=("${tokens[@]:$((push_idx + 1))}")
    fi

    hard_force=0; plus_refspec=0; bulk_refspec=0
    positionals=()

    for tok in ${args[@]+"${args[@]}"}; do
      case "$tok" in
        --force-with-lease*|--force-if-includes*) : ;;
        --force|--force=*) hard_force=1 ;;
        --all|--mirror) bulk_refspec=1 ;;
        +*) plus_refspec=1; positionals+=("$tok") ;;
        --*) : ;;
        -*)
          body="${tok#-}"
          if [[ "$body" =~ ^[a-zA-Z]+$ ]] && [[ "$body" == *f* ]]; then
            hard_force=1
          fi
          ;;
        *) positionals+=("$tok") ;;
      esac
    done

    protected_name=""
    if [ "${#positionals[@]}" -ge 2 ]; then
      for ref in "${positionals[@]:1}"; do
        dst="$ref"
        dst="${dst#+}"
        case "$dst" in
          *:*) dst="${dst#*:}" ;;
        esac
        dst="${dst#refs/heads/}"
        if legacy_is_protected_name "$dst"; then
          protected_name="$dst"
          break
        fi
      done
    fi

    if [ -n "$protected_name" ]; then
      block "push targets protected branch '$protected_name'" "segment resolved destination ref to '$protected_name'" "$seg"
    fi
    if [ "$bulk_refspec" -eq 1 ]; then
      block "bulk push (--all/--mirror)" "bulk push updates every remote ref, including protected branches, without naming one (--mirror additionally deletes remote refs absent locally)" "$seg"
    fi
    if [ "$hard_force" -eq 1 ] || [ "$plus_refspec" -eq 1 ]; then
      block "hard force push" "segment carries a hard --force/-f flag or a '+' hard-force refspec (--force-with-lease is the only sanctioned force form)" "$seg"
    fi
  done
  return 0
}

legacy_layer1 "$ORIG_COMMAND_STR"
scan_script "$command_str" 0
exit 0

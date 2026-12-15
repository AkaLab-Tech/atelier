#!/usr/bin/env bash
#
# Shared harness for the #899 safe-commit matcher-gap tests
# (hooks/tests/safe-commit-matcher-gaps-{a,b,c,d}.test.sh). Sourced, never run on
# its own, and deliberately not named *.test.sh so run-all.sh does not
# discover it.
#
# The throwaway-tree / package-manager-shim harness is the one from
# safe-commit-matcher.test.sh (#504/#508). On top of it, every case runs TWO
# hooks on the same payload: the current hooks/safe-commit.sh and the pinned
# baseline in hooks/tests/fixtures/safe-commit-baseline/ (main at 9505606, the
# hook as it was before #899; a frozen file, never a git ref at test time).
#
# Outcomes, as classified by gc_classify:
#   none         exit 0, no marker, no log entry (the hook did not trigger)
#   unres        exit 2 "could not determine the target tree", no marker
#   gated:<t>    exit 2 from the red step, marker in tree <t> (p, q or cwd)
#
# gc_case <expect> <mode> <label> <command>
#   expect  the outcome the CURRENT hook must produce (exact).
#   mode    keep: never-weaker against the baseline. When the baseline gated
#                 tree T, the current hook must gate T or refuse (unres); it
#                 must never skip and never gate a different tree. When the
#                 baseline refused, the current hook must not skip. When the
#                 baseline skipped, only `expect` applies (a skipped commit is
#                 the bug being fixed).
#           fix:  a row the baseline got wrong (wrong tree or skipped); only
#                 `expect` is asserted, plus a record of the baseline outcome
#                 in the PASS line.
#   The command may contain @P@ and @Q@, replaced with the p and q tree paths.
#
# Every case therefore asserts (i) the expected outcome and (ii) the
# never-weaker property from the #899 plan. bash-3.2 compatible.

# The single-quoted command fixtures deliberately carry literal $VAR text.
# shellcheck disable=SC2016
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
GC_NEW_ROOT="$REPO_ROOT"
GC_BASE_ROOT="$REPO_ROOT/hooks/tests/fixtures/safe-commit-baseline"

if [ ! -f "$GC_BASE_ROOT/hooks/safe-commit.sh" ]; then
  echo "FATAL: pinned baseline missing: $GC_BASE_ROOT/hooks/safe-commit.sh" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
cases=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

SHIM_BIN="$TMP/bin"
mkdir -p "$SHIM_BIN"
for pm in pnpm npm yarn bun; do
  cat > "$SHIM_BIN/$pm" <<'SHIM'
#!/usr/bin/env bash
if [ "$1" = "run" ]; then
  script="$(jq -r --arg s "$2" '.scripts[$s] // empty' package.json 2>/dev/null)"
  [ -z "$script" ] && { echo "no script: $2" >&2; exit 1; }
  exec sh -c "$script"
fi
exit 0
SHIM
  chmod +x "$SHIM_BIN/$pm"
done
export PATH="$SHIM_BIN:$PATH"

# A repo whose typecheck drops ./marker and fails, with one staged non-docs
# file so the docs-only short-circuit does not apply.
make_tree() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email t@t.t
  git -C "$dir" config user.name t
  cat > "$dir/package.json" <<'PKG'
{ "name": "fixture", "version": "0.0.0", "scripts": { "typecheck": "touch ./marker; exit 1" } }
PKG
  : > "$dir/pnpm-lock.yaml"
  printf 'console.log(1)\n' > "$dir/feature.js"
  git -C "$dir" add -A
}

P="$TMP/p"; Q="$TMP/q"; CWD="$TMP/cwd"
make_tree "$P"; make_tree "$Q"; make_tree "$CWD"
LOGS="$TMP/logs"
NL=$'\n'

# gc_classify <plugin-root> <command> -> sets GC_RESULT
GC_RESULT=""
gc_classify() {
  local root="$1" cmd="$2" payload out rc marked=""
  rm -f "$P/marker" "$Q/marker" "$CWD/marker"
  rm -rf "$LOGS"
  cmd="${cmd//@P@/$P}"
  cmd="${cmd//@Q@/$Q}"
  payload="$(jq -cn --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}')"
  out="$(
    cd "$CWD" || exit 99
    env CLAUDE_PLUGIN_ROOT="$root" CLAUDE_PROJECT_DIR="$LOGS" \
      bash "$root/hooks/safe-commit.sh" <<<"$payload" 2>&1 >/dev/null
  )"
  rc=$?
  [ -f "$P/marker" ] && marked="$marked p"
  [ -f "$Q/marker" ] && marked="$marked q"
  [ -f "$CWD/marker" ] && marked="$marked cwd"
  marked="${marked# }"
  if [ "$rc" = 0 ] && [ -z "$marked" ] && [ ! -s "$LOGS/.task-log/hook-decisions.jsonl" ]; then
    GC_RESULT="none"
  elif [ "$rc" = 2 ] && [ -z "$marked" ] \
       && printf '%s' "$out" | grep -q 'could not determine the target tree; pass the literal absolute path' \
       && grep -q 'target-unresolved' "$LOGS/.task-log/hook-decisions.jsonl" 2>/dev/null; then
    GC_RESULT="unres"
  elif [ "$rc" = 2 ] && [ -n "$marked" ] \
       && ! printf '%s' "$out" | grep -q 'could not determine'; then
    GC_RESULT="gated:${marked// /+}"
  else
    GC_RESULT="other(rc=$rc,marker=[$marked])"
  fi
}

gc_case() {
  local expect="$1" mode="$2" label="$3" cmd="$4" new base problem=""
  cases=$((cases + 1))
  gc_classify "$GC_NEW_ROOT" "$cmd"; new="$GC_RESULT"
  gc_classify "$GC_BASE_ROOT" "$cmd"; base="$GC_RESULT"
  if [ "$new" != "$expect" ]; then
    problem="expected $expect, got $new"
  elif [ "$mode" = keep ]; then
    case "$base" in
      none) ;;
      unres)
        [ "$new" = none ] && problem="never-weaker: baseline refused, now skipped" ;;
      gated:*)
        if [ "$new" != unres ] && [ "$new" != "$base" ]; then
          problem="never-weaker: baseline $base, now $new"
        fi ;;
    esac
  elif [ "$mode" != fix ]; then
    problem="bad mode '$mode' in the test file"
  fi
  if [ -z "$problem" ]; then
    pass "$label [new=$new base=$base]"
  else
    fail "$label — $problem (base=$base)"
  fi
}

# gc_combo <expect-before> <expect-after> <mode> <label> <form>
# Runs the form with a direct
# `git -c k=v commit` before it and after it (the #508 amendment's rule: an
# uncertain part adds checks and never replaces what is already detected).
# The direct commit alone gates cwd. Pass the outcomes the current hook must
# produce for the two combined commands.
gc_combo() {
  local eb="$1" ea="$2" mode="$3" label="$4" form="$5" sep="; "
  # A multi-line form (heredoc) is joined with a newline: `EOF; cmd` would
  # not close the heredoc.
  case "$form" in *"$NL"*) sep="$NL" ;; esac
  gc_case "$eb" "$mode" "$label — direct commit BEFORE" "git -c k=v commit -m a$sep$form"
  gc_case "$ea" "$mode" "$label — direct commit AFTER" "$form$sep"'git -c k=v commit -m a'
}

gc_finish() {
  local what="$1"
  echo
  if [ "$fails" -eq 0 ]; then
    echo "All $what checks passed ($cases cases)."
    exit 0
  else
    echo "$fails $what check(s) FAILED ($cases cases)."
    exit 1
  fi
}

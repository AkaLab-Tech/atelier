#!/usr/bin/env bash
#
# Drift guard for #895 — the managed runtime copy must carry every hooks/lib
# library the runtime helpers load, plus every library those libraries source.
#
# Runs install.sh's _runtime_copy_payload against the real repo tree, derives
# the needed library set from scripts/*, and asserts each landed in the copy.
#
# Run:  hooks/tests/install-runtime-hooks-lib.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

echo "runtime copy carries every hooks/lib library helpers load (#895)"

RT="$TMP/rt"
(
  # shellcheck disable=SC1091
  source "$REPO_ROOT/install.sh"
  _runtime_copy_payload "$REPO_ROOT" "$RT"
) >/dev/null 2>&1 || fail "_runtime_copy_payload failed against the repo tree"

# needed_libs — libraries named by scripts/*: literal hooks/lib/<n>.sh paths,
# load_lib <n>.sh arguments, and load_lib's default size-waiver-record.sh.
needed_libs() {
  {
    grep -rhoE --exclude='.env*' 'hooks/lib/[A-Za-z0-9._-]+\.sh' "$REPO_ROOT/scripts" | sed 's#.*/##'
    grep -rhoE --exclude='.env*' 'load_lib +"?[A-Za-z0-9._-]+\.sh' "$REPO_ROOT/scripts" | sed -E 's/load_lib +"?//'
    if grep -rqE --exclude='.env*' '^load_lib\(\)' "$REPO_ROOT/scripts"; then
      echo size-waiver-record.sh
    fi
  } | sort -u
}

# check_payload <runtime-dir> — prints each missing library; returns 1 if any.
check_payload() {
  local rt="$1" rc=0 lib dep src
  while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    if [ ! -f "$rt/hooks/lib/$lib" ]; then
      echo "missing: $lib (loaded by a helper)"; rc=1
    fi
  done < <(needed_libs)
  for src in "$rt"/hooks/lib/*.sh; do
    [ -f "$src" ] || continue
    while IFS= read -r dep; do
      [ -n "$dep" ] || continue
      if [ ! -f "$rt/hooks/lib/$dep" ]; then
        echo "missing: $dep (sourced by $(basename "$src"))"; rc=1
      fi
    done < <(grep -oE 'source "\$\(dirname "\$\{BASH_SOURCE\[0\]\}"\)/[A-Za-z0-9._-]+\.sh"' "$src" | sed -E 's#.*/([^/"]+\.sh)"#\1#')
  done
  return "$rc"
}

needed="$(needed_libs)"
[ -n "$needed" ] \
  && pass "helper library set is non-empty ($(printf '%s\n' "$needed" | wc -l | tr -d ' ') libraries)" \
  || fail "no helper-loaded libraries found under scripts/ (extraction broken)"

grep -qx -- 'protected-paths-record.sh' <<<"$needed" \
  && pass "set includes protected-paths-record.sh" \
  || fail "set misses protected-paths-record.sh"

if out="$(check_payload "$RT")"; then
  pass "every helper-loaded library and its sourced siblings are in the runtime copy"
else
  fail "runtime copy incomplete: $out"
fi

bash -c 'set -e; source "$1"' _ "$RT/hooks/lib/protected-paths-record.sh" >/dev/null 2>&1 \
  && pass "protected-paths-record.sh sources cleanly from the runtime copy" \
  || fail "protected-paths-record.sh failed to source from the runtime copy"

# Negative self-check: the guard must fail when a library is absent.
NEG="$TMP/neg"
cp -R "$RT" "$NEG"
rm -f "$NEG/hooks/lib/protected-paths-record.sh"
if neg_out="$(check_payload "$NEG")"; then
  fail "negative case: check passed with protected-paths-record.sh deleted"
else
  grep -q -- 'protected-paths-record.sh' <<<"$neg_out" \
    && pass "negative case: missing protected-paths-record.sh is reported" \
    || fail "negative case: failure did not name the missing library"
fi

NEG2="$TMP/neg2"
cp -R "$RT" "$NEG2"
rm -f "$NEG2/hooks/lib/consent.sh"
if check_payload "$NEG2" >/dev/null; then
  fail "negative case: check passed with consent.sh (transitive) deleted"
else
  pass "negative case: missing transitive consent.sh is reported"
fi

if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "FAILED: $fails"; exit 1

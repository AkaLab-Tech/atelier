#!/usr/bin/env bash
#
# Test for #832: atelier-project-item resolves an Issue item by `#N` on a board
# owned by another account. The board owner (BoardUser) differs from the repo
# owner (AcmeOrg), so `repository.issue{projectItems}` comes back empty; the item
# has no Atelier ID and no `#N` title anchor, so only the cache's issueNumber
# fallback can find it. Hermetic: the REAL atelier-project-cache runs over a local
# fixture ($ATELIER_PROJECT_CACHE_FIXTURE), and a `gh` shim on PATH answers the
# issue query (empty projectItems) and the node(id:) read. No network.
#
# Run:  hooks/tests/project-item-cross-owner.test.sh
# Exit: 0 = all pass, 1 = at least one failure.

# shellcheck disable=SC2015,SC2016 # pass/fail chains and literal GraphQL fragments are intentional
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PI="$REPO_ROOT/scripts/atelier-project-item"
PC="$REPO_ROOT/scripts/atelier-project-cache"

fails=0
pass() { printf '  PASS: %s\n' "$1"; }
fail() { printf '  FAIL: %s\n' "$1"; fails=$((fails + 1)); }

command -v jq >/dev/null 2>&1 || { printf '  SKIP: jq not available\n'; exit 0; }

T="$(mktemp -d)"; T="$(cd "$T" && pwd -P)"
trap 'rm -r -f "$T"' EXIT
SHIM_DIR="$T/shim"; SHIM_BIN="$T/shimbin"; mkdir -p "$SHIM_DIR" "$SHIM_BIN"
export SHIM_DIR
export ATELIER_CONFIG_DIR="$T/config"
export ATELIER_PROJECT_ITEM_REPO="AcmeOrg/acme"
export ATELIER_PROJECT_CACHE_BIN="$PC"
unset ATELIER_PROJECT_ITEM_FIELDS_TTL

cat > "$SHIM_BIN/gh" <<'SHIM'
#!/usr/bin/env bash
printf '%s|' "$@" >> "$SHIM_DIR/calls.log"; printf '\n' >> "$SHIM_DIR/calls.log"
if [ "${1:-}" = api ] && [ "${2:-}" = rate_limit ]; then exit 1; fi
if [ "${1:-}" = project ] && [ "${2:-}" = item-edit ]; then exit 0; fi
if [ "${1:-}" = api ] && [ "${2:-}" = graphql ]; then
  q=""
  for a in "$@"; do case "$a" in query=*) q="$a" ;; esac; done
  case "$q" in
    *'repository(owner'*) k=issue ;;
    *'node(id: $itemId'*) k=node ;;
    *) k=fields ;;
  esac
  [ -f "$SHIM_DIR/resp-$k.http" ] || { echo "shim: no canned response for $k" >&2; exit 1; }
  cat "$SHIM_DIR/resp-$k.http"; exit 0
fi
echo "shim: unexpected gh call: $*" >&2; exit 1
SHIM
chmod +x "$SHIM_BIN/gh"
export PATH="$SHIM_BIN:$PATH"

http200() { { printf 'HTTP/2.0 200 OK\r\ncontent-type: application/json\r\n\r\n%s' "$2"; } > "$1"; }
cnt() { local f="$1" n; shift; n="$(grep -cF -- "$1" "$f" 2>/dev/null)"; printf '%s' "${n:-0}"; }
has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
LOG="$SHIM_DIR/calls.log"

P="$T/proj"; mkdir -p "$P"
cat > "$P/.roadmap.json" <<'JSON'
{ "backend": "github-project", "offlineMirror": false,
  "githubProject": { "owner": "BoardUser", "projectNumber": 7,
    "stateMap": { "roadmap": ["Todo"], "inProgress": ["In Progress"], "history": ["Done"] } } }
JSON
FIX="$T/fixture.json"
cat > "$FIX" <<'JSON'
{ "items": [
  { "id": "PVTI_x", "atelier ID": "", "title": "Plain issue with no anchor", "status": "Todo",
    "content": { "id": "I_x", "type": "Issue", "number": 33, "title": "Plain issue with no anchor", "body": "b" } }
] }
JSON
http200 "$SHIM_DIR/resp-issue.http" '{"data":{"repository":{"issue":{"projectItems":{"nodes":[]}}}}}'
http200 "$SHIM_DIR/resp-node.http" '{"data":{"node":{"id":"PVTI_x","content":{"__typename":"Issue","number":33},"st":{"name":"Todo"},"rd":null,"pr":{"name":"P1"},"es":null}}}'
http200 "$SHIM_DIR/resp-fields.http" '{"data":{"node":null,"repositoryOwner":{"projectV2":{"id":"PVT_1","fields":{"nodes":[{},
 {"id":"F_st","name":"Status","options":[{"id":"O_todo","name":"Todo"},{"id":"O_ip","name":"In Progress"},{"id":"O_done","name":"Done"}]},
 {"id":"F_rd","name":"Ready","options":[{"id":"O_ready","name":"ready"}]}]}}}}}'

ATELIER_PROJECT_CACHE_FIXTURE="$FIX" bash "$PC" refresh "$P" >/dev/null 2>&1
IDX="$ATELIER_CONFIG_DIR/cache/project-BoardUser-7/index.json"
jq -e '.items[0].id == "" and .items[0].issueNumber == 33' "$IDX" >/dev/null 2>&1 \
  && pass "setup: the cached row is id-less with issueNumber 33" || fail "setup index: $(cat "$IDX" 2>/dev/null)"

echo "-- get --"
rm -f "$LOG"
out="$(bash "$PI" get 33 "$P" 2>&1)"; rc=$?
{ [ "$rc" -eq 0 ] && [ "$(printf '%s' "$out" | jq -r '[.itemId,.contentType,.issueNumber,.status] | join(",")')" = "PVTI_x,Issue,33,Todo" ]; } \
  && pass "get 33 resolves the item by issue number" || fail "get rc=$rc: $out"
{ [ "$(cnt "$LOG" 'itemId=PVTI_x|')" = 1 ] && [ "$(cnt "$LOG" 'node(id: $itemId')" = 1 ]; } \
  && pass "get reads the cached itemId with exactly one node(id:) call" || fail "get calls: $(cat "$LOG")"
{ [ "$(cnt "$LOG" 'repository(owner')" = 0 ] && [ "$(cnt "$LOG" 'item-list')" = 0 ] && [ "$(wc -l < "$LOG" | tr -d ' ')" = 1 ]; } \
  && pass "get makes 1 gh call in total: no issue query, no board sweep" || fail "get extra calls: $(cat "$LOG")"

echo "-- set-ready --"
rm -f "$LOG"
out="$(bash "$PI" set-ready 33 true "$P" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && pass "set-ready 33 true exits 0" || fail "set-ready rc=$rc: $out"
has "$out" "was not patched" && fail "set-ready warned the cache row was not patched: $out" || pass "set-ready: no 'cache row was not patched' warning"
[ "$(cnt "$LOG" 'project|item-edit|--id|PVTI_x|--project-id|PVT_1|--field-id|F_rd|--single-select-option-id|O_ready|')" = 1 ] \
  && pass "set-ready edits Ready on the cached itemId" || fail "set-ready edit args: $(cat "$LOG")"
{ [ "$(cnt "$LOG" 'repository(owner')" = 0 ] && [ "$(cnt "$LOG" 'item-list')" = 0 ]; } \
  && pass "set-ready: no issue query, no board sweep" || fail "set-ready sweep: $(cat "$LOG")"
jq -e '.items[0].ready == "ready" and .items[0].id == ""' "$IDX" >/dev/null 2>&1 \
  && pass "set-ready: the cache row was patched (ready=ready)" || fail "row after set-ready: $(jq -c '.items[0]' "$IDX")"

echo "-- set-status --"
rm -f "$LOG"
out="$(bash "$PI" set-status 33 inProgress --from roadmap "$P" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && pass "set-status 33 inProgress --from roadmap exits 0" || fail "set-status rc=$rc: $out"
has "$out" "was not patched" && fail "set-status warned the cache row was not patched: $out" || pass "set-status: no 'cache row was not patched' warning"
[ "$(cnt "$LOG" 'project|item-edit|--id|PVTI_x|--project-id|PVT_1|--field-id|F_st|--single-select-option-id|O_ip|')" = 1 ] \
  && pass "set-status edits Status to In Progress on the cached itemId" || fail "set-status edit args: $(cat "$LOG")"
{ [ "$(cnt "$LOG" 'node(id: $itemId')" = 1 ] && [ "$(cnt "$LOG" 'repository(owner')" = 0 ] && [ "$(cnt "$LOG" 'item-list')" = 0 ]; } \
  && pass "set-status: one node(id:) read for the --from check, no issue query, no sweep" || fail "set-status calls: $(cat "$LOG")"
jq -e '.items[0].status == "In Progress"' "$IDX" >/dev/null 2>&1 \
  && pass "set-status: the cache row was patched (status=In Progress)" || fail "row after set-status: $(jq -c '.items[0]' "$IDX")"

echo "-- an id with no cached row still fails closed --"
rm -f "$LOG"
out="$(bash "$PI" get 34 "$P" 2>&1)"; rc=$?
{ [ "$rc" -eq 1 ] && has "$out" "atelier-project-cache refresh"; } && pass "get 34 (not in the cache, not on the repo's projects) exits 1 with the refresh hint" || fail "get 34 rc=$rc: $out"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; exit 0; else echo "$fails FAILED"; exit 1; fi

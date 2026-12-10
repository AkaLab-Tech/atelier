#!/usr/bin/env bash
#
# atelier — protected-paths approval record (#883 part a). Sourced by
# hooks/protected-paths-capture.sh. Same shape as size-waiver-record.sh but with its
# own marker, labels, record dir (state/consent/protected-paths-approvals/), key
# (state/consent/protected-paths-approval.key, 0600) and HMAC canonical version
# prefix, so a size-waiver record never verifies as a protected-paths one and the
# reverse. The key/HMAC primitives are reused from size-waiver-record.sh.
# Fails closed (return 1) on any error.

# shellcheck source=size-waiver-record.sh
source "$(dirname "${BASH_SOURCE[0]}")/size-waiver-record.sh"

PPR_AFFIRMATIVE=("Yes, approve these protected paths" "Sí, apruebo estos archivos protegidos")

# ppr_digest <path>...: first 12 hex of the sha256 of the sorted, newline-joined list.
ppr_digest() {
  local h
  h="$(printf '%s\n' "$@" | LC_ALL=C sort | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')" || return 1
  [ "${#h}" -eq 64 ] || return 1
  printf '%s' "${h:0:12}"
}

# ppr_marker <owner/repo> <NN> <sha> <digest12> <count>
ppr_marker() { printf '[atelier protected-paths %s#%s @%s paths:%s n=%s]' "$1" "$2" "$3" "$4" "$5"; }

# shellcheck disable=SC2034
# ppr_parse_marker <text> -> sets repo pr sha digest count
ppr_parse_marker() {
  local re='\[atelier protected-paths ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+) @([0-9a-f]{40}) paths:([0-9a-f]{12}) n=([0-9]+)\]'
  [[ "${1:-}" =~ $re ]] || return 1
  repo="${BASH_REMATCH[1]}" pr="${BASH_REMATCH[2]}" sha="${BASH_REMATCH[3]}"
  digest="${BASH_REMATCH[4]}" count="${BASH_REMATCH[5]}"
}

# ppr_is_affirmative <label>: exact match (whitespace-trimmed) on the closed set.
ppr_is_affirmative() {
  local l="${1:-}" a
  l="${l#"${l%%[![:space:]]*}"}"; l="${l%"${l##*[![:space:]]}"}"
  for a in "${PPR_AFFIRMATIVE[@]}"; do [ "$l" = "$a" ] && return 0; done
  return 1
}

# ppr_question <owner/repo> <NN> <sha> [es|en] <path>... -> questions[] JSON.
# The question text lists every held path in full.
ppr_question() {
  local repo="$1" pr="$2" sha="$3" lang="$4" m yes q d list n dg
  shift 4
  n="$#"; dg="$(ppr_digest "$@")" || return 1
  m="$(ppr_marker "$repo" "$pr" "$sha" "$dg" "$n")"
  list="$(printf '%s\n' "$@" | LC_ALL=C sort | sed 's/^/- /')"
  if [ "$lang" = es ]; then
    yes="${PPR_AFFIRMATIVE[1]}"
    q="¿Aprobás los archivos protegidos de $repo#$pr ($n)?"$'\n'"$list"$'\n'"$m"
    d="Registra la aprobación para este commit exacto y esta lista."
  else
    yes="${PPR_AFFIRMATIVE[0]}"
    q="Approve the protected paths of $repo#$pr ($n)?"$'\n'"$list"$'\n'"$m"
    d="Records the approval for this exact commit and path list."
  fi
  jq -cn --arg q "$q" --arg y "$yes" --arg d "$d" \
    '[{question:$q,header:"Protected paths",multiSelect:false,options:[{label:$y,description:$d},{label:"No",description:"No approval."}]}]'
}

# ppr_record_path <owner/repo> <NN>
ppr_record_path() { local r="${1/\//__}"; printf '%s/protected-paths-approvals/%s__%s.json' "$(_consent_root)" "$r" "$2"; }

ppr_key_path() { printf '%s/protected-paths-approval.key' "$(_consent_root)"; }

# ppr_hmac <canonical>
ppr_hmac() { swr_hmac "$1" "$(ppr_key_path)"; }

# ppr_canonical <repo> <pr> <sha> <digest> <count> <question> <answer> <sid> <ts>
ppr_canonical() {
  printf 'ppr1\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s' "$@"
}

# ppr_write <repo> <pr> <sha> <digest> <count> <question> <answer> <sid> <ts>
ppr_write() {
  local p d t h; p="$(ppr_record_path "$1" "$2")"; d="${p%/*}"
  h="$(ppr_hmac "$(ppr_canonical "$@")")" || return 1
  (umask 077; mkdir -p "$d" && t="$(mktemp "$d/.tmp.XXXXXX")" \
    && jq -n --arg repo "$1" --argjson pr "$2" --arg sha "$3" --arg dg "$4" --argjson n "$5" \
      --arg q "$6" --arg a "$7" --arg sid "$8" --arg ts "$9" --arg h "$h" \
      '{v:"ppr1",repo:$repo,pr:$pr,head_sha:$sha,paths_digest:$dg,n:$n,question:$q,answer:$a,session_id:$sid,captured_at:$ts,source:"askuserquestion-posttooluse",hmac:$h}' >"$t" \
    && mv "$t" "$p") 2>/dev/null || return 1
}

# ppr_verify <record.json>: recompute the HMAC.
ppr_verify() {
  local c h
  c="$(jq -j '"ppr1\u001f"+([.repo,.pr,.head_sha,.paths_digest,.n,.question,.answer,.session_id,.captured_at]|map(tostring)|join("\u001f"))' "$1" 2>/dev/null)" || return 1
  h="$(ppr_hmac "$c")" || return 1
  [ "$h" = "$(jq -r '.hmac' "$1" 2>/dev/null)" ]
}

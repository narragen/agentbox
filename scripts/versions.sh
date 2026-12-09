#!/usr/bin/env bash
# Compare the pins in versions.env with the latest upstream releases.
#   agentbox versions           report only
#   agentbox versions --apply   rewrite outdated pins in versions.env
#   agentbox versions --json    one JSON object per pin, for scripts and CI; exits 0
#                               even when some lookups failed (they are reported as
#                               {"status":"failed"} entries, not as an exit code)
# NODE_VERSION and PYTHON_VERSION are deliberate choices and are never auto-bumped.
# Exits 1 if any lookup failed, so an offline run never reports "current".
# GitHub API lookups send $GITHUB_TOKEN as a Bearer token when it is set
# (GITHUB_TOKEN: 1000 req/h per repo vs 60 unauthenticated for a scheduled CI run).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FILE="${AGENTBOX_VERSIONS_FILE:-$ROOT/versions.env}"
APPLY=0
JSON=0
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --json) JSON=1 ;;
    *) echo "usage: agentbox update [--apply|--json]" >&2; exit 2 ;;
  esac
  shift
done
# The two modes are exclusive: --apply rewrites the file, --json only reports.
if [ "$APPLY" = 1 ] && [ "$JSON" = 1 ]; then
  echo "usage: agentbox update [--apply|--json]" >&2; exit 2
fi

for tool in curl jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "update: ERROR: '$tool' is required" >&2; exit 1; }
done

# shellcheck source=source-for.sh
. "$ROOT/scripts/source-for.sh"

# Bearer token for GitHub API calls; empty otherwise, so unset behaves as before.
GH_AUTH=()
if [ -n "${GITHUB_TOKEN:-}" ]; then GH_AUTH=(-H "Authorization: Bearer $GITHUB_TOKEN"); fi

# latest KIND NAME -> version string, or a non-zero exit on any failure. Every step
# returns explicitly: callers use this inside `if`, where `set -e` is off.
latest() {
  local v
  case "$1" in
    npm) v="$(curl -fsSL "https://registry.npmjs.org/$2/latest" | jq -er .version)" || return 1 ;;
    github) v="$(curl -fsSL ${GH_AUTH[@]+"${GH_AUTH[@]}"} "https://api.github.com/repos/$2/releases/latest" | jq -er .tag_name)" || return 1
      # oven-sh/bun tags releases "bun-v1.4.2": strip the longer "bun-v" prefix BEFORE
      # the bare "v" (order matters), or the pin would become the invalid "bun-v1.4.2".
      # A no-op for repos that tag plain "v1.2.3".
      v="${v#bun-v}"; v="${v#v}" ;;
    pypi) v="$(curl -fsSL "https://pypi.org/pypi/$2/json" | jq -er .info.version)" || return 1 ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$v" | grep -Eq '^[A-Za-z0-9._-]+$' || return 1
  printf '%s' "$v"
}

# Microsoft publishes the -noble image a little after the npm release.
playwright_image_exists() {
  curl -fsSL "https://mcr.microsoft.com/v2/playwright/tags/list" | jq -e --arg t "v$1-noble" '.tags | index($t)' >/dev/null
}

updates=""
failed=0
json=""
row() { printf '%-24s %-12s %-12s %s\n' "$@"; }
# json_row KEY PINNED LATEST STATUS SOURCE -> append one object to $json, newline-
# separated so jq can slurp them into an array below. jq builds every object (never
# hand-rolled strings); LATEST "" means no answer (manual/failed), i.e. JSON null.
json_row() {
  local obj
  obj="$(jq -n --arg key "$1" --arg pinned "$2" --arg latest "$3" --arg status "$4" --arg source "$5" \
    '{key: $key, pinned: $pinned, latest: (if $latest == "" then null else $latest end), status: $status, source: $source}')"
  json="$json$obj
"
}
if [ "$JSON" != 1 ]; then row KEY PINNED LATEST STATUS; fi
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%$'\r'}" # a CRLF versions.env (core.autocrlf=true) must not poison pins
  case "$line" in ''|'#'*) continue ;; esac
  key="${line%%=*}"
  pinned="${line#*=}"
  src="$(source_for "$key")" || exit 1
  newest="" lookup_failed=0 report_status="" json_status=""
  # shellcheck disable=SC2086  # "KIND NAME" splits into two arguments
  if [ -n "$src" ] && ! newest="$(latest $src 2>/dev/null)"; then
    lookup_failed=1
  fi
  if [ -z "$src" ]; then
    report_status="manual (bump by hand)"
    json_status="manual"
  elif [ "$lookup_failed" = 1 ]; then
    newest=""
    report_status="LOOKUP FAILED ($src)"
    json_status="failed"
    failed=1
  elif [ "$newest" = "$pinned" ]; then
    json_status="current"
  elif [ "$key" = PLAYWRIGHT_VERSION ] && ! playwright_image_exists "$newest"; then
    report_status="waiting (no v$newest-noble image yet)"
    json_status="waiting"
  else
    report_status="update available"
    json_status="update"
    updates="$updates $key=$newest"
  fi
  if [ "$JSON" = 1 ]; then
    json_row "$key" "$pinned" "$newest" "$json_status" "$src"
  else
    case "$json_status" in
      manual) shown="-" ;;
      failed) shown="?" ;;
      *) shown="$newest" ;;
    esac
    row "$key" "$pinned" "$shown" "${report_status:-current}"
  fi
done < "$FILE"

if [ "$JSON" = 1 ]; then
  # -s slurps the newline-separated objects into one array; no pins at all -> [].
  printf '%s' "$json" | jq -s '.'
  exit 0
fi

echo
if [ "$failed" = 1 ]; then
  echo "Some lookups failed (offline, or rate-limited by GitHub?). Nothing was changed." >&2
  exit 1
fi
if [ -z "$updates" ]; then
  echo "Everything is current."
  exit 0
fi
if [ "$APPLY" != 1 ]; then
  echo "Run 'agentbox versions --apply' to update versions.env."
  exit 0
fi
for kv in $updates; do
  key="${kv%%=*}"
  tmp="$(mktemp)"
  sed "s|^$key=.*|$kv|" "$FILE" > "$tmp" && cat "$tmp" > "$FILE" && rm -f "$tmp"
  echo "  $kv"
done
echo "versions.env updated. Rebuild with: agentbox build"
echo "Read the release notes of anything with a new major version before relying on it."

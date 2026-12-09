#!/usr/bin/env bash
# Tests for scripts/versions.sh (agentbox versions command), with curl stubbed (no network).
set -euo pipefail
. "$(dirname "$0")/assert.sh"
SCRIPT="$AGENTBOX_ROOT/scripts/versions.sh"
command -v jq >/dev/null || { echo "jq is required for this test"; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STUB="$TMP/stub"; mkdir -p "$STUB"
# Fake curl: STUB_MODE=fail -> exit 22 (HTTP error / offline); empty -> '{}';
# otherwise answer every registry with version STUB_VERSION, and the MCR tag list
# with STUB_TAGS.
cat > "$STUB/curl" <<'EOF2'
#!/usr/bin/env bash
url="${!#}"
[ -n "${CURL_LOG:-}" ] && printf '%s\n' "$*" >> "$CURL_LOG"
case "${STUB_MODE:-ok}" in
  fail) exit 22 ;;
  empty) echo '{}'; exit 0 ;;
esac
case "$url" in
  *registry.npmjs.org*) printf '{"version":"%s"}' "$STUB_VERSION" ;;
  *api.github.com*) case "$url" in
      *oven-sh/bun*) printf '{"tag_name":"bun-v%s"}' "$STUB_VERSION" ;;
      *) printf '{"tag_name":"v%s"}' "$STUB_VERSION" ;;
    esac ;;
  *pypi.org*) printf '{"info":{"version":"%s"}}' "$STUB_VERSION" ;;
  *mcr.microsoft.com*) printf '{"tags":[%s]}' "${STUB_TAGS:-}" ;;
  *) exit 22 ;;
esac
EOF2
chmod +x "$STUB/curl"

V="$TMP/versions.env"
reset_versions() {
  cat > "$V" <<'EOF2'
# comment
CLAUDE_CODE_VERSION=1.0.0
NODE_VERSION=24
PYTHON_VERSION=3.14
PLAYWRIGHT_VERSION=1.0.0
PLAYWRIGHT_MCP_VERSION=0.0.1
UV_VERSION=0.1.0
BUN_VERSION=1.0.0
PRE_COMMIT_VERSION=1.0.0
EOF2
}
upd() { PATH="$STUB:$PATH" AGENTBOX_VERSIONS_FILE="$V" bash "$SCRIPT" "$@" 2>&1; }
# --json stdout only: stderr stays separate so jq always sees clean JSON.
updjson() { PATH="$STUB:$PATH" AGENTBOX_VERSIONS_FILE="$V" bash "$SCRIPT" --json; }

reset_versions
rc=0; out="$(STUB_MODE=fail upd)" || rc=$?
assert_eq "offline: exits non-zero" 1 "$rc"
assert_contains "offline: says the lookup failed" "$out" "LOOKUP FAILED"
assert_absent "offline: never claims everything is current" "$out" "Everything is current"
rc=0; out="$(STUB_MODE=empty upd)" || rc=$?
assert_eq "malformed response: exits non-zero" 1 "$rc"
rc=0; STUB_MODE=fail upd --apply >/dev/null || rc=$?
assert_eq "offline --apply changes nothing" "1.0.0" "$(sed -n 's/^CLAUDE_CODE_VERSION=//p' "$V")"

out="$(STUB_VERSION=1.0.0 upd || true)"
assert_contains "manual pins are labelled" "$out" "manual (bump by hand)"

out="$(STUB_VERSION=2.0.0 STUB_TAGS='"v2.0.0-noble"' upd)"
assert_contains "newer versions are reported" "$out" "update available"
assert_contains "report-only suggests --apply" "$out" "versions --apply"
assert_eq "report-only changes nothing" "1.0.0" "$(sed -n 's/^CLAUDE_CODE_VERSION=//p' "$V")"

STUB_VERSION=2.0.0 STUB_TAGS='"v2.0.0-noble"' upd --apply >/dev/null
assert_eq "--apply bumps npm pins" "2.0.0" "$(sed -n 's/^CLAUDE_CODE_VERSION=//p' "$V")"
assert_eq "--apply bumps GitHub pins (v stripped)" "2.0.0" "$(sed -n 's/^UV_VERSION=//p' "$V")"
assert_eq "--apply bumps bun pins (bun-v tag prefix stripped)" "2.0.0" "$(sed -n 's/^BUN_VERSION=//p' "$V")"
assert_eq "--apply bumps PyPI pins" "2.0.0" "$(sed -n 's/^PRE_COMMIT_VERSION=//p' "$V")"
assert_eq "--apply bumps PLAYWRIGHT_VERSION" "2.0.0" "$(sed -n 's/^PLAYWRIGHT_VERSION=//p' "$V")"
assert_eq "PLAYWRIGHT_VERSION= doesn't clobber PLAYWRIGHT_MCP_VERSION's line" 2 "$(grep -c '^PLAYWRIGHT' "$V")"
assert_eq "--apply leaves NODE_VERSION alone" "24" "$(sed -n 's/^NODE_VERSION=//p' "$V")"
assert_eq "--apply leaves comments alone" "# comment" "$(head -1 "$V")"

reset_versions
out="$(STUB_VERSION=2.0.0 STUB_TAGS='"v1.0.0-noble"' upd --apply)"
assert_contains "Playwright waits for its image" "$out" "waiting (no v2.0.0-noble image yet)"
assert_eq "waiting Playwright pin is not applied" "1.0.0" "$(sed -n 's/^PLAYWRIGHT_VERSION=//p' "$V")"
assert_eq "other pins still applied" "2.0.0" "$(sed -n 's/^CLAUDE_CODE_VERSION=//p' "$V")"

# --- --json mode: one object per pin, for scripts and CI (deps-update workflow) ---
reset_versions
rc=0; out="$(STUB_VERSION=1.0.0 STUB_TAGS='"v1.0.0-noble"' updjson)" || rc=$?
assert_eq "json: exits 0 when everything is current" 0 "$rc"
assert_eq "json: one object per pin" "8" "$(jq 'length' <<<"$out")"
assert_absent "json: no human-readable table" "$out" "KEY PINNED"
# PLAYWRIGHT_MCP (0.0.1) and UV (0.1.0) are older than the stub's 1.0.0: they report
# "update", the other four sourced pins report "current".
assert_eq "json: current pins say current" "4" "$(jq '[.[] | select(.status == "current")] | length' <<<"$out")"
assert_eq "json: manual pins say manual" "2" "$(jq '[.[] | select(.status == "manual")] | length' <<<"$out")"
assert_eq "json: manual pins have latest null" "null" "$(jq '.[] | select(.key == "NODE_VERSION") | .latest' <<<"$out")"
assert_eq "json: manual pins have no source" "" "$(jq -r '.[] | select(.key == "NODE_VERSION") | .source' <<<"$out")"
assert_eq "json: source is the human-readable one" "npm @anthropic-ai/claude-code" \
  "$(jq -r '.[] | select(.key == "CLAUDE_CODE_VERSION") | .source' <<<"$out")"

# A CRLF file (macOS checkouts with core.autocrlf=true): keys and pins must not
# carry the trailing \r.
printf 'CLAUDE_CODE_VERSION=1.0.0\r\nNODE_VERSION=24\r\n' > "$V"
out="$(STUB_VERSION=2.0.0 updjson)"
assert_eq "json: CRLF pin is read clean" "1.0.0" "$(jq -r '.[] | select(.key == "CLAUDE_CODE_VERSION") | .pinned' <<<"$out")"
assert_eq "json: CRLF file still reports the update" "update" "$(jq -r '.[] | select(.key == "CLAUDE_CODE_VERSION") | .status' <<<"$out")"
assert_eq "json: CRLF manual pin untouched" "manual" "$(jq -r '.[] | select(.key == "NODE_VERSION") | .status' <<<"$out")"
reset_versions

rc=0; out="$(STUB_VERSION=2.0.0 STUB_TAGS='"v2.0.0-noble"' updjson)" || rc=$?
assert_eq "json: exits 0 with updates available" 0 "$rc"
assert_eq "json: update entries carry old and new" "$(printf '1.0.0\t2.0.0\tupdate')" \
  "$(jq -r '.[] | select(.key == "CLAUDE_CODE_VERSION") | [.pinned, .latest, .status] | @tsv' <<<"$out")"

reset_versions
out="$(STUB_VERSION=2.0.0 STUB_TAGS='"v1.0.0-noble"' updjson)"
assert_eq "json: waiting status for the image gate" "waiting" "$(jq -r '.[] | select(.key == "PLAYWRIGHT_VERSION") | .status' <<<"$out")"
assert_eq "json: waiting pin keeps its found version" "2.0.0" "$(jq -r '.[] | select(.key == "PLAYWRIGHT_VERSION") | .latest' <<<"$out")"

rc=0; out="$(STUB_MODE=fail updjson)" || rc=$?
assert_eq "json: lookup failures are data, not an error" 0 "$rc"
assert_eq "json: failed pins say failed with latest null" "6" "$(jq '[.[] | select(.status == "failed" and .latest == null)] | length' <<<"$out")"
assert_eq "json: manual pins unaffected by failures" "2" "$(jq '[.[] | select(.status == "manual")] | length' <<<"$out")"

CURL_LOG="$TMP/curl.log" GITHUB_TOKEN=t0ken STUB_VERSION=1.0.0 updjson >/dev/null
assert_contains "json: GitHub lookups send the token" "$(cat "$TMP/curl.log")" "Authorization: Bearer t0ken"
: > "$TMP/curl.log"
# CURL_LOG stays on: without it the stub logs nothing and the next assertion
# would grep an empty file — green even if the header were always sent.
CURL_LOG="$TMP/curl.log" STUB_VERSION=1.0.0 updjson >/dev/null
assert_absent "json: no token header when GITHUB_TOKEN is unset" "$(cat "$TMP/curl.log")" "Authorization:"

rc=0; upd --json --apply >/dev/null 2>&1 || rc=$?
assert_eq "json: --json and --apply are mutually exclusive" 2 "$rc"

printf 'MYSTERY_VERSION=1\n' >> "$V"
rc=0; updjson >/dev/null || rc=$?
assert_eq "json: unknown key still exits 1" 1 "$rc"
rc=0; out="$(STUB_VERSION=1.0.0 upd)" || rc=$?
assert_eq "unknown key: exits non-zero" 1 "$rc"
assert_contains "unknown key is named" "$out" "unknown key 'MYSTERY_VERSION'"

rc=0; upd --bogus >/dev/null || rc=$?
assert_eq "bad argument exits 2" 2 "$rc"

# The real versions.env must only hold keys the script knows.
rc=0; out="$(STUB_VERSION=0 STUB_TAGS='"v0-noble"' PATH="$STUB:$PATH" bash "$SCRIPT" 2>&1)" || rc=$?
assert_absent "every real pin has a source" "$out" "unknown key"

finish

#!/usr/bin/env bash
# Tests for scripts/deps-update.sh (the deps-update workflow's prepare/publish steps).
# prepare runs against a REAL throwaway git repo (git is never stubbed); publish stubs
# only gh, which records its arguments, while git push runs for real against a bare
# remote inside the suite's temp dir.
set -euo pipefail
. "$(dirname "$0")/assert.sh"
DU="$AGENTBOX_ROOT/scripts/deps-update.sh"
command -v jq >/dev/null 2>&1 || { echo "jq is required for this test"; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# No inherited git config: prepare must work (and set a commit identity) on its own.
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
touch "$GIT_CONFIG_GLOBAL"
export GH_LOG="$TMP/gh.log"

# Stub gh: one line of argv per call in $GH_LOG, and just enough of the real CLI's
# behavior for the calls publish makes. Knobs (env): STUB_PR_OPEN=1 -> PR #12 is
# open; STUB_CLOSED_PRS -> JSON array the --state closed query returns (the veto
# check); STUB_DEFAULT_BRANCH -> the default branch `gh repo view` reports.
STUB="$TMP/stub"; mkdir -p "$STUB"
cat > "$STUB/gh" <<'EOF2'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
expr=""; state=""; prev=""
for a in "$@"; do
  [ "$prev" = "--jq" ] && expr="$a"
  [ "$prev" = "--state" ] && state="$a"
  prev="$a"
done
case "$1 $2" in
  "repo view")
    [ "${STUB_REPO_VIEW_FAIL:-0}" = 1 ] && { echo "gh: repo view failed" >&2; exit 1; }
    printf '{"defaultBranchRef":"%s"}\n' "$STUB_DEFAULT_BRANCH" | jq -r "${expr:-.}" ;;
  "pr list")
    # Filter on the --state actually asked for: the open query never sees the
    # closed PR(s) and vice versa. STUB_CLOSED_PRS is the JSON the closed query
    # returns; STUB_PR_OPEN=1 keeps an open PR #12 in the open query.
    case "$state" in
      open)   if [ "${STUB_PR_OPEN:-0}" = 1 ]; then json='[{"number":12}]'; else json='[]'; fi ;;
      closed) json="${STUB_CLOSED_PRS:-[]}" ;;
      *) json='[]' ;;
    esac
    printf '%s' "$json" | jq -r "${expr:-.}" ;;
  "pr create"|"pr edit") printf 'https://example.test/pull/12\n' ;;
  *) exit 0 ;;
esac
EOF2
chmod +x "$STUB/gh"

REPO="$TMP/repo"
fresh() {
  rm -rf "$REPO" "$TMP/remote.git" "$GH_LOG"
  git init -q --bare "$TMP/remote.git"
  git init -q -b master "$REPO"
  git -C "$REPO" remote add origin "$TMP/remote.git"
  cat > "$REPO/versions.env" <<'EOF2'
# comment
CLAUDE_CODE_VERSION=1.0.0
OPENCODE_VERSION=2.4.2
NODE_VERSION=24
EOF2
  git -C "$REPO" add versions.env
  git -C "$REPO" -c user.name=test -c user.email=t@e.st commit -q -m base
  # Publish resolves the base branch's pin from refs/remotes/origin/master first:
  # fetch it, so the tests exercise that resolution, not just the local branch.
  git -C "$REPO" push -q origin master
  git -C "$REPO" fetch -q origin
}

prep() { (cd "$REPO" && bash "$DU" prepare "$@"); }
pub() { (cd "$REPO" && PATH="$STUB:$PATH" bash "$DU" publish "$@"); }
subject() { git -C "$REPO" log -1 --format=%s "$1"; }
log() { cat "$GH_LOG" 2>/dev/null || true; }

# --- prepare: happy path ---
fresh
rc=0; new="$(prep CLAUDE_CODE_VERSION 2.0.0)" || rc=$?
assert_eq "prepare: exits 0" 0 "$rc"
assert_eq "prepare: prints the new version" "2.0.0" "$new"
assert_eq "prepare: creates and checks out the branch" "deps/CLAUDE_CODE_VERSION" "$(git -C "$REPO" branch --show-current)"
assert_line "prepare: commit message is exact" "$(subject HEAD)" "deps: bump CLAUDE_CODE_VERSION 1.0.0 -> 2.0.0"
assert_eq "prepare: exactly one commit on the branch" "1" "$(git -C "$REPO" rev-list --count master..HEAD)"
assert_eq "prepare: bumps the one key" "2.0.0" "$(sed -n 's/^CLAUDE_CODE_VERSION=//p' "$REPO/versions.env")"
assert_eq "prepare: leaves other keys alone" "2.4.2" "$(sed -n 's/^OPENCODE_VERSION=//p' "$REPO/versions.env")"
assert_eq "prepare: leaves manual keys alone" "24" "$(sed -n 's/^NODE_VERSION=//p' "$REPO/versions.env")"
assert_eq "prepare: leaves comments alone" "# comment" "$(head -1 "$REPO/versions.env")"

# --- prepare: no-ops ---
rc=0; new="$(prep CLAUDE_CODE_VERSION 2.0.0)" || rc=$?
assert_eq "prepare: re-run on the bumped branch is a no-op" 0 "$rc"
assert_eq "prepare: no-op prints nothing" "" "$new"
assert_eq "prepare: no-op adds no commit" "1" "$(git -C "$REPO" rev-list --count master..HEAD)"

fresh
rc=0; new="$(prep OPENCODE_VERSION 2.4.2)" || rc=$?
assert_eq "prepare: pin already equal is a no-op" 0 "$rc"
assert_eq "prepare: already-equal prints nothing" "" "$new"
if git -C "$REPO" rev-parse -q --verify refs/heads/deps/OPENCODE_VERSION >/dev/null; then
  fail "prepare: already-equal creates no branch"
else
  pass "prepare: already-equal creates no branch"
fi

# The open PR's branch already carries this version: skip, using only the local
# remote-tracking ref (no fetch).
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
git -C "$REPO" update-ref "refs/remotes/origin/deps/CLAUDE_CODE_VERSION" "$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" checkout -q master
rc=0; new="$(prep CLAUDE_CODE_VERSION 2.0.0)" || rc=$?
assert_eq "prepare: branch already carrying the pin is a no-op" 0 "$rc"
assert_eq "prepare: remote-carry no-op prints nothing" "" "$new"
assert_eq "prepare: remote-carry no-op stays on the base branch" "master" "$(git -C "$REPO" branch --show-current)"

# --- prepare: bad input ---
fresh
rc=0; new="$(prep NOT_A_KEY 1.0.0)" || rc=$?
assert_eq "prepare: unknown key exits non-zero" 1 "$rc"
assert_eq "prepare: unknown key prints nothing" "" "$new"
rc=0; new="$(prep NODE_VERSION 26)" || rc=$?
assert_eq "prepare: manual pin exits non-zero" 1 "$rc"
rc=0; new="$(prep CLAUDE_CODE_VERSION '1.0.0; rm -rf /')" || rc=$?
assert_eq "prepare: version with shell metacharacters exits non-zero" 1 "$rc"
assert_eq "prepare: rejected run leaves versions.env alone" "1.0.0" "$(sed -n 's/^CLAUDE_CODE_VERSION=//p' "$REPO/versions.env")"
rc=0; prep CLAUDE_CODE_VERSION >/dev/null 2>&1 || rc=$?
assert_eq "prepare: missing argument exits 2" 2 "$rc"

# --- prepare: CRLF versions.env (core.autocrlf=true checkouts) ---
fresh
printf '# comment\r\nCLAUDE_CODE_VERSION=1.0.0\r\nOPENCODE_VERSION=2.4.2\r\nNODE_VERSION=24\r\n' > "$REPO/versions.env"
git -C "$REPO" add versions.env
git -C "$REPO" -c user.name=test -c user.email=t@e.st commit -q -m crlf-base
new="$(prep OPENCODE_VERSION 2.5.0)"
assert_eq "prepare: CRLF file bumps cleanly" "2.5.0" "$new"
assert_line "prepare: CRLF commit message has no \\r" "$(subject HEAD)" "deps: bump OPENCODE_VERSION 2.4.2 -> 2.5.0"
assert_eq "prepare: CRLF bump is one clean line" "2.5.0" \
  "$(git -C "$REPO" show HEAD:versions.env | sed -n 's/^OPENCODE_VERSION=//p')"
assert_eq "prepare: CRLF neighbours keep their CRLF (only the bumped line is rewritten)" $'1.0.0\r' \
  "$(git -C "$REPO" show HEAD:versions.env | sed -n 's/^CLAUDE_CODE_VERSION=//p')"

# --- publish: force-push + create ---
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
rc=0; GITHUB_SERVER_URL=https://github.test GITHUB_REPOSITORY=org/agentbox GITHUB_RUN_ID=999 \
  STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 >/dev/null || rc=$?
assert_eq "publish: exits 0" 0 "$rc"
assert_contains "publish: creates the PR" "$(log)" "pr create"
assert_absent "publish: no duplicate when none was open" "$(log)" "pr edit"
assert_contains "publish: base is the default branch" "$(log)" "pr create --base master --head deps/CLAUDE_CODE_VERSION"
assert_contains "publish: title is the bump" "$(log)" "deps: bump CLAUDE_CODE_VERSION 1.0.0 -> 2.0.0"
assert_contains "publish: body names old and new" "$(log)" "Bumps CLAUDE_CODE_VERSION in versions.env: \`1.0.0\` -> \`2.0.0\`"
assert_contains "publish: body carries the source" "$(log)" "Source: npm @anthropic-ai/claude-code"
assert_contains "publish: body links the workflow run" "$(log)" "https://github.test/org/agentbox/actions/runs/999"
assert_contains "publish: major bump is flagged in the title" "$(log)" "pr create --base master --head deps/CLAUDE_CODE_VERSION --title MAJOR: "
assert_contains "publish: major bump cautions about release notes" "$(log)" "read the release notes"
assert_eq "publish: pushed the branch" "$(git -C "$REPO" rev-parse HEAD)" \
  "$(git -C "$REPO" ls-remote --heads origin refs/heads/deps/CLAUDE_CODE_VERSION | cut -f1)"

# --- publish: no run link when not on GitHub ---
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
# GitHub's runners export GITHUB_SERVER_URL/GITHUB_REPOSITORY/GITHUB_RUN_ID in
# every step, so the test must not rely on them being absent: clear them here
# (this suite passes both inside and outside CI with the explicit unset).
( unset GITHUB_SERVER_URL GITHUB_REPOSITORY GITHUB_RUN_ID
  STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 >/dev/null )
assert_absent "publish: omits the run link outside GitHub" "$(log)" "actions/runs"

# --- publish: minor bump, no MAJOR flag ---
fresh
prep CLAUDE_CODE_VERSION 1.0.1 >/dev/null
STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 1.0.1 >/dev/null
assert_absent "publish: minor bump gets no MAJOR prefix" "$(log)" "MAJOR:"
assert_absent "publish: minor bump has no caution line" "$(log)" "read the release notes"

# --- publish: update an open PR in place ---
# Also the REOPEN path: a closed PR the owner reopened is open again, so publish
# finds it here and updates it in place rather than creating a duplicate.
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
STUB_PR_OPEN=1 STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 >/dev/null
assert_contains "publish: edits the open PR" "$(log)" "pr edit 12"
assert_absent "publish: open PR means no second PR" "$(log)" "pr create"
assert_contains "publish: edit carries the new title" "$(log)" "deps: bump CLAUDE_CODE_VERSION 1.0.0 -> 2.0.0"

# --- publish: a closed PR vetoes re-proposing that exact bump (owner, 2026-12-09) ---
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 >/dev/null # the PR the owner then closes
# Make the remote disagree with the local branch (branch gone), so "did not push"
# is actually observable: a push would recreate it.
git -C "$REPO" push -q origin --delete deps/CLAUDE_CODE_VERSION
: > "$GH_LOG"
rc=0; out="$(STUB_CLOSED_PRS='[{"number":7,"title":"deps: bump CLAUDE_CODE_VERSION 1.0.0 -> 2.0.0"}]' \
  STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 2>&1)" || rc=$?
assert_eq "publish: vetoed bump still exits 0" 0 "$rc"
assert_contains "publish: veto names the closed PR" "$out" "vetoed: closed PR #7 already proposed CLAUDE_CODE_VERSION 1.0.0 -> 2.0.0"
assert_eq "publish: vetoed bump does not push" "" \
  "$(git -C "$REPO" ls-remote --heads origin refs/heads/deps/CLAUDE_CODE_VERSION | cut -f1)"
assert_contains "publish: closed PRs are checked before pushing" "$(log)" "--state closed"
assert_absent "publish: vetoed bump opens no PR" "$(log)" "pr create"
assert_absent "publish: vetoed bump edits no PR" "$(log)" "pr edit"

# A closed PR for a DIFFERENT bump (older -> new mismatch) is not a veto: the new
# version still gets its own PR.
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
rc=0; out="$(STUB_CLOSED_PRS='[{"number":7,"title":"deps: bump CLAUDE_CODE_VERSION 1.0.0 -> 1.5.0"}]' \
  STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 2>&1)" || rc=$?
assert_eq "publish: different closed title is not a veto" 0 "$rc"
assert_absent "publish: no veto note for a different bump" "$out" "vetoed:"
assert_contains "publish: non-vetoed bump still pushes and opens" "$(log)" "pr create"

# Insurance: the veto also matches when only the MAJOR prefix differs (hand-edited
# titles) — here the proposal is minor, the closed PR carries the prefix.
fresh
prep CLAUDE_CODE_VERSION 1.0.5 >/dev/null
rc=0; out="$(STUB_CLOSED_PRS='[{"number":9,"title":"MAJOR: deps: bump CLAUDE_CODE_VERSION 1.0.0 -> 1.0.5"}]' \
  STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 1.0.5 2>&1)" || rc=$?
assert_eq "publish: veto matches across the MAJOR prefix" 0 "$rc"
assert_contains "publish: prefix-mismatch veto still fires" "$out" "vetoed: closed PR #9 already proposed CLAUDE_CODE_VERSION 1.0.0 -> 1.0.5"

# --- publish: the second push is a force (the rebuilt branch replaces the old tip) ---
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 >/dev/null
first_tip="$(git -C "$REPO" rev-parse deps/CLAUDE_CODE_VERSION)"
git -C "$REPO" checkout -q master
prep CLAUDE_CODE_VERSION 3.0.0 >/dev/null # rebuilds deps/ as a sibling commit
rc=0; STUB_PR_OPEN=1 STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 3.0.0 >/dev/null || rc=$?
assert_eq "publish: rebuilt branch overwrites the old tip (force)" 0 "$rc"
assert_eq "publish: remote tip follows the rebuild" "$(git -C "$REPO" rev-parse deps/CLAUDE_CODE_VERSION)" \
  "$(git -C "$REPO" ls-remote --heads origin refs/heads/deps/CLAUDE_CODE_VERSION | cut -f1)"
if [ "$first_tip" != "$(git -C "$REPO" rev-parse deps/CLAUDE_CODE_VERSION)" ]; then
  pass "publish: the rebuild really was a different commit"
else
  fail "publish: the rebuild really was a different commit"
fi

# --- publish: detached HEAD with no local default branch (a CI dispatch shape) ---
# A workspace where the default branch exists ONLY as refs/remotes/origin/master:
# publish must resolve the base pin from there, not depend on a local branch.
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
git -C "$REPO" checkout -q --detach
git -C "$REPO" branch -q -D master
rc=0; STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 >/dev/null 2>&1 || rc=$?
assert_eq "publish: detached HEAD with only the remote-tracking default works" 0 "$rc"
assert_contains "publish: detached HEAD still opens the PR" "$(log)" "pr create --base master"

# --- publish: fail-loud paths ---
fresh
prep CLAUDE_CODE_VERSION 2.0.0 >/dev/null
# No gh on PATH at all (full /bin+/usr/bin symlink copies minus gh, like
# test-docker-stub.sh's docker-less farm — CI has a real gh to exclude).
NOGHBIN="$TMP/nogh-bin"; mkdir -p "$NOGHBIN"
ln -sfn /bin/* "$NOGHBIN"/; ln -sfn /usr/bin/* "$NOGHBIN"/; rm -f "$NOGHBIN/gh"
rc=0; out="$(cd "$REPO" && PATH="$NOGHBIN" bash "$DU" publish CLAUDE_CODE_VERSION 2.0.0 2>&1)" || rc=$?
assert_eq "publish: gh absent exits non-zero" 1 "$rc"
assert_contains "publish: gh absence is explained" "$out" "gh not found"
# gh present but the default-branch lookup fails.
rc=0; out="$(STUB_REPO_VIEW_FAIL=1 STUB_DEFAULT_BRANCH=master pub CLAUDE_CODE_VERSION 2.0.0 2>&1)" || rc=$?
assert_eq "publish: failed gh repo view exits non-zero" 1 "$rc"
assert_contains "publish: failed default-branch lookup is explained" "$out" "cannot determine the default branch"

# --- publish: bad input and environment ---
fresh
rc=0; pub MYSTERY_VERSION 1.0.0 >/dev/null 2>&1 || rc=$?
assert_eq "publish: unknown key exits non-zero" 1 "$rc"
fresh
rc=0; pub CLAUDE_CODE_VERSION 2.0.0 >/dev/null 2>&1 || rc=$?
assert_eq "publish: no prepared branch (nothing to push) exits non-zero" 1 "$rc"
rc=0; pub ONLYKEY >/dev/null 2>&1 || rc=$?
assert_eq "publish: missing argument exits 2" 2 "$rc"

finish

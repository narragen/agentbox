#!/usr/bin/env bash
# One-key dependency bumps for the deps-update workflow (see docs/decisions.md):
#   deps-update.sh prepare <KEY> <NEW_VERSION>   make branch deps/<KEY> with the bump
#   deps-update.sh publish <KEY> <NEW_VERSION>   force-push the branch and open/update its PR
# prepare runs from the repo whose base branch is checked out; it prints NEW_VERSION on
# stdout and prints NOTHING and exits 0 when there is nothing to do, so the workflow can
# skip verification and publishing for a no-op. publish talks only to git and gh.
set -euo pipefail

# Operates on the checked-out repo (the workflow's checkout), not the checkout this
# script happens to live in — the test suite runs it against a throwaway git repo.
REPO="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "agentbox deps-update: ERROR: not inside a git repository" >&2
  exit 1
}
FILE="$REPO/versions.env"

die() { printf 'agentbox deps-update: ERROR: %s\n' "$*" >&2; exit 1; }
note() { printf 'agentbox deps-update: %s\n' "$*" >&2; }

usage() {
  cat <<'EOF'
usage: deps-update.sh prepare <KEY> <NEW_VERSION>
       deps-update.sh publish <KEY> <NEW_VERSION>
EOF
}

# shellcheck source=source-for.sh
. "$(dirname "$0")/source-for.sh"

# validate_pin KEY NEW_VERSION -> dies unless KEY is a bumpable pin and NEW_VERSION
# looks like a version (the same sanity check versions.sh applies to lookups, which
# also keeps NEW_VERSION safe to embed in a sed replacement).
validate_pin() {
  local src
  # 2>/dev/null: source_for's message is for versions.sh users ("agentbox versions");
  # here it would double up with ours.
  src="$(source_for "$1" 2>/dev/null)" || die "unknown key '$1'; add it to source_for (scripts/source-for.sh)"
  [ -n "$src" ] || die "'$1' is a manual pin; bump it by hand (docs/decisions.md)"
  printf '%s' "$2" | grep -Eq '^[A-Za-z0-9._-]+$' || die "'$2' does not look like a version"
}

# pin_of KEY [GIT_TREE] -> the value versions.env holds in that tree (default: HEAD).
# tr: a CRLF versions.env (core.autocrlf=true) must not put a \r in the value.
pin_of() {
  # Belt and suspenders: validate_pin guarantees [A-Za-z0-9_], and the sed below
  # needs it (a regex metacharacter in a future key would silently break the match).
  case "$1" in *[!A-Za-z0-9_]*) return 1 ;; esac
  git -C "$REPO" show "${2:-HEAD}:versions.env" 2>/dev/null | tr -d '\r' | sed -n "s/^$1=//p"
}

prepare() {
  local key="$1" new="$2" branch old
  validate_pin "$key" "$new"
  branch="deps/$key"

  old="$(pin_of "$key")" || die "cannot read versions.env from HEAD"
  [ -n "$old" ] || die "no $key= line in versions.env"
  # The pin is already what we'd bump it to: a no-op, not an empty commit.
  if [ "$old" = "$new" ]; then return 0; fi

  # The open PR's branch may already propose this exact pin (yesterday's run bumped
  # the same version; only the run link in the PR body would differ). Reading the
  # remote-TRACKING ref needs no network; when it was never fetched — as in the
  # workflow, which checks out only the base branch — we just rebuild, which is
  # safe: the rebuilt branch converges to the same single-commit PR.
  if [ "$(pin_of "$key" "refs/remotes/origin/$branch")" = "$new" ]; then return 0; fi

  # CI checkouts have no git identity; the bump commit still needs one.
  if [ -z "$(git -C "$REPO" config user.name 2>/dev/null || true)" ]; then
    git -C "$REPO" config user.name "agentbox-deps bot"
    git -C "$REPO" config user.email "agentbox-deps@users.noreply.github.com"
  fi

  git -C "$REPO" checkout -q -B "$branch"
  local tmp
  tmp="$(mktemp)"
  # Same rewrite as versions.sh --apply: one line, anchored at ^, and NEW_VERSION is
  # restricted to [A-Za-z0-9._-] by validate_pin, so no sed metacharacters.
  sed "s|^$key=.*|$key=$new|" "$FILE" > "$tmp" && cat "$tmp" > "$FILE" && rm -f "$tmp"
  git -C "$REPO" commit -q -m "deps: bump $key $old -> $new" -- versions.env
  note "prepared $branch ($old -> $new)"
  printf '%s\n' "$new"
}

publish() {
  local key="$1" new="$2" branch default old title bare_title body run_url existing vetoed
  validate_pin "$key" "$new"
  command -v gh >/dev/null 2>&1 || die "gh not found (required to open the PR)"
  branch="deps/$key"

  default="$(gh repo view --json defaultBranchRef --jq .defaultBranchRef)" \
    || die "cannot determine the default branch (gh repo view failed)"
  # A CI workspace can hold the default branch only as a remote-tracking ref
  # (detached HEAD, e.g. a dispatch from a feature branch): try that first, the
  # local branch second — never depend on checkout having made a local $default.
  if ! old="$(pin_of "$key" "refs/remotes/origin/$default")" || [ -z "$old" ]; then
    old="$(pin_of "$key" "$default")" || die "cannot read versions.env from $default"
  fi
  [ -n "$old" ] || die "no $key= line in versions.env on $default"

  bare_title="deps: bump $key $old -> $new"
  title="$bare_title"
  body="Bumps $key in versions.env: \`$old\` -> \`$new\`.

Source: $(source_for "$key")"
  if [ -n "${GITHUB_RUN_ID:-}" ] && [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
    body="$body
Verification: $run_url"
  fi
  if [ "${old%%.*}" != "${new%%.*}" ]; then
    title="MAJOR: $title"
    body="$body
Major version bump: read the release notes before relying on it."
  fi

  # Closing the auto-PR is the owner's veto of that exact bump (owner decision,
  # 2026-12-09): re-proposing the same old -> new every day would ignore it. A
  # different bump produces a different title and still gets its own PR. If the
  # title format ever changes, closed PRs stop matching and get re-proposed once
  # — accepted. Both title forms are compared: the MAJOR prefix is derived from
  # old/new, so a hand-edited title still vetoes.
  vetoed=""
  closed_rows="$(gh pr list --head "$branch" --state closed --json number,title --jq '.[] | "\(.number)\t\(.title)"')"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    t="${row#*$'\t'}"
    case "$t" in "$bare_title"|"MAJOR: $bare_title") vetoed="${row%%$'\t'*}" ;; esac
  done <<< "$closed_rows"
  if [ -n "$vetoed" ]; then
    note "vetoed: closed PR #$vetoed already proposed $key $old -> $new"
    return 0
  fi

  # Force-push first: an open PR follows the branch, so the update happens before
  # anything is said about it.
  git -C "$REPO" push --force origin "$branch"

  existing="$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty')"
  if [ -n "$existing" ]; then
    # In place, not a duplicate: the branch was force-pushed above, the PR follows.
    # A manually REOPENED closed PR lands here too: it is open again and gets
    # updated in place.
    gh pr edit "$existing" --title "$title" --body "$body"
  else
    gh pr create --base "$default" --head "$branch" --title "$title" --body "$body"
  fi
}

case "${1:-}" in
  prepare) [ $# -eq 3 ] || { usage >&2; exit 2; }; shift; prepare "$@" ;;
  publish) [ $# -eq 3 ] || { usage >&2; exit 2; }; shift; publish "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac

# Dependency update automation — decisions & plan

Date: 2026-12-09 · Status: implemented, pending audit & merge

## Context

`versions.env` pins the agent CLIs (opencode, codex, claude-code) and toolchain
versions baked into the image. `agentbox versions [--apply]`
(`scripts/versions.sh`) already checks those pins against npm/GitHub/PyPI and
rewrites the file. The gap is automation and trust:

- Bumping is manual and forgettable (git history: "updated opencode version",
  "fixed uv version", PR #6 — humans noticing and bumping by hand).
- A bump should only reach `master` as a commit/PR once it is **known to work**
  (image builds, integration tests pass), not merely because upstream released it.

## Settled decisions (interview, 2026-12-09)

1. **Where:** a scheduled GitHub Actions workflow in this repo
   (`.github/workflows/deps-update.yml`), plus `workflow_dispatch` for on-demand
   runs. Works with the laptop closed; GitHub infra already runs the image build
   and integration tests.
2. **Known-good bar:** the existing CI gates — shellcheck + host tests + image
   build + integration tests (which already launch codex/claude/opencode inside
   the built image). Verification happens **before** a PR is opened. CI cannot
   catch behavioral regressions (the opencode v2 config change is the in-repo
   example); human review still can.
3. **Granularity:** one PR per dependency.
4. **Merge policy:** PRs stay open for human merge. "Sends up a PR" means a
   proposal, nothing more. No auto-merge.
5. **Scope:** every auto-checkable pin in `versions.env` (whatever `source_for`
   knows). `NODE_VERSION`/`PYTHON_VERSION` stay manual by design.
6. **Local CLI:** `agentbox versions [--apply]` stays as-is; all automation
   lives in CI. One system to maintain.

## Manager defaults (flag any of these to change them)

- **Schedule:** daily at 06:00 UTC + manual dispatch.
- **Failure semantics:**
  - Lookup failure (offline, rate-limited) → skip that dep with a warning;
    transient, not a signal about the dependency. Next run retries.
  - Verification failure (upstream released something that breaks us) → no PR;
    the job fails, and GitHub's default failure notification emails watchers.
    Daily retries until upstream fixes it or a human intervenes.
  - This implements the user's rule literally: only versions *known to work*
    get a PR.
- **Branch/PR naming:** branch `deps/<KEY>` (e.g. `deps/OPENCODE_VERSION`).
  At most one open PR per key at a time. When a newer upstream version appears
  while the PR is still open, the branch is rebuilt on top of `master` with the
  new bump, re-verified, and force-pushed — the PR updates in place instead of
  stacking duplicates.
- **Closing a PR is a veto (owner decision, 2026-12-09):** when the owner closes
  an auto-opened dependency PR, that exact bump (same old -> new) is never
  re-proposed: `publish` checks the head branch's closed PR titles before
  pushing and skips with a note. A NEW upstream version still gets its own PR —
  closing vetoes the version, not the dependency. Manually REOPENING a closed
  PR works: publish then finds it open and updates it in place.
- **PR title:** `deps: bump <KEY> <old> -> <new>`; prefixed `MAJOR:` when the
  major component changes, so risky bumps stand out in the PR list.
- **PR body:** pinned vs. latest, the source (`source_for` already prints e.g.
  "npm @openai/codex"), a link to the verification workflow run, and a
  read-the-release-notes caution for major bumps.
- **Auth:** the default `GITHUB_TOKEN` with `contents: write` +
  `pull-requests: write`. No PAT to manage. `GITHUB_TOKEN` pushes never trigger
  workflows by themselves; since June 2026 a PR created or updated by it does
  create `pull_request` runs, but in an approval-required state — a write-access
  user can approve them for a second CI opinion. The design does not depend on
  this: verification happens inside the updater workflow and its link goes in
  the PR body. (A fine-grained PAT in repo secrets would make PR CI fully
  automatic; deliberately not started.)
- **Cost:** each verified bump costs one full image build + integration run
  (~15 min). The repo is public, so Actions minutes are free. Deps are fanned
  out as a matrix (one cell per outdated dep, parallel).
- **Concurrency:** `concurrency: group: deps-update` with
  `cancel-in-progress: false` so a scheduled run and a manual dispatch can't
  race on the same branches.

## Considered and rejected

- **Dependabot:** doesn't understand `versions.env` (no matching ecosystem),
  and it opens the PR *before* verification — the exact inversion of the
  "known to work" requirement.
- **Local cron / OpenCode automation:** needs an always-on machine and local gh
  credentials; the CI infra already exists and is the repo's home.
- **Auto-merge on green:** CI green is not proof of working (behavioral
  regressions pass every check we have).
- **`agentbox versions --pr` / `--verify` local flags:** duplicate what CI does
  and fork maintenance across two systems.

## Implementation plan

1. **`scripts/versions.sh` — machine-readable output.**
   Add a `--json` mode emitting one object per pin, with `status` one of
   `current`, `update`, `waiting` (the playwright image gate), `failed`
   (lookup error, reported as data — the run still exits 0) or `manual` (the
   NODE/PYTHON pins) — built from the existing `source_for`/`latest` functions,
   no duplicated lookup logic. Also: send `$GITHUB_TOKEN` for GitHub API lookups
   when set (GITHUB_TOKEN: 1000 req/h per repo vs 60 unauthenticated) so
   scheduled runs stay off the rate limit. Extend `tests/test-versions.sh`
   (curl-stub harness exists). Human-facing report and `--apply` behavior
   unchanged.

2. **`scripts/deps-update.sh` — small, testable subcommands** (the workflow
   stays thin glue; all logic lives in testable scripts):
   - `prepare <KEY> <NEW_VERSION>`: create/reset `deps/<KEY>` from the current HEAD
     (the caller — workflow or test — checks out the base branch first), apply the
     single-key bump (same sed pattern as `--apply`), commit as
     `deps: bump <KEY> <old> -> <new>`. Prints the new version on stdout.
     No-ops (exit 0, no output) when the pin is already current, or when the
     `origin/deps/<KEY>` remote-tracking ref (read locally, no fetch) already
     carries this version; when that ref was never fetched, prepare just rebuilds
     — safe, because the rebuilt branch converges to the same single-commit PR.
   - `publish <KEY> <NEW_VERSION>`: force-push the branch and
     `gh pr create`/`gh pr edit` (title and body) with the contract above. The
     default branch comes from `gh repo view`; the base pin is read from
     `refs/remotes/origin/<default>` first, the local branch second — a CI
     workspace can hold the default branch only as a remote-tracking ref
     (detached HEAD). The workflow-run link in the body comes from
     `GITHUB_SERVER_URL`/`GITHUB_REPOSITORY`/`GITHUB_RUN_ID` (omitted when
     unset). Only git and gh are called. Both scripts tolerate a CRLF
     versions.env (core.autocrlf=true): pins are read and bumped without the
     trailing \r, and only the bumped line's line ending changes.
   - The pin → source mapping moved to `scripts/source-for.sh`, sourced by both
     versions.sh (lookups) and deps-update.sh (key validation, PR body) — one
     place, no duplication.
   - New `tests/test-deps-update.sh`: a REAL throwaway git repo (never stubbed)
     with a bare remote for the pushes; only `gh` is stubbed.

3. **`.github/workflows/deps-update.yml`:**
   - job `check`: run `versions.sh --json`, build the matrix of outdated deps
     (skip `manual`/`waiting`/`lookup failed`).
   - job `bump` (matrix, one cell per dep): `prepare` → verify (shellcheck,
     host tests, `bin/agentbox build`, `tests/integration.sh` — the exact
     commands from `test.yml`) → `publish` only when prepare made a change and
     verify passed. Each cell appends its outcome row to the run summary.
   - job `report`: renders the verdict; fail the run if any verification failed
     (so watchers get the default notification). A cancelled run is reported as
     cancelled, not failed. The per-cell rows from `bump` form the outcome table.
   - triggers: `cron: 0 6 * * *` + `workflow_dispatch`;
     `permissions: contents: write, pull-requests: write`.

4. **Docs:** document the workflow and its local-test commands in `AGENTS.md`.

## Operational gotchas (verified against GitHub docs, 2026-12-09)

- **Repo setting required:** on personal-account repos, *Settings → Actions →
  General → "Allow GitHub Actions to create and approve pull requests"* is
  disabled by default. If it is off, `gh pr create` 403s and every bump cell
  fails at publish. Enable it before relying on the schedule.
- **60-day auto-disable:** in PUBLIC repos, GitHub silently disables scheduled
  workflows after 60 days without repository activity. If updates stop arriving,
  check the Actions tab for a disabled schedule. Whether the workflow's own bot
  pushes count as activity is undocumented.
- **Cron delays:** scheduled runs can start late under load and are only ever
  evaluated on the default branch. `workflow_dispatch` is the reliable manual
  path.
- **Branch protection:** force-pushes to protected branches are blocked for the
  default token. `deps/*` branches must stay unprotected (they are by default).

## Noticed in passing (out of scope, fix optional)

- `test.yml` triggers `push: branches: [main]`, but this repo's default branch
  is `master` — that trigger never fires. Only `pull_request` runs fire today.
# Agent Development Workflow

## Before Pushing

Always run these locally before pushing to a PR:

```bash
# 1. Run all host tests
bash tests/run-all.sh

# 2. Run shellcheck (install if needed: brew install shellcheck / sudo apt install shellcheck)
shellcheck -x -s bash -S warning \
  bin/agentbox lib/common.sh install.sh scripts/update.sh scripts/versions.sh \
  scripts/deps-update.sh scripts/source-for.sh \
  image/entrypoint.sh image/agentbox-deps image/zshrc image/guard-git-worktree.sh \
  image/deps.d/*.sh image/Dockerfile tests/*.sh
```

All CI jobs must pass before requesting review. The CI mirrors the local commands above:
- `shellcheck + host tests (Linux)` — shellcheck + `bash tests/run-all.sh`
- `host tests (macOS bash 3.2)` — `/bin/bash tests/run-all.sh`
- `build image + integration test` — `bin/agentbox build` + `bash tests/integration.sh` (requires Docker)

## Test Structure

- `tests/assert.sh` — assertion helpers (source before use)
- `tests/run-all.sh` — runs all `test-*.sh` suites
- Each `test-*.sh` file tests one area: cli, config, deps, deps-update, docker-stub, guard, install, update-cli, versions

## Dependency Updates

`.github/workflows/deps-update.yml` runs daily at 06:00 UTC (also on demand:
`gh workflow run deps-update.yml`). For every pin that
`scripts/versions.sh --json` reports as `update`, it bumps that one key on a
`deps/<KEY>` branch, runs the full CI bar (shellcheck, host tests, image build,
integration tests), and opens — or updates in place — a PR only if verification
passed. One PR per dependency; humans merge. See docs/decisions.md for the design.

Local test commands for the new pieces:

```bash
bash tests/test-deps-update.sh          # scripts/deps-update.sh (real git repo, stub gh)
scripts/versions.sh --json | jq .      # what the workflow's check job sees
```

Set `GITHUB_TOKEN` in the environment to have `versions.sh` send it on GitHub API
lookups (GITHUB_TOKEN: 1000 req/h per repo vs 60 unauthenticated).

## Common Pitfalls

- GitHub's runners export `GITHUB_SERVER_URL`, `GITHUB_REPOSITORY`, `GITHUB_RUN_ID`
  (and more) in every step. Tests that assert env-dependent output is ABSENT must
  unset those vars explicitly — an assertion that only passes outside CI is broken
  (see the run-link test in `test-deps-update.sh`).

- Changing a Dockerfile `ARG` that appears in `versions.env` requires updating the test in `test-config.sh` that validates the correspondence.
- The `(=|$)` alternation in sed does not work correctly in all sed versions; use `(=.*)?` instead.
- macOS uses bash 3.2 — avoid bash 5+ features in scripts.

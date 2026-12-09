# source_for KEY -> where its latest version comes from; empty for manual pins.
# Sourced (never executed) by scripts/versions.sh and scripts/deps-update.sh, so the
# pin -> source mapping lives in exactly one place. Exits non-zero for unknown keys.
# shellcheck shell=bash
source_for() {
  case "$1" in
    CLAUDE_CODE_VERSION) echo "npm @anthropic-ai/claude-code" ;;
    CODEX_VERSION) echo "npm @openai/codex" ;;
    OPENCODE_VERSION) echo "npm @opencode/cli" ;;
    PNPM_VERSION) echo "npm pnpm" ;;
    PLAYWRIGHT_MCP_VERSION) echo "npm @playwright/mcp" ;;
    PLAYWRIGHT_VERSION) echo "npm playwright" ;;
    UV_VERSION) echo "github astral-sh/uv" ;;
    BUN_VERSION) echo "github oven-sh/bun" ;;
    GIT_DELTA_VERSION) echo "github dandavison/delta" ;;
    PRE_COMMIT_VERSION) echo "pypi pre-commit" ;;
    NODE_VERSION|PYTHON_VERSION) echo "" ;;
    *) echo "update: ERROR: $FILE has an unknown key '$1'; add it to source_for (scripts/source-for.sh)" >&2; return 1 ;;
  esac
}

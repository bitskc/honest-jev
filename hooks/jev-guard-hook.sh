#!/usr/bin/env bash
# Claude Code hook (PreToolUse: the local guard rules -> allow / ask / deny; PostToolUse and PostToolUseFailure: records that an asked command ran). Fails open.
# Needs: python3 (stdlib only) and node or bun for the local rules. JEV_MCP_TOKEN / JEV_MCP_URL only matter with JEV_GUARD_MODEL=on. See jev_guard_hook.py for all options.
# Use an ABSOLUTE path to this file in settings.json (hooks do not expand ~).
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! command -v python3 >/dev/null 2>&1; then
  [ "${JEV_GUARD_DEBUG:-}" = "1" ] && echo "jev-guard: fail-open: python3 not found" >&2
  exit 0
fi
exec python3 "$here/jev_guard_hook.py"

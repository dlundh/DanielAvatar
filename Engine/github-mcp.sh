#!/bin/bash
# Starts GitHub's official MCP server in read-only mode using your existing `gh` login.
# The token is fetched from gh (macOS keychain) at launch; it is never written to a config file.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
TOKEN="$(gh auth token 2>/dev/null)"
if [ -z "$TOKEN" ]; then
  echo "github-mcp: not signed in to gh (run: gh auth login)" >&2
  exit 1
fi
export GITHUB_PERSONAL_ACCESS_TOKEN="$TOKEN"
exec github-mcp-server stdio --read-only --toolsets repos,issues,pull_requests,actions,code_security,users,context

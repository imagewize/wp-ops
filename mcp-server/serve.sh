#!/usr/bin/env bash
# serve.sh - HTTP-transport launcher for the wp-ops MCP server, the sibling of
# run.sh (stdio). `wp-ops mcp-serve` sets WP_OPS_MCP_TOKEN / MCP_HTTP_PORT /
# MCP_HTTP_HOST and runs this script; the manual form is:
#
#   MCP_TRANSPORT=http WP_OPS_MCP_TOKEN="$(openssl rand -hex 32)" MCP_HTTP_PORT=3000 ./serve.sh
#
# Same discipline as run.sh: npm install when node_modules is absent, rebuild
# when src/ is newer than dist/, build chatter on stderr so stdout carries
# only what the server itself writes, and exec so signals land on node.
# Unlike run.sh it refuses to start without WP_OPS_MCP_TOKEN — an
# unauthenticated network listener is not an acceptable default for a server
# that can SSH into staging/production (httpServer.ts enforces the same).
#
# Usage: wp-ops mcp-serve (preferred — token, port, tunnel, paste-block) or
# the env-var form above.
#
# @desc     Rebuild if stale and start the MCP server for Streamable HTTP transport
# @category mcp-server
# @platform any
# @runs     local
# @requires npm node
# (no args needed).

set -e

cd "$(dirname "${BASH_SOURCE[0]}")"

if [[ ! -d node_modules ]]; then
    npm install >&2
fi

if [[ ! -f dist/index.js ]] || [[ -n "$(find src -newer dist/index.js -print -quit 2>/dev/null)" ]]; then
    npm run build --silent >&2
fi

MCP_TRANSPORT="${MCP_TRANSPORT:-http}"
export MCP_TRANSPORT

if [[ -z "${WP_OPS_MCP_TOKEN:-}" ]]; then
    echo "serve.sh: WP_OPS_MCP_TOKEN is not set; refusing to start an unauthenticated HTTP listener." >&2
    echo "Generate one with: openssl rand -hex 32" >&2
    exit 1
fi

exec node dist/index.js

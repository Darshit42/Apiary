#!/usr/bin/env bash
# Apiary Core — heartbeat. The agent runs this after each step so the supervisor
# can distinguish alive-and-progressing from stuck. Cheap and idempotent.
#   heartbeat.sh <agent_id> [tokens_used_so_far]
# The optional token count lets the supervisor enforce the per-issue token cap
# live; if the agent never reports tokens, the progress detector still applies.
set -euo pipefail
APIARY_COMPONENT="heartbeat"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

agent_id="${1:-${APIARY_AGENT_ID:-}}"
tokens="${2:-}"
[[ -n "$agent_id" ]] || die "usage: heartbeat.sh <agent_id> [tokens]"

if [[ -n "$tokens" && "$tokens" =~ ^[0-9]+$ ]]; then
  db "UPDATE agents SET last_heartbeat=datetime('now'), tokens_since_last_pr=$tokens
      WHERE agent_id=$(sql_str "$agent_id");"
else
  db "UPDATE agents SET last_heartbeat=datetime('now') WHERE agent_id=$(sql_str "$agent_id");"
fi
mkdir -p "$APIARY_HOME/heartbeats"
: > "$APIARY_HOME/heartbeats/$agent_id"

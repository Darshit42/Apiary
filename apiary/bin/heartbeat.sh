#!/usr/bin/env bash
# Apiary Core — heartbeat. The agent runs this after each step so the supervisor
# can distinguish alive-and-progressing from stuck. Cheap and idempotent.
#   heartbeat.sh <agent_id>
set -euo pipefail
APIARY_COMPONENT="heartbeat"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

agent_id="${1:-${APIARY_AGENT_ID:-}}"
[[ -n "$agent_id" ]] || die "usage: heartbeat.sh <agent_id>"

db "UPDATE agents SET last_heartbeat=datetime('now') WHERE agent_id=$(sql_str "$agent_id");"
mkdir -p "$APIARY_HOME/heartbeats"
: > "$APIARY_HOME/heartbeats/$agent_id"

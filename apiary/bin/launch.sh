#!/usr/bin/env bash
# Apiary Core — launcher (the consumer of dispatch's assignments).
#
# Keeps the dispatch seam clean: dispatch.sh only claims/records (bookkeeping);
# this script turns a claimed assignment into a running agent. Run after dispatch
# (e.g. ExecStartPost of apiary-dispatch.service) and idempotent on its own timer.
#
# For every agent that is 'working' with a held lease + a pending attempt and no
# live session yet, start it. Launch mode is APIARY_AGENT_LAUNCH:
#   tmux     -> run agent.sh (spawns the tmux+claude session; self-idempotent)
#   systemd  -> systemctl --user start apiary-agent@<agent_id> (which runs agent.sh)

set -euo pipefail
APIARY_COMPONENT="launch"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need sqlite3

launch_one() {  # agent_id number
  local agent="$1" number="$2" session="apiary-agent-$2"
  case "${APIARY_AGENT_LAUNCH:-tmux}" in
    systemd)
      log "launching $agent via systemd (apiary-agent@$agent)"
      systemctl --user start "apiary-agent@$agent" 2>/dev/null \
        || log "WARN: systemctl start failed for apiary-agent@$agent"
      ;;
    tmux|*)
      if command -v tmux >/dev/null 2>&1 && tmux has-session -t "$session" 2>/dev/null; then
        log "$session already live; not relaunching"
        return 0
      fi
      log "launching $agent for issue #$number (tmux)"
      bash "$APIARY_BIN_DIR/agent.sh" "$agent" \
        || log "WARN: agent.sh failed for $agent"
      ;;
  esac
}

main() {
  single_instance launch
  record_cycle launch
  local rows agent id number
  rows="$(db "SELECT a.agent_id, a.current_issue
              FROM agents a
              WHERE a.state='working' AND a.current_issue IS NOT NULL
                AND EXISTS (SELECT 1 FROM leases l
                            WHERE l.issue_id=a.current_issue AND l.agent_id=a.agent_id AND l.status='held')
                AND EXISTS (SELECT 1 FROM fix_attempts f
                            WHERE f.issue_id=a.current_issue AND f.agent_id=a.agent_id AND f.outcome='pending');")"
  [[ -n "$rows" ]] || { log "no assignments awaiting launch"; return; }
  while IFS='|' read -r agent id; do
    [[ -n "$agent" ]] || continue
    number="$(db "SELECT number FROM issues WHERE id=$id;")"
    launch_one "$agent" "$number"
  done <<< "$rows"
}

main "$@"

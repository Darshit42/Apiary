#!/usr/bin/env bash
# Apiary Core — supervisor. Runs on apiary-supervisor.timer.
#
# SINGLE OWNER of all abnormal lease transitions: the only component that
# reclaims, kicks, or quarantines. Dispatch never expires a lease. complete.sh
# owns only the clean self-release. This single-owner rule is what keeps
# reclamation race-free.
#
# Per working agent it classifies health (heartbeat + real progress), runs the
# escalation ladder (nudge -> kick -> quarantine -> notify), reclaims crashed or
# stuck work WITHOUT ever producing a duplicate PR, and enforces the per-issue
# token cap as a kill.

set -euo pipefail
APIARY_COMPONENT="supervisor"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need sqlite3
need jq

# seconds since a DB timestamp (portable: SQLite does the math, not `date`).
age_secs() { db "SELECT CAST((julianday('now')-julianday($1))*86400 AS INTEGER);"; }

# commits on the issue branch ahead of base (0 if branch absent). Our progress
# signal — heartbeat mtime is liveness, commits are progress.
branch_commits() {
  local branch="$1" base="${APIARY_BASE_BRANCH:-main}"
  [[ -d "$APIARY_REPO_PATH/.git" ]] || { printf '0'; return; }
  git -C "$APIARY_REPO_PATH" show-ref --verify --quiet "refs/heads/$branch" || { printf '0'; return; }
  git -C "$APIARY_REPO_PATH" rev-list --count "$base..$branch" 2>/dev/null || printf '0'
}

kill_session() {  # number — best effort; the process may already be gone.
  local s="apiary-agent-$1"
  if command -v tmux >/dev/null 2>&1 && tmux has-session -t "$s" 2>/dev/null; then
    tmux kill-session -t "$s" 2>/dev/null || true
    log "killed tmux session $s"
  fi
}

nudge_agent() {  # number
  local s="apiary-agent-$1"
  command -v tmux >/dev/null 2>&1 || return 0
  tmux has-session -t "$s" 2>/dev/null || return 0
  tmux send-keys -t "$s" -l "Heartbeat check: you appear stuck. Re-read the work order, make the smallest next concrete change, run the tests, and emit a heartbeat. If you cannot proceed safely, stop and say why."
  tmux send-keys -t "$s" Enter   # separate Enter (the gotcha)
  log "nudged $s"
}

quarantine_issue() {  # issue_id number reason
  db "UPDATE issues SET quarantined=1, quarantine_reason=$(sql_str "$3") WHERE id=$1;"
  emit_event quarantined "" "$2" "$3"
  notify "Apiary: issue #$2 QUARANTINED (needs human): $3"
  log "issue #$2 QUARANTINED: $3"
}

# Is the agent blocked on a claude permission prompt (an unlisted command)?
# Such a prompt never resolves itself, so we never nudge/wait — we capture the
# blocked command, log it, and quarantine to needs-human. Echoes the pane
# excerpt on stdout when blocked; empty otherwise.
permission_block_excerpt() {  # number
  local pane
  pane="$(tmux capture-pane -t "apiary-agent-$1" -p 2>/dev/null || true)"
  [[ -n "$pane" ]] || { printf ''; return; }
  if grep -qE 'Do you want to (run|make|proceed)|allow all|^[[:space:]]*❯?[[:space:]]*1\. Yes' <<<"$pane"; then
    printf '%s\n' "$pane" | grep -vE '^[[:space:]]*$' | tail -n 22
  fi
}

# Quarantine an agent blocked on an unlisted command (requirement: never hang).
block_quarantine() {  # agent_id issue_id number excerpt
  local agent="$1" id="$2" number="$3" excerpt="$4"
  emit_event blocked_permission "$agent" "$number" "unlisted command (see log)"
  log "agent $agent #$number BLOCKED on permission prompt (unlisted command). Pane excerpt:"
  printf '%s\n' "$excerpt" | sed 's/^/    blocked| /' >&2
  kill_session "$number"
  sqlite3 -bail "$APIARY_DB" <<SQL
.timeout 10000
BEGIN IMMEDIATE;
UPDATE fix_attempts SET outcome='rejected'
 WHERE issue_id=$id AND agent_id=$(sql_str "$agent") AND outcome='pending';
UPDATE leases SET status='expired'
 WHERE issue_id=$id AND agent_id=$(sql_str "$agent") AND status='held';
UPDATE agents SET state='idle', current_issue=NULL, nudges=0, last_commit=0, last_progress_at=NULL
 WHERE agent_id=$(sql_str "$agent");
COMMIT;
SQL
  local reason; reason="blocked on permission prompt (needs allowlist entry): $(printf '%s' "$excerpt" | tr '\n' ' ' | tr -s ' ' | cut -c1-200)"
  quarantine_issue "$id" "$number" "$reason"
}

# Kick a doomed agent and reclaim its issue WITHOUT producing a duplicate PR.
# hit_cap=1 forces quarantine (a cap-blower will likely blow it again).
kick_and_reclaim() {  # agent_id issue_id number branch hit_cap
  local agent="$1" id="$2" number="$3" branch="$4" hit_cap="${5:-0}"
  kill_session "$number"
  emit_event kicked "$agent" "$number"

  # Died-after-PR case: if a PR already exists upstream, do NOT reclaim or
  # quarantine — recover the bookkeeping and stop. This is the authoritative
  # guard against a second PR for a crashed-just-after-create agent.
  local pr_url; pr_url="$(gh_open_pr_url "$branch")"
  if [[ -n "$pr_url" ]]; then
    sqlite3 -bail "$APIARY_DB" <<SQL
.timeout 10000
BEGIN IMMEDIATE;
UPDATE fix_attempts SET outcome='pr_opened', pr_url=$(sql_str "$pr_url")
 WHERE issue_id=$id AND agent_id=$(sql_str "$agent") AND outcome='pending';
UPDATE leases SET status='released' WHERE issue_id=$id AND agent_id=$(sql_str "$agent") AND status='held';
UPDATE agents SET state='idle', current_issue=NULL WHERE agent_id=$(sql_str "$agent");
COMMIT;
SQL
    emit_event pr_opened "$agent" "$number" "$pr_url (recovered after crash)"
    log "agent $agent had already opened PR for #$number ($pr_url); recorded pr_opened, no re-dispatch"
    return
  fi

  # How many times has this issue already been kicked (rejected attempts)?
  local prior attempts
  prior="$(db "SELECT COUNT(*) FROM fix_attempts WHERE issue_id=$id AND outcome='rejected';")"
  attempts=$(( prior + 1 ))

  # Single transaction: close the attempt, expire the lease, free the slot.
  sqlite3 -bail "$APIARY_DB" <<SQL
.timeout 10000
BEGIN IMMEDIATE;
UPDATE fix_attempts SET outcome='rejected', hit_token_cap=$hit_cap
 WHERE issue_id=$id AND agent_id=$(sql_str "$agent") AND outcome='pending';
UPDATE leases SET status='expired'
 WHERE issue_id=$id AND agent_id=$(sql_str "$agent") AND status='held';
UPDATE agents SET state='idle', current_issue=NULL, nudges=0, last_commit=0, last_progress_at=NULL
 WHERE agent_id=$(sql_str "$agent");
COMMIT;
SQL

  if [[ "$hit_cap" == "1" ]]; then
    quarantine_issue "$id" "$number" "exceeded per-issue token cap"
  elif (( attempts >= APIARY_MAX_ATTEMPTS )); then
    quarantine_issue "$id" "$number" "reached max attempts ($attempts >= $APIARY_MAX_ATTEMPTS)"
  else
    emit_event reclaimed "$agent" "$number" "attempt $attempts"
    log "issue #$number reclaimed (attempt $attempts); lease expired, claimable again (branch $branch reused on reclaim)"
  fi
}

supervise_agent() {  # agent_id
  local agent="$1" id number branch tokens hb_age commits last_commit nudges prog_age lease_expired
  id="$(db "SELECT current_issue FROM agents WHERE agent_id=$(sql_str "$agent");")"
  [[ -n "$id" && "$id" != "" ]] || { log "agent $agent has no current issue; skipping"; return; }
  number="$(db "SELECT number FROM issues WHERE id=$id;")"
  branch="${APIARY_BRANCH_PREFIX}${number}"
  tokens="$(db "SELECT tokens_since_last_pr FROM agents WHERE agent_id=$(sql_str "$agent");")"
  last_commit="$(db "SELECT last_commit FROM agents WHERE agent_id=$(sql_str "$agent");")"
  nudges="$(db "SELECT nudges FROM agents WHERE agent_id=$(sql_str "$agent");")"

  # 1) TOKEN CAP AS KILL — highest priority backstop to the progress detector.
  if (( tokens > APIARY_TOKEN_CAP_PER_ISSUE )); then
    emit_event token_cap_kill "$agent" "$number" "tokens=$tokens > cap=$APIARY_TOKEN_CAP_PER_ISSUE"
    log "agent $agent issue #$number exceeded token cap ($tokens > $APIARY_TOKEN_CAP_PER_ISSUE) — killing"
    kick_and_reclaim "$agent" "$id" "$number" "$branch" 1
    return
  fi

  # 2) PERMISSION BLOCK — agent stalled on an unlisted command. Never hang:
  # log the blocked command and quarantine to needs-human (tight allowlist by
  # design; widen it from these logs, not by guessing).
  local blocked; blocked="$(permission_block_excerpt "$number")"
  if [[ -n "$blocked" ]]; then
    block_quarantine "$agent" "$id" "$number" "$blocked"
    return
  fi

  # progress = new commits since our last snapshot.
  commits="$(branch_commits "$branch")"
  hb_age="$(age_secs "(SELECT last_heartbeat FROM agents WHERE agent_id=$(sql_str "$agent"))")"
  # initialise progress clock on first sight
  db "UPDATE agents SET last_progress_at=COALESCE(last_progress_at, last_heartbeat, datetime('now'))
      WHERE agent_id=$(sql_str "$agent");"
  prog_age="$(age_secs "(SELECT last_progress_at FROM agents WHERE agent_id=$(sql_str "$agent"))")"
  lease_expired="$(db "SELECT CASE WHEN EXISTS(SELECT 1 FROM leases WHERE issue_id=$id AND agent_id=$(sql_str "$agent") AND status='held' AND expires_at < datetime('now')) THEN 1 ELSE 0 END;")"

  local health
  if (( commits > last_commit )); then
    db "UPDATE agents SET state='working', last_commit=$commits,
        last_progress_at=datetime('now'), nudges=0 WHERE agent_id=$(sql_str "$agent");"
    health="healthy"
  elif (( hb_age > APIARY_HEARTBEAT_DEAD )); then
    health="dead"
  elif (( prog_age > APIARY_HEARTBEAT_STALL )); then
    health="stuck"
  else
    health="healthy"
  fi
  log "agent $agent #$number: health=$health hb_age=${hb_age}s prog_age=${prog_age}s commits=$commits/$last_commit tokens=$tokens nudges=$nudges"

  case "$health" in
    healthy)
      # Healthy + progressing but TTL elapsed -> extend, don't reclaim.
      if [[ "$lease_expired" == "1" ]]; then
        db "UPDATE leases SET expires_at=datetime('now','+$APIARY_LEASE_TTL seconds')
            WHERE issue_id=$id AND agent_id=$(sql_str "$agent") AND status='held';"
        emit_event lease_extended "$agent" "$number"
        log "agent $agent healthy but lease TTL elapsed -> extended (not reclaimed)"
      fi
      ;;
    stuck)
      if (( nudges < 1 )); then
        nudge_agent "$number"
        # The rung is recorded on the agent (nudges); the attempt stays 'pending'
        # so a clean completion still matches. Reset the progress clock to give
        # the nudged agent one more window.
        db "UPDATE agents SET state='stuck', nudges=nudges+1, last_progress_at=datetime('now')
            WHERE agent_id=$(sql_str "$agent");"
        emit_event nudged "$agent" "$number" "rung 1"
        log "agent $agent #$number stuck -> NUDGED (rung 1, nudges now $((nudges+1)))"
      else
        log "agent $agent #$number still stuck after nudge -> KICK"
        kick_and_reclaim "$agent" "$id" "$number" "$branch" 0
      fi
      ;;
    dead)
      log "agent $agent #$number DEAD -> KICK"
      kick_and_reclaim "$agent" "$id" "$number" "$branch" 0
      ;;
  esac
}

# Drain: force-reclaim every active agent cleanly (used by `apiary stop`). Goes
# through the same kick_and_reclaim path, so a held lease is never left orphaned
# and a just-opened PR is preserved rather than duplicated.
reclaim_all() {
  single_instance supervisor
  log "drain: reclaiming all active agents"
  local agents a id number branch
  agents="$(db "SELECT agent_id FROM agents WHERE state IN ('working','stuck') AND current_issue IS NOT NULL;")"
  for a in $agents; do
    id="$(db "SELECT current_issue FROM agents WHERE agent_id=$(sql_str "$a");")"
    number="$(db "SELECT number FROM issues WHERE id=$id;")"
    branch="${APIARY_BRANCH_PREFIX}${number}"
    log "drain: reclaiming $a (issue #$number)"
    kick_and_reclaim "$a" "$id" "$number" "$branch" 0
  done
  log "drain complete"
}

# Reap tmux sessions whose issue no longer holds a lease (completed or
# reclaimed). A mid-fix agent still holds its lease, so this never kills live
# work — it only cleans up after a clean completion or a reclaim.
reap_orphan_sessions() {
  command -v tmux >/dev/null 2>&1 || return 0
  local s num held
  while read -r s; do
    [[ "$s" == apiary-agent-* ]] || continue
    num="${s#apiary-agent-}"
    [[ "$num" =~ ^[0-9]+$ ]] || continue
    held="$(db "SELECT 1 FROM leases l JOIN issues i ON i.id=l.issue_id
                WHERE i.number=$num AND l.status='held' LIMIT 1;")"
    if [[ -z "$held" ]]; then
      tmux kill-session -t "$s" 2>/dev/null && { emit_event session_reaped "" "$num" "$s"; log "reaped orphan session $s (no held lease)"; }
    fi
  done < <(tmux ls -F '#{session_name}' 2>/dev/null || true)
}

# Kill leaked GitHub poll/watch shells. AI CLIs sometimes background an unbounded
# "wait for CI" loop (until gh run view ...; sleep) that outlives its session and
# silently drains the GitHub rate limit -> 403s stall the fleet.
#
# A leak is: an agent-spawned process (cwd under the worktree root) that matches a
# poll/watch pattern but is NO LONGER under any live agent session's process tree
# (its session died, it was backgrounded and survived). This is systemd-safe
# (does not rely on PPID==1, which is wrong when a user-manager subreaper adopts
# orphans) and scoped (never touches a live agent's gh call, nor your own terminal
# gh, which is not under the worktree root).
reap_leaked_polls() {
  command -v ps >/dev/null 2>&1 || return 0
  local wt="${APIARY_WORKTREE_ROOT%/}"
  [[ -n "$wt" ]] || return 0

  # PIDs that are pane leaders of LIVE agent sessions (spare their subtrees).
  local -A live=()
  local pp
  while read -r pp; do
    [[ "$pp" =~ ^[0-9]+$ ]] && live[$pp]=1
  done < <(tmux list-panes -a -F '#{session_name} #{pane_pid}' 2>/dev/null \
             | awk '/^apiary-agent-/{print $2}' || true)

  local pid args cwd p ppid guard spared
  while read -r pid args; do
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    cwd="$(readlink -f "/proc/$pid/cwd" 2>/dev/null || true)"
    [[ -n "$cwd" && "$cwd" == "$wt"* ]] || continue          # agent-spawned only
    # Walk UP from the candidate: spare it if any ancestor is a live agent pane
    # (robust to intermediate shells; systemd-safe — doesn't rely on PPID==1).
    p="$pid"; guard=0; spared=0
    while [[ "$p" =~ ^[0-9]+$ && "$p" != "1" && "$guard" -lt 40 ]]; do
      if [[ -n "${live[$p]:-}" ]]; then spared=1; break; fi
      ppid="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
      [[ -z "$ppid" || "$ppid" == "$p" ]] && break
      p="$ppid"; guard=$((guard + 1))
    done
    [[ "$spared" == "1" ]] && continue
    kill "$pid" 2>/dev/null && { emit_event poll_reaped "" "" "pid=$pid"; log "reaped leaked poll shell pid=$pid ($args)"; }
  done < <(ps -eo pid=,args= 2>/dev/null \
             | grep -E 'gh run (view|watch)|gh pr checks|--watch|until +gh|while +gh' \
             | grep -v grep || true)
}

# Sample the GitHub core rate limit (the /rate_limit endpoint is FREE — it does
# not consume quota) so a leaked-poll drain shows as a falling line over the run.
sample_rate_limit() {
  command -v gh >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local j rem lim reset
  j="$(gh api rate_limit 2>/dev/null)" || return 0
  rem="$(jq -r '.resources.core.remaining // empty' <<<"$j" 2>/dev/null)"
  lim="$(jq -r '.resources.core.limit // empty' <<<"$j" 2>/dev/null)"
  reset="$(jq -r '.resources.core.reset // empty' <<<"$j" 2>/dev/null)"
  [[ "$rem" =~ ^[0-9]+$ ]] || return 0
  db "INSERT INTO rate_samples(remaining, limit_total, reset_at) VALUES(
        $rem, $( [[ "$lim" =~ ^[0-9]+$ ]] && echo "$lim" || echo NULL ),
        $( [[ "$reset" =~ ^[0-9]+$ ]] && echo "datetime($reset,'unixepoch')" || echo NULL ));" \
      2>/dev/null || true
}

main() {
  if [[ "${1:-}" == "--reclaim-all" ]]; then reclaim_all; return; fi
  single_instance supervisor
  record_cycle supervisor
  sample_rate_limit
  log "supervisor cycle start"
  local agents a
  agents="$(db "SELECT agent_id FROM agents WHERE state IN ('working','stuck') AND current_issue IS NOT NULL;")"
  if [[ -z "$agents" ]]; then
    log "no active agents"
  else
    for a in $agents; do supervise_agent "$a"; done
  fi
  reap_orphan_sessions
  reap_leaked_polls
  log "supervisor cycle done"
}

main "$@"

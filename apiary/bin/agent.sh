#!/usr/bin/env bash
# Apiary Core — agent spawn / isolate / drive.
#
#   agent.sh <agent_id>
#
# For the issue currently assigned to <agent_id> (held lease + pending attempt):
#   * create/reuse a per-issue git worktree on branch <prefix><number>;
#   * install a `gh` shim that resolves to the enforcing wrapper;
#   * launch `claude` in a named tmux session seeded with prompts/CLAUDE.md;
#   * send the filled work order via TWO send-keys calls (text, then Enter).
#
# Isolation is per-issue: concurrent agents never collide. Crash recovery reuses
# an existing branch/worktree rather than creating a duplicate.
#
# Set APIARY_AGENT_DRYRUN=1 to do all deterministic setup (worktree, shim, env,
# launch script, rendered work order) WITHOUT spawning tmux/claude — used by the
# test harness and useful for debugging.

set -euo pipefail
APIARY_COMPONENT="agent"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need git

agent_id="${1:-}"
[[ -n "$agent_id" ]] || die "usage: agent.sh <agent_id>"

# --- resolve the assignment (must be a real, held, pending assignment) ------
issue_id="$(db "SELECT current_issue FROM agents WHERE agent_id=$(sql_str "$agent_id") AND state='working';")"
[[ -n "$issue_id" ]] || die "agent $agent_id has no working assignment"
number="$(db "SELECT number FROM issues WHERE id=$issue_id;")"
title="$( db "SELECT title  FROM issues WHERE id=$issue_id;")"
body="$(  db "SELECT body   FROM issues WHERE id=$issue_id;")"

held="$(db "SELECT 1 FROM leases WHERE issue_id=$issue_id AND agent_id=$(sql_str "$agent_id") AND status='held' LIMIT 1;")"
[[ -n "$held" ]] || die "no held lease for issue #$number by $agent_id"
pending="$(db "SELECT 1 FROM fix_attempts WHERE issue_id=$issue_id AND agent_id=$(sql_str "$agent_id") AND outcome='pending' LIMIT 1;")"
[[ -n "$pending" ]] || die "no pending fix_attempt for issue #$number by $agent_id"

branch="${APIARY_BRANCH_PREFIX}${number}"
worktree="$APIARY_WORKTREE_ROOT/issue-$number"
base="${APIARY_BASE_BRANCH:-main}"

# --- worktree (create or reuse for the reclaim case) ------------------------
setup_worktree() {
  if [[ -d "$worktree" ]]; then
    log "reusing existing worktree $worktree"
    return
  fi
  mkdir -p "$APIARY_WORKTREE_ROOT"
  if git -C "$APIARY_REPO_PATH" show-ref --verify --quiet "refs/heads/$branch"; then
    log "branch $branch exists; attaching worktree (reclaim)"
    git -C "$APIARY_REPO_PATH" worktree add "$worktree" "$branch"
  else
    log "creating worktree $worktree on new branch $branch off $base"
    git -C "$APIARY_REPO_PATH" worktree add -b "$branch" "$worktree" "$base"
  fi
}

# --- agent scaffolding lives OUTSIDE the worktree so the diff stays clean ----
agentdir="$APIARY_HOME/agents/$agent_id"
shimdir="$agentdir/shim"

setup_shim_and_env() {
  mkdir -p "$shimdir"
  # the enforcing gh wrapper, reached by exec-shim (absolute path; no symlink).
  cat > "$shimdir/gh" <<SH
#!/usr/bin/env bash
exec bash "$APIARY_BIN_DIR/gh-wrapper.sh" "\$@"
SH
  chmod +x "$shimdir/gh"

  local real_gh; real_gh="${APIARY_REAL_GH:-$(command -v gh 2>/dev/null || true)}"

  cat > "$agentdir/launch.sh" <<SH
#!/usr/bin/env bash
export APIARY_CONF="$APIARY_CONF"
export APIARY_AGENT_ID="$agent_id"
export APIARY_ISSUE_NUMBER="$number"
export APIARY_BASE_BRANCH="$base"
export APIARY_REAL_GH="$real_gh"
export PATH="$shimdir:\$PATH"
cd "$worktree"
exec "$APIARY_CLAUDE_BIN" --append-system-prompt "\$(cat "$APIARY_ROOT/prompts/CLAUDE.md")" --model "$APIARY_FIX_MODEL"
SH
  chmod +x "$agentdir/launch.sh"
}

render_workorder() {
  local tmpl hb cc
  tmpl="$(cat "$APIARY_ROOT/prompts/workorder.tmpl")"
  hb="bash \"$APIARY_BIN_DIR/heartbeat.sh\" $agent_id"
  cc="bash \"$APIARY_BIN_DIR/complete.sh\" $agent_id"
  tmpl="${tmpl//<<NUMBER>>/$number}"
  tmpl="${tmpl//<<TITLE>>/$title}"
  tmpl="${tmpl//<<BODY>>/$body}"
  tmpl="${tmpl//<<BRANCH>>/$branch}"
  tmpl="${tmpl//<<BASE_BRANCH>>/$base}"
  tmpl="${tmpl//<<TEST_CMD>>/$APIARY_TEST_CMD}"
  tmpl="${tmpl//<<HEARTBEAT_CMD>>/$hb}"
  tmpl="${tmpl//<<COMPLETE_CMD>>/$cc}"
  printf '%s' "$tmpl"
}

spawn_session() {
  need tmux
  need "$APIARY_CLAUDE_BIN"
  local session="apiary-agent-$number"
  if tmux has-session -t "$session" 2>/dev/null; then
    log "tmux session $session already exists; not respawning"
    return
  fi
  log "starting tmux session $session"
  tmux new-session -d -s "$session" "bash '$agentdir/launch.sh'"
  # give claude a moment to come up before sending the order
  sleep 2
  local order; order="$(render_workorder)"
  # THE GOTCHA: send the text and the Enter keypress as TWO separate calls, or
  # the literal word "Enter" gets typed into the prompt.
  tmux send-keys -t "$session" -l "$order"
  tmux send-keys -t "$session" Enter
  log "work order sent to $session"
}

main() {
  setup_worktree
  setup_shim_and_env
  # initial heartbeat so the supervisor sees the agent as just-started.
  bash "$APIARY_BIN_DIR/heartbeat.sh" "$agent_id"

  if [[ "${APIARY_AGENT_DRYRUN:-0}" == "1" ]]; then
    log "DRYRUN: setup complete; skipping tmux/claude spawn"
    log "DRYRUN: worktree=$worktree shim=$shimdir launch=$agentdir/launch.sh"
    render_workorder > "$agentdir/workorder.txt"
    log "DRYRUN: rendered work order -> $agentdir/workorder.txt"
    return
  fi
  spawn_session
  log "agent $agent_id launched for issue #$number (branch $branch)"
}

main "$@"

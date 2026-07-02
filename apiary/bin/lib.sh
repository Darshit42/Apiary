#!/usr/bin/env bash
# Apiary Core — shared library. Sourced by every script. Provides config
# loading, logging, a sqlite helper, and small guards. Never run directly.

set -euo pipefail

# Resolve the apiary/ root from this file's location (bin/lib.sh -> ..).
APIARY_BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APIARY_ROOT="$(cd "$APIARY_BIN_DIR/.." && pwd)"

# Load configuration. Honour APIARY_CONF override, else the in-tree default.
APIARY_CONF="${APIARY_CONF:-$APIARY_ROOT/apiary.conf}"
if [[ ! -f "$APIARY_CONF" ]]; then
  echo "apiary: config not found: $APIARY_CONF" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$APIARY_CONF"

# --- logging ---------------------------------------------------------------
log()  { printf '%s [%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "${APIARY_COMPONENT:-apiary}" "$*" >&2; }
die()  { log "FATAL: $*"; exit 1; }

# --- sqlite helper ----------------------------------------------------------
# Run a statement against the DB. Reads SQL from stdin or $1.
db() {
  if [[ $# -gt 0 ]]; then
    sqlite3 "$APIARY_DB" "$@"
  else
    sqlite3 "$APIARY_DB"
  fi
}

# Ensure the runtime directories exist.
apiary_ensure_dirs() {
  mkdir -p "$APIARY_HOME" "$APIARY_WORKTREE_ROOT" "$APIARY_LOG_DIR" \
           "$(dirname "$APIARY_DB")"
}

# Require a command to be present on PATH.
need() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

# URL of an OPEN PR whose head is the given branch, or empty. This is the
# authoritative "work already exists" signal shared by dispatch and supervisor:
# it is what prevents a second PR after a crash/reclaim.
gh_open_pr_url() {
  command -v gh >/dev/null 2>&1 || { printf ''; return 0; }
  gh pr list --repo "$APIARY_REPO" --head "$1" --state open --json url 2>/dev/null \
    | jq -r '.[0].url // empty' 2>/dev/null || printf ''
}

# Single-instance guard: prevents two runs of the same periodic job overlapping
# (systemd has no built-in mutex). Prefers flock (auto-releases on exit); falls
# back to an atomic mkdir lock with stale-PID detection where flock is absent
# (e.g. stock macOS). If the lock is held, we exit 0 so the timer just retries.
single_instance() {
  local job="${1:-${APIARY_COMPONENT:-apiary}}"
  local base="$APIARY_HOME/locks"; mkdir -p "$base"
  if command -v flock >/dev/null 2>&1; then
    local lf="$base/$job.lock"
    exec 9>"$lf"
    if ! flock -n 9; then log "$job already running (flock held); exiting"; exit 0; fi
    return 0
  fi
  local ld="$base/$job.lock.d"
  if mkdir "$ld" 2>/dev/null; then
    echo "$$" > "$ld/pid"; trap "rm -rf '$ld'" EXIT; return 0
  fi
  local oldpid; oldpid="$(cat "$ld/pid" 2>/dev/null || true)"
  if [[ -n "$oldpid" ]] && kill -0 "$oldpid" 2>/dev/null; then
    log "$job already running (pid $oldpid); exiting"; exit 0
  fi
  rm -rf "$ld"                                   # stale lock; take it over
  if mkdir "$ld" 2>/dev/null; then
    echo "$$" > "$ld/pid"; trap "rm -rf '$ld'" EXIT; return 0
  fi
  log "$job lock contended; exiting"; exit 0
}

# Detect a repo's stack(s) from marker files (space-separated names). Used to
# scope the agent Bash allowlist to what the repo actually needs — a Python repo
# gets python3, a Node repo gets node/npm — instead of a permissive superset.
detect_stacks() {  # repo_path
  local r="$1" out=""
  [[ -d "$r" ]] || { printf ''; return 0; }
  if [[ -f "$r/requirements.txt" || -f "$r/pyproject.toml" || -f "$r/setup.py" || -f "$r/Pipfile" ]] \
     || [[ -n "$(find "$r" -maxdepth 3 -name '*.py' -not -path '*/node_modules/*' -print -quit 2>/dev/null)" ]]; then
    out+=" python"
  fi
  if [[ -f "$r/package.json" ]] \
     || [[ -n "$(find "$r" -maxdepth 3 -name package.json -not -path '*/node_modules/*' -print -quit 2>/dev/null)" ]]; then
    out+=" node"
  fi
  [[ -f "$r/go.mod" ]] && out+=" go"
  [[ -f "$r/Cargo.toml" ]] && out+=" rust"
  [[ -f "$r/Makefile" || -f "$r/makefile" || -f "$r/GNUmakefile" ]] && out+=" make"
  printf '%s' "${out# }"
}

# --- tmux pane inspection (spawn-time readiness / delivery confirmation) -----
# The work-order-lost bug was a CLI-not-ready race at session start. These let
# the spawner detect readiness and CONFIRM delivery rather than assume it.
tmux_pane() { tmux capture-pane -t "$1" -p 2>/dev/null; }

# Does the pane currently contain a line matching the ERE?
tmux_pane_has() { tmux_pane "$1" | grep -qE "$2"; }

# The REPL is READY for input when its live input affordances are on screen
# (the bottom hint bar / interrupt hint). This is more specific than the bare
# prompt glyph, which also appears in the not-yet-ready welcome art.
tmux_wait_ready() {  # session timeout_secs
  local s="$1" t="$2" i
  for ((i = 0; i < t; i++)); do
    if tmux_pane_has "$s" 'for shortcuts|accept edits|esc to interrupt|⏵⏵'; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# Best-effort notification (ntfy topic). Always logs; pushes if curl is present.
notify() {
  log "NOTIFY: $*"
  if [[ -n "${APIARY_NOTIFY:-}" ]] && command -v curl >/dev/null 2>&1; then
    curl -fsS -d "$*" "https://${APIARY_NOTIFY#https://}" >/dev/null 2>&1 || true
  fi
}

# Escape a string for safe embedding inside single-quoted SQL.
sql_str() { printf "'%s'" "${1//\'/\'\'}"; }

# Append a health/lifecycle event to the durable timeline (see events table).
# emit_event <kind> [agent_id] [issue_number] [detail]
emit_event() {
  local kind="$1" agent="${2:-}" issue="${3:-}" detail="${4:-}"
  db "INSERT INTO events(kind, agent_id, issue_number, detail) VALUES(
        $(sql_str "$kind"),
        $( [[ -n "$agent" ]] && sql_str "$agent" || echo NULL ),
        $( [[ "$issue" =~ ^[0-9]+$ ]] && echo "$issue" || echo NULL ),
        $( [[ -n "$detail" ]] && sql_str "$detail" || echo NULL ));" 2>/dev/null || true
}

# Record that a periodic component just ran (the "timers firing?" signal).
record_cycle() {  # component
  db "INSERT INTO job_runs(component, last_run_at, runs)
      VALUES($(sql_str "$1"), datetime('now'), 1)
      ON CONFLICT(component) DO UPDATE SET last_run_at=datetime('now'), runs=runs+1;" \
      2>/dev/null || true
}

# Convert a gitignore-style glob into an anchored ERE. Pure bash (no sed) for
# portability.
#   **/   -> (.*/)?    (matches in all dirs, including root)
#   **    -> .*
#   *     -> [^/]*
#   ?     -> [^/]
# Regex metacharacters in literal portions are escaped.
glob_to_regex() {
  local g="$1"
  local re="" i=0 c n=${#g}
  while (( i < n )); do
    c=${g:i:1}
    case "$c" in
      '*')
        if [[ ${g:i+1:1} == '*' ]]; then
          if [[ ${g:i+2:1} == '/' ]]; then re+='(.*/)?'; ((i+=3)); continue
          else re+='.*'; ((i+=2)); continue; fi
        else re+='[^/]*'; ((i+=1)); continue; fi
        ;;
      '?') re+='[^/]' ;;
      '.'|'('|')'|'{'|'}'|'['|']'|'^'|'$'|'+'|'|'|'\\') re+="\\$c" ;;
      *) re+="$c" ;;
    esac
    ((i+=1))
  done
  printf '%s' "$re"
}

# Do two predicted-area JSON arrays overlap? Echoes a shared path and returns 0
# on overlap; returns 1 otherwise. Overlap = an exact path match, or a glob in
# one side matching a path on the other. Conservative by design: this is an
# advisory scheduling hint, and a FALSE overlap only serializes two issues that
# could have run in parallel (slower, still correct).
overlap_path() {  # a_json b_json
  local a="$1" b="$2" pa pb re
  local -a bl=()
  while IFS= read -r pb; do [[ -n "$pb" ]] && bl+=("$pb"); done \
    < <(printf '%s' "$b" | jq -r '.[]? // empty' 2>/dev/null)
  while IFS= read -r pa; do
    [[ -n "$pa" ]] || continue
    for pb in "${bl[@]}"; do
      [[ "$pa" == "$pb" ]] && { printf '%s' "$pa"; return 0; }
      if [[ "$pa" == *[*?]* ]]; then re="$(glob_to_regex "$pa")"; [[ "$pb" =~ ^${re}$ ]] && { printf '%s' "$pb"; return 0; }; fi
      if [[ "$pb" == *[*?]* ]]; then re="$(glob_to_regex "$pb")"; [[ "$pa" =~ ^${re}$ ]] && { printf '%s' "$pa"; return 0; }; fi
    done
  done < <(printf '%s' "$a" | jq -r '.[]? // empty' 2>/dev/null)
  return 1
}

# Does a path match any glob in APIARY_PROTECTED_PATHS? Used by the classifier
# pre-filter (cheap) and — authoritatively — by the gh-wrapper enforcer.
path_is_protected() {
  local path="$1" glob re
  for glob in "${APIARY_PROTECTED_PATHS[@]}"; do
    re="$(glob_to_regex "$glob")"
    if [[ "$path" =~ ^${re}$ ]]; then
      return 0
    fi
  done
  return 1
}

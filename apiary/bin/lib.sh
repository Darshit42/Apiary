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

# Best-effort notification (ntfy topic). Always logs; pushes if curl is present.
notify() {
  log "NOTIFY: $*"
  if [[ -n "${APIARY_NOTIFY:-}" ]] && command -v curl >/dev/null 2>&1; then
    curl -fsS -d "$*" "https://${APIARY_NOTIFY#https://}" >/dev/null 2>&1 || true
  fi
}

# Escape a string for safe embedding inside single-quoted SQL.
sql_str() { printf "'%s'" "${1//\'/\'\'}"; }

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

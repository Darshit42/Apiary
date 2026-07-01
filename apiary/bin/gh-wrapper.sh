#!/usr/bin/env bash
# Apiary Core — gh-wrapper, THE ENFORCER.
#
# The agent calls this, never raw gh (PATH inside the agent's worktree resolves
# `gh` to this script). It physically cannot perform an unsafe op regardless of
# what the agent decides. Code-as-gate, not prompt-as-gate.
#
# Context comes from the environment the agent is spawned with:
#   APIARY_ISSUE_NUMBER  the issue this invocation is for
#   APIARY_AGENT_ID      the agent slot (must hold the lease)
#   APIARY_BASE_BRANCH   base branch to diff against (default from config)
#   cwd                  the issue's worktree
#
# Hard refusals (each exits non-zero BEFORE touching real gh):
#   1. `gh pr merge`  — refused outright. No merge power in MVP; humans merge.
#   2. `gh pr create` — refused unless APIARY_TEST_CMD passes (wrapper re-runs it).
#   3. `gh pr create` — refused if the ACTUAL diff touches a protected path.
#   4. `gh pr create` — refused without a status='held' lease by THIS agent.
#   5. `gh pr create` — refused if the diff exceeds the scope guard.
# Everything else (issue view, pr diff, an allowed pr create) forwards to gh.

set -euo pipefail
APIARY_COMPONENT="gh-wrapper"

# This script is installed as a `gh` symlink on the agent's PATH, so resolve the
# real file location (follow symlinks) before locating lib.sh.
_src="${BASH_SOURCE[0]}"
while [ -L "$_src" ]; do
  _dir="$(cd -P "$(dirname "$_src")" && pwd)"
  _src="$(readlink "$_src")"; [[ "$_src" != /* ]] && _src="$_dir/$_src"
done
source "$(cd -P "$(dirname "$_src")" && pwd)/lib.sh"

WRAP_EXIT_REFUSED=13

# Recursion guard: if the resolved "real gh" ever loops back into this wrapper,
# each invocation re-execs us. Track depth across exec via the environment and
# refuse loudly rather than spin forever (re-pushing the branch each loop).
APIARY_GH_WRAP_DEPTH=$(( ${APIARY_GH_WRAP_DEPTH:-0} + 1 ))
export APIARY_GH_WRAP_DEPTH

refuse() {
  log "REFUSED: $*"
  printf 'gh-wrapper: REFUSED: %s\n' "$*" >&2
  exit "$WRAP_EXIT_REFUSED"
}

# Locate the real gh, never this wrapper. Prefer the configured absolute path.
real_gh() {
  if [[ -n "${APIARY_REAL_GH:-}" ]]; then printf '%s' "$APIARY_REAL_GH"; return 0; fi
  local self d cand selfreal
  selfreal="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
  local -a dirs; IFS=':' read -ra dirs <<<"$PATH"
  for d in "${dirs[@]}"; do
    cand="$d/gh"
    [[ -x "$cand" ]] || continue
    [[ "$(realpath "$cand" 2>/dev/null)" == "$selfreal" ]] && continue
    # Skip an exec-shim that forwards back into this wrapper (it would recurse).
    grep -q 'gh-wrapper.sh' "$cand" 2>/dev/null && continue
    printf '%s' "$cand"; return 0
  done
  return 1
}

forward() {
  local gh; gh="$(real_gh)" || die "real gh not found on PATH (set APIARY_REAL_GH)"
  exec "$gh" "$@"
}

# --- individual gates (each refuses on failure) ----------------------------

require_lease() {
  [[ -n "${APIARY_ISSUE_NUMBER:-}" ]] || refuse "no APIARY_ISSUE_NUMBER in context"
  [[ -n "${APIARY_AGENT_ID:-}"     ]] || refuse "no APIARY_AGENT_ID in context"
  local held
  held="$(db "SELECT 1 FROM leases l JOIN issues i ON i.id=l.issue_id
              WHERE i.repo=$(sql_str "$APIARY_REPO") AND i.number=$APIARY_ISSUE_NUMBER
                AND l.agent_id=$(sql_str "$APIARY_AGENT_ID") AND l.status='held' LIMIT 1;")"
  [[ -n "$held" ]] || refuse "no held lease for issue #$APIARY_ISSUE_NUMBER by $APIARY_AGENT_ID (zombie/reclaimed?)"
}

changed_files() {
  local base="${APIARY_BASE_BRANCH:-main}" top mb
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || refuse "not inside a git worktree"
  # Diff the branch tip (incl. uncommitted) against the merge-base with base.
  mb="$(git -C "$top" merge-base "$base" HEAD 2>/dev/null || printf '%s' "$base")"
  git -C "$top" diff --name-only "$mb" 2>/dev/null
}

check_protected_diff() {
  local f found=0
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    if path_is_protected "$f"; then
      log "protected path in diff: $f"
      found=1
    fi
  done < <(changed_files)
  (( found == 0 )) || refuse "diff touches a protected path (see log) — authoritative protected-path veto"
}

check_scope() {
  local top base mb files lines
  top="$(git rev-parse --show-toplevel)"; base="${APIARY_BASE_BRANCH:-main}"
  mb="$(git -C "$top" merge-base "$base" HEAD 2>/dev/null || printf '%s' "$base")"
  files="$(git -C "$top" diff --name-only "$mb" | grep -c . || true)"
  lines="$(git -C "$top" diff --numstat "$mb" | awk '{a+=$1; d+=$2} END{print a+d+0}')"
  if (( files > APIARY_MAX_DIFF_FILES )); then
    refuse "scope: $files files changed > APIARY_MAX_DIFF_FILES=$APIARY_MAX_DIFF_FILES"
  fi
  if (( lines > APIARY_MAX_DIFF_LINES )); then
    refuse "scope: $lines lines changed > APIARY_MAX_DIFF_LINES=$APIARY_MAX_DIFF_LINES"
  fi
  log "scope ok: files=$files lines=$lines"
}

check_tests() {
  [[ -n "${APIARY_TEST_CMD// /}" ]] || refuse "no test command configured (cannot prove fix safe)"
  local top; top="$(git rev-parse --show-toplevel)"
  log "running test gate: $APIARY_TEST_CMD"
  if ( cd "$top" && bash -c "$APIARY_TEST_CMD" ) >/tmp/.apiary_test_$$.log 2>&1; then
    rm -f "/tmp/.apiary_test_$$.log"
    log "test gate PASSED"
  else
    log "test gate FAILED (see output below)"
    sed 's/^/  test| /' "/tmp/.apiary_test_$$.log" >&2 || true
    rm -f "/tmp/.apiary_test_$$.log"
    refuse "test command failed — PR not allowed (agent cannot self-report tests)"
  fi
}

# Push the fully-validated branch so `gh pr create` has a remote head to target.
# The enforcer owns this: it only runs after tests/protected/scope/lease all
# pass, and doing it here means a non-interactive `gh pr create` never hangs
# waiting to push (found live: an unpushed branch hung gh with no TTY).
# Rebase-before-PR (belt & suspenders to dispatch serialization): rebase the
# finished branch onto the CURRENT base and re-validate, so a conflict from work
# that landed while the agent ran is caught here — before the PR — rather than at
# merge time. If the rebase itself conflicts, that is the escalate trigger; we do
# NOT auto-resolve conflict markers.
rebase_onto_base() {
  local top base; top="$(git rev-parse --show-toplevel)"; base="${APIARY_BASE_BRANCH:-main}"
  git -C "$top" fetch -q origin "$base" 2>/dev/null || true
  log "rebase-before-PR: rebasing onto origin/$base"
  if ! git -C "$top" rebase "origin/$base" 1>&2; then
    git -C "$top" rebase --abort >/dev/null 2>&1 || true
    refuse "rebase onto origin/$base has conflicts — human resolution required (conflict markers are never auto-resolved)"
  fi
}

push_branch() {
  local top cur
  top="$(git rev-parse --show-toplevel)"
  cur="$(git -C "$top" rev-parse --abbrev-ref HEAD)"
  log "pushing validated branch $cur to origin"
  # --force-with-lease: the branch may have been rewritten by the rebase; safe
  # (won't clobber someone else's push), and a no-op force for a fresh branch.
  git -C "$top" push --force-with-lease -u origin "$cur" 1>&2 \
    || refuse "git push failed for branch $cur"
}

enforce_pr_create() {
  log "enforcing gh pr create for issue #${APIARY_ISSUE_NUMBER:-?}"
  require_lease         # 4  valid lease
  rebase_onto_base      #    rebase onto current base (conflict -> escalate)
  check_protected_diff  # 3  authoritative protected-path veto on the rebased diff
  check_scope           # 5
  check_tests           # 2  re-run the test gate on the rebased tree
  push_branch           #    branch must exist on origin for pr create
  log "all enforcer gates passed — forwarding pr create to real gh"
  forward "$@"
}

main() {
  if (( APIARY_GH_WRAP_DEPTH > 2 )); then
    refuse "real gh resolution loops back into the wrapper (set APIARY_REAL_GH to the real gh)"
  fi
  local sub1="${1:-}" sub2="${2:-}"
  # Refuse blocking CI-watch commands outright — they are the seed of unbounded
  # poll loops that leak and drain the GitHub rate limit. Agents don't wait on CI.
  if [[ "$sub1 $sub2" == "run watch" ]] || printf '%s ' "$@" | grep -q -- '--watch'; then
    refuse "CI-watch is disabled (poll-loop / rate-limit protection); open the PR and finish"
  fi
  case "$sub1 $sub2" in
    "pr merge")  refuse "merge is disabled in MVP — humans merge, agents never do" ;;
    "pr create") enforce_pr_create "$@" ;;
    *)           forward "$@" ;;
  esac
}

main "$@"

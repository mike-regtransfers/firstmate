#!/usr/bin/env bash
# fm-shutdown.sh - run the clean-shutdown procedure for this firstmate home and
# record what it found.
#
# The captain's machine shuts down overnight. Before it does they ask firstmate
# to shut down cleanly, with work left stable and PRs up - but nothing survived
# the shutdown to say so, so the next morning an empty session server and a set
# of dead endpoints were indistinguishable from a crash. This command is the
# missing durable fact. bin/fm-shutdown-lib.sh is the single owner of the record
# it writes, of the per-task fingerprint, and of the staleness, supersession,
# and at-rest rules; read that header for the format and the lifecycle.
#
# For every task with a state/<id>.meta it verifies, from that task's own
# recorded worktree:
#   - nothing uncommitted,
#   - nothing unpushed (no commit reachable from HEAD that is on no remote),
#   - the branch and its HEAD sha,
#   - the recorded pr= and, for a GitHub pull request when gh-axi is available,
#     whether that PR is open, merged, or closed,
#   - the worker's current state, read through bin/fm-crew-state.sh (this script
#     never reimplements that judgement).
# Each task gets its own verdict and one overall verdict is derived from them.
#
# IT NEVER CLAIMS A SHUTDOWN WAS CLEAN WHEN IT WAS NOT. A task that is dirty,
# unpushed, still working, or that cannot be verified at all is recorded NOT
# CLEAN with its reason, and it is reported loudly on stdout so firstmate can
# warn the captain BEFORE the machine is powered off. Partial cleanliness stays
# visible: six stable tasks and a seventh mid-edit are recorded exactly that
# way. A record that always says "clean" would be worse than no record.
#
# On an overall CLEAN verdict it also, in this order:
#   1. writes the record (durable first, so an interruption still leaves it),
#   2. stops THIS home's watcher through bin/fm-watch-arm.sh --stop, which owns
#      the home-scoped stop and can never touch a sibling home's watcher,
#   3. releases this home's session lock through bin/fm-lock.sh release.
# Releasing the lock is also what keeps supervision from re-arming itself: every
# harness-side automatic arm (the Claude Stop auto-arm, the Pi primary
# extension) refuses to arm a home whose session lock no live session holds.
#
# On a NOT CLEAN verdict it writes the record and stops there: supervision stays
# armed and the lock stays held, because nothing is safe to leave unwatched
# while a worker is mid-edit. The record is still written, so if the captain
# powers off anyway the next morning learns exactly what was unfinished.
#
# It TEARS NOTHING DOWN. No worktree, branch, commit, task metadata, status log,
# or backlog entry is touched or removed; every task survives verbatim and is
# still there to resume, land, or clean up later.
#
# Resuming work afterwards: run bin/fm-session-start.sh. It re-acquires the
# session lock, reports the record, and retires it, which returns the home to
# ordinary supervision. There is no separate un-shutdown step.
#
# Usage: fm-shutdown.sh [--help]
#   Exit 0  the shutdown is clean and recorded; safe to power off.
#   Exit 1  the shutdown is NOT clean (reasons on stdout), or the record could
#           not be written, or another live session owns this home.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

case "${1:-}" in
  '') ;;
  -h|--help)
    sed -n '2,/^set -u$/p' "$SCRIPT_DIR/fm-shutdown.sh" | sed 's/^# \{0,1\}//; $d'
    exit 0
    ;;
  *)
    printf 'fm-shutdown: unknown argument: %s\n' "$1" >&2
    printf 'usage: fm-shutdown.sh [--help]\n' >&2
    exit 2
    ;;
esac

# shellcheck source=bin/fm-shutdown-lib.sh
. "$SCRIPT_DIR/fm-shutdown-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

# Per-task bounds. A hung worker-state read or an unreachable forge must not
# wedge a shutdown; both fall back to an explicit "could not verify", which is a
# not-clean reason rather than a silent pass.
CREW_STATE_TIMEOUT=${FM_SHUTDOWN_CREW_STATE_TIMEOUT:-25}
case "$CREW_STATE_TIMEOUT" in ''|*[!0-9]*|0) CREW_STATE_TIMEOUT=25 ;; esac
PR_TIMEOUT=${FM_SHUTDOWN_PR_TIMEOUT:-25}
case "$PR_TIMEOUT" in ''|*[!0-9]*|0) PR_TIMEOUT=25 ;; esac

BAR='●━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'

[ -d "$STATE" ] || {
  printf 'fm-shutdown: no state directory at %s; nothing to record\n' "$STATE" >&2
  exit 1
}

# Another LIVE session owning this home's lock means its fleet, its watcher, and
# its supervision are not ours to stop.
LOCK_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
case "$LOCK_PID" in
  ''|*[!0-9]*) LOCK_PID= ;;
esac
if [ -n "$LOCK_PID" ] && ! fm_session_lock_owned_by_self "$STATE" \
  && fm_harness_pid_alive "$LOCK_PID"; then
  printf '%s\n' "$BAR"
  printf '●  SHUTDOWN REFUSED - ANOTHER LIVE SESSION OWNS THIS HOME\n'
  printf '●  Session lock held by live harness pid %s. That session owns its own\n' "$LOCK_PID"
  printf '●  supervision and shutdown; this one must not stop it.\n'
  printf '%s\n' "$BAR"
  exit 1
fi

# --- per-task verification ---------------------------------------------------

crew_state_of() {  # <id>; the state word from bin/fm-crew-state.sh, or empty
  local id=$1 line
  line=$(fm_run_timed "$CREW_STATE_TIMEOUT" \
    env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null) || return 1
  line=${line#state: }
  line=${line%% *}
  [ -n "$line" ] || return 1
  printf '%s\n' "$line"
}

# The forge's own answer for a recorded pull request, when it is cheap: a GitHub
# PR read through gh-axi. Anything else - a GitLab merge request, no gh-axi, a
# failed or slow call - is reported `unchecked` rather than guessed.
pr_state_of() {  # <pr-url>
  local url=$1 out state merged
  fm_pr_url_parse "$url" || { printf 'unchecked\n'; return 0; }
  if [ "$FM_PR_PROVIDER" != github ] || ! command -v gh-axi >/dev/null 2>&1; then
    printf 'unchecked\n'
    return 0
  fi
  out=$(fm_run_timed "$PR_TIMEOUT" gh-axi pr view "$FM_PR_NUMBER" \
    -R "$FM_PR_OWNER/$FM_PR_REPO" 2>/dev/null) || { printf 'unchecked\n'; return 0; }
  merged=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*merged:[[:space:]]*//p' | head -1)
  state=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*state:[[:space:]]*//p' | head -1)
  case "$merged" in
    yes|true) printf 'merged\n'; return 0 ;;
  esac
  case "$state" in
    open|closed|merged) printf '%s\n' "$state" ;;
    *) printf 'unchecked\n' ;;
  esac
}

ROWS=$(mktemp "${TMPDIR:-/tmp}/fm-shutdown-rows.XXXXXX") || {
  printf 'fm-shutdown: cannot stage the record; nothing was changed\n' >&2
  exit 1
}
trap 'rm -f "$ROWS" 2>/dev/null || true' EXIT

TASK_COUNT=0
UNCLEAN_COUNT=0
OVERALL=clean
CLEAN_LINES=
UNCLEAN_LINES=

for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  TASK_COUNT=$((TASK_COUNT + 1))
  id=$(basename "$meta" .meta)
  kind=$(fm_meta_get "$meta" kind)
  [ -n "$kind" ] || kind=ship
  wt=$(fm_meta_get "$meta" worktree)
  pr=$(fm_meta_get "$meta" pr)

  branch=; head_sha=; dirty=; unpushed=; crew=; pr_state=
  reasons=

  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    reasons="local copy ${wt:-(none recorded)} is missing, so nothing about this task can be verified"
  else
    branch=$(fm_shutdown_git_branch "$wt")
    head_sha=$(fm_shutdown_git_head "$wt")
    dirty=$(fm_shutdown_dirty_count "$wt") || dirty=
    unpushed=$(fm_shutdown_unpushed_count "$wt") || unpushed=
    if [ -z "$head_sha" ] || [ -z "$dirty" ] || [ -z "$unpushed" ]; then
      reasons="local copy $wt could not be read, so nothing about this task can be verified"
    elif [ "$kind" != scout ]; then
      # A scout's worktree is DECLARED scratch (AGENTS.md hard rule 3): its
      # deliverable is its report, which lives outside the worktree and survives,
      # so scratch edits and commits there are not unlanded work. Its counts are
      # still recorded, and they still take part in the fingerprint.
      [ "$dirty" = 0 ] || reasons="$dirty uncommitted change(s)"
      if [ "$unpushed" != 0 ]; then
        [ -z "$reasons" ] || reasons="$reasons; "
        reasons="$reasons$unpushed unpushed commit(s)"
      fi
    fi
  fi

  if crew=$(crew_state_of "$id"); then
    if [ "$crew" = working ]; then
      [ -z "$reasons" ] || reasons="$reasons; "
      reasons="${reasons}the worker is still working"
    fi
  else
    crew=
    [ -z "$reasons" ] || reasons="$reasons; "
    reasons="${reasons}the worker's current state could not be read"
  fi

  if [ -n "$pr" ]; then
    pr_state=$(pr_state_of "$pr")
  fi

  if [ -n "$reasons" ]; then
    verdict=not-clean
    UNCLEAN_COUNT=$((UNCLEAN_COUNT + 1))
    OVERALL=not-clean
  else
    verdict=clean
  fi

  fm_shutdown_task_row "$id" "$verdict" "$kind" "$branch" "$head_sha" \
    "$dirty" "$unpushed" "$crew" "$pr" "$pr_state" "$reasons" >> "$ROWS" || {
    printf 'fm-shutdown: cannot stage the record; nothing was changed\n' >&2
    exit 1
  }

  line=$(printf '%-28s %s' "$id" \
    "$(if [ -n "$branch" ]; then printf '%s@%.12s' "$branch" "$head_sha"; else printf 'detached@%.12s' "$head_sha"; fi)")
  if [ "$verdict" = clean ]; then
    [ -z "$pr" ] || line="$line  PR $pr ${pr_state:-unchecked}"
    CLEAN_LINES="$CLEAN_LINES$line
"
  else
    UNCLEAN_LINES="$UNCLEAN_LINES$id: $reasons
"
  fi
done

# --- record ------------------------------------------------------------------

if ! fm_shutdown_record_write "$STATE" "$FM_HOME" "$OVERALL" "$ROWS"; then
  printf '%s\n' "$BAR"
  printf '●  SHUTDOWN NOT RECORDED - THE RECORD COULD NOT BE WRITTEN\n'
  printf '●  %s is unwritable, so the next session cannot tell this shutdown from a\n' "$(fm_shutdown_record_path "$STATE")"
  printf '●  crash. Nothing was stopped and nothing was changed.\n'
  printf '%s\n' "$BAR"
  exit 1
fi

if [ "$OVERALL" != clean ]; then
  printf '%s\n' "$BAR"
  printf '●  SHUTDOWN IS NOT CLEAN - %s of %s task(s) ARE NOT SAFE TO LEAVE\n' "$UNCLEAN_COUNT" "$TASK_COUNT"
  printf '%s' "$UNCLEAN_LINES" | while IFS= read -r l; do
    [ -z "$l" ] || printf '●  %s\n' "$l"
  done
  printf '●  DO NOT power off yet: the work above is not committed, not pushed, or still\n'
  printf '●  being written, so a shutdown now can lose it.\n'
  printf '●  Recorded exactly that way in %s, so the next session sees it too.\n' "$(fm_shutdown_record_path "$STATE")"
  printf '●  Supervision is STILL ARMED and the session lock is STILL HELD: nothing is\n'
  printf '●  safe to leave unwatched while a worker is mid-edit.\n'
  printf '●  Resolve the tasks above, then run this command again.\n'
  printf '%s\n' "$BAR"
  if [ -n "$CLEAN_LINES" ]; then
    printf '\nStable and recorded as clean:\n'
    printf '%s' "$CLEAN_LINES"
  fi
  exit 1
fi

# --- clean: stop supervision and release the lock ----------------------------

WATCHER_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-watch-arm.sh" --stop 2>&1) || WATCHER_FAILED=1
LOCK_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-lock.sh" release 2>&1) || LOCK_FAILED=1

if [ "$TASK_COUNT" -eq 0 ]; then
  printf 'CLEAN SHUTDOWN RECORDED - no work in flight\n'
else
  printf 'CLEAN SHUTDOWN RECORDED - %s task(s), all stable\n' "$TASK_COUNT"
fi
printf 'recorded in %s\n' "$(fm_shutdown_record_path "$STATE")"
if [ -n "$CLEAN_LINES" ]; then
  printf '\nWork left stable:\n'
  printf '%s' "$CLEAN_LINES"
fi

OPEN_PRS=$(fm_shutdown_open_prs "$(cat "$ROWS")")
if [ -n "$OPEN_PRS" ]; then
  printf '\nWaiting on the captain:\n'
  printf '%s\n' "$OPEN_PRS" | while IFS=$'\t' read -r url task_id state; do
    [ -n "$url" ] || continue
    printf '  %s  (%s, %s)\n' "$url" "$task_id" "$state"
  done
fi

printf '\n%s\n' "$WATCHER_OUT"
printf '%s\n' "$LOCK_OUT"
if [ -n "${WATCHER_FAILED:-}" ] || [ -n "${LOCK_FAILED:-}" ]; then
  printf 'The shutdown IS recorded and every task is stable, but the two lines above\n'
  printf 'report what could not be stopped or released. Powering off resolves both;\n'
  printf 'staying in this session does not.\n'
fi

EXTRAS=
[ ! -f "$STATE/x-watch.check.sh" ] || EXTRAS='public-mention polling'
if [ -d "$STATE/procevent" ] && [ -n "$(ls -A "$STATE/procevent" 2>/dev/null)" ]; then
  [ -z "$EXTRAS" ] || EXTRAS="$EXTRAS and "
  EXTRAS="${EXTRAS}registered external waits"
fi
[ -z "$EXTRAS" ] || printf '\n%s stop with supervision and resume when work resumes.\n' "$EXTRAS"

printf '\nNothing was torn down: every task, branch, and local copy survives.\n'
printf 'The next session start reports this record, then retires it.\n'
exit 0

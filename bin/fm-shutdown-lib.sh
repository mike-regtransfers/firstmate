# shellcheck shell=bash
# fm-shutdown-lib.sh - the ONE owner of the clean-shutdown record.
#
# It owns the record's location and format, the per-task fingerprint, the
# staleness and supersession rules, the rendering every reader prints, and the
# at-rest predicate the shared supervision predicate reads.
# bin/fm-shutdown.sh writes the record; bin/fm-session-start.sh reports and
# retires it; bin/fm-supervision-lib.sh asks whether the home is at rest.
# This file is sourced by scripts and has no side effects on source.
#
# WHY THE RECORD EXISTS: a machine that shuts down overnight leaves an empty
# session server and a set of dead task endpoints behind. Nothing on disk
# distinguishes that from a crash, so the next morning firstmate reported eight
# stable jobs as "killed by a restart" and asked the captain which to restart -
# alarm and a decision request where the true answer was "this is the normal
# morning state, here are the PRs waiting for you". The record is the missing
# fact: the shutdown was deliberate, and here is exactly what each task looked
# like when it happened.
#
# HONESTY IS THE WHOLE FEATURE. A record that always says "clean" is worse than
# no record, so:
#   - a task that is dirty, unpushed, actively working, or unverifiable is
#     recorded NOT clean with its reason, and one such task makes the overall
#     verdict not clean while every other task's own verdict stays visible;
#   - only an overall clean verdict ever suppresses supervision (at-rest);
#   - anything the writer could not read is a reason, never a silent pass.
#
# RECORD: state/.clean-shutdown, mode 0600, written atomically. Header is
# `key=value` lines, then one tab-separated row per task:
#
#   version=1
#   recorded_at=<UTC ISO-8601>
#   recorded_at_epoch=<seconds>
#   home=<FM_HOME the record describes>
#   verdict=clean|not-clean
#   tasks=<row count>
#   task<TAB>id<TAB>verdict<TAB>kind<TAB>branch<TAB>head<TAB>dirty<TAB>unpushed<TAB>crew_state<TAB>pr<TAB>pr_state<TAB>reason
#
# Every row field is single-line, length-capped, and written as `-` when empty,
# so a row always has the same 12 columns. pr_state is the forge's answer AS OF
# the shutdown (open/merged/closed/unchecked); it is never re-queried by a
# reader, because the reader runs on the session-start blocking path and that
# path makes no network call.
#
# FINGERPRINT: `<branch>|<head>|<dirty>|<unpushed>`, built from a worktree by
# fm_shutdown_fingerprint and stored as those four row columns. A reader
# re-derives it from the live worktree and compares:
#   - equal            -> the record still describes that task; a dead endpoint
#                         is explained, not a crash.
#   - different        -> STALE FOR THAT TASK. The worktree moved on since the
#                         record, so nothing about that task may be believed.
#   - unverifiable     -> also stale. A missing worktree or an unreadable git
#                         is not evidence of stability.
# `dirty` and `unpushed` are part of the fingerprint deliberately: a worker that
# resumed and edited one file changes them long before HEAD moves.
#
# SUPERSESSION (the whole record, not one task): a task in flight that has no
# row at all. That can only mean work was dispatched after the record was
# written, so the record no longer describes this fleet and explains nothing. A
# recorded task that has since been torn down does NOT supersede it - that work
# landed and needs no supervision. This rule lives here and nowhere else.
#
# AT REST: a usable record for this home, verdict clean, not superseded, and no
# stale task. Then nothing in the fleet is expected to make progress, so
# supervision is not needed and the turn-end guards stand down - which is what
# lets a session actually end after a clean shutdown instead of being pulled
# back by a blind-turn block. The state is deliberately short-lived: the next
# session start reports the record and retires it, so supervision applies
# normally again from that moment.

FM_SHUTDOWN_RECORD_VERSION=1

fm_shutdown_record_path() {  # <state-dir>
  printf '%s\n' "$1/.clean-shutdown"
}

# One printable, single-line, length-capped field; `-` when empty.
fm_shutdown_field() {  # <value>
  local v
  v=$(printf '%s' "${1:-}" | tr '\t\r\n' '   ' | cut -c1-400)
  v=${v#"${v%%[![:space:]]*}"}
  v=${v%"${v##*[![:space:]]}"}
  [ -n "$v" ] || v='-'
  printf '%s' "$v"
}

# The inverse: a stored `-` reads back as empty.
fm_shutdown_unfield() {  # <field>
  case "${1:-}" in
    -|'') printf '' ;;
    *) printf '%s' "$1" ;;
  esac
}

# --- worktree probes ---------------------------------------------------------
# Every git read is non-mutating: --no-optional-locks keeps `status` from
# refreshing the index, because firstmate must never write inside a project
# worktree (AGENTS.md hard rule 1).

fm_shutdown_git_branch() {  # <worktree>; empty at detached HEAD
  git -C "$1" symbolic-ref --quiet --short HEAD 2>/dev/null || true
}

fm_shutdown_git_head() {  # <worktree>
  git -C "$1" rev-parse HEAD 2>/dev/null || true
}

fm_shutdown_dirty_count() {  # <worktree>; uncommitted+untracked entries, 1 if unreadable
  local out
  out=$(git -C "$1" --no-optional-locks status --porcelain 2>/dev/null) || return 1
  printf '%s\n' "$(printf '%s' "$out" | grep -c . || true)"
}

# Commits reachable from HEAD that are on no remote-tracking ref. One rule for
# both cases: a branch with an upstream, and a branch that was never pushed.
fm_shutdown_unpushed_count() {  # <worktree>
  local out
  out=$(git -C "$1" rev-list --count HEAD --not --remotes 2>/dev/null) || return 1
  case "$out" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$out"
}

fm_shutdown_fingerprint() {  # <worktree>; 1 when the worktree cannot be read
  local wt=$1 branch head dirty unpushed
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  head=$(fm_shutdown_git_head "$wt")
  [ -n "$head" ] || return 1
  dirty=$(fm_shutdown_dirty_count "$wt") || return 1
  unpushed=$(fm_shutdown_unpushed_count "$wt") || return 1
  branch=$(fm_shutdown_git_branch "$wt")
  printf '%s|%s|%s|%s\n' "$(fm_shutdown_field "$branch")" "$head" "$dirty" "$unpushed"
}

# --- rows and record write ---------------------------------------------------

# The column order has exactly one owner: this function and the parse below.
fm_shutdown_task_row() {  # <id> <verdict> <kind> <branch> <head> <dirty> <unpushed> <crew-state> <pr> <pr-state> <reason>
  printf 'task\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(fm_shutdown_field "${1:-}")" \
    "$(fm_shutdown_field "${2:-}")" \
    "$(fm_shutdown_field "${3:-}")" \
    "$(fm_shutdown_field "${4:-}")" \
    "$(fm_shutdown_field "${5:-}")" \
    "$(fm_shutdown_field "${6:-}")" \
    "$(fm_shutdown_field "${7:-}")" \
    "$(fm_shutdown_field "${8:-}")" \
    "$(fm_shutdown_field "${9:-}")" \
    "$(fm_shutdown_field "${10:-}")" \
    "$(fm_shutdown_field "${11:-}")"
}

fm_shutdown_record_write() {  # <state-dir> <home> <verdict> <rows-file>
  local state=$1 home=$2 verdict=$3 rows=$4 record tmp count
  record=$(fm_shutdown_record_path "$state")
  count=$(grep -c '^task	' "$rows" 2>/dev/null || true)
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  tmp=$(mktemp "$state/.clean-shutdown.XXXXXX" 2>/dev/null) || return 1
  if {
    printf 'version=%s\n' "$FM_SHUTDOWN_RECORD_VERSION"
    printf 'recorded_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'recorded_at_epoch=%s\n' "$(date +%s)"
    printf 'home=%s\n' "$home"
    printf 'verdict=%s\n' "$verdict"
    printf 'tasks=%s\n' "$count"
    [ ! -s "$rows" ] || cat "$rows"
  } > "$tmp" 2>/dev/null; then
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$record" 2>/dev/null && return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# Remove a reported record. Non-destructive by construction: the record is
# derived evidence about work that all still exists on disk.
fm_shutdown_record_retire() {  # <state-dir>
  rm -f "$(fm_shutdown_record_path "$1")" 2>/dev/null || return 1
}

# --- scan --------------------------------------------------------------------

fm_shutdown_record_header() {  # <record> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

fm_shutdown_row_field() {  # <row> <1-based column>
  printf '%s\n' "$1" | awk -F'\t' -v n="$2" 'NR == 1 { print $n }'
}

fm_shutdown_row_fingerprint() {  # <row>
  printf '%s\n' "$1" | awk -F'\t' 'NR == 1 { printf "%s|%s|%s|%s", $5, $6, $7, $8 }'
}

# The row for one task id, from the current scan's rows.
fm_shutdown_row_for() {  # <id>
  printf '%s\n' "${FM_SHUTDOWN_ROWS:-}" | awk -F'\t' -v id="$1" '$2 == id { print; exit }'
}

# One evaluation owner for every reader. Sets:
#   FM_SHUTDOWN_PRESENT      1 when a record file exists
#   FM_SHUTDOWN_USABLE       1 when it parses and describes THIS home
#   FM_SHUTDOWN_PROBLEM      why it is unusable, when it is not
#   FM_SHUTDOWN_VERDICT      recorded overall verdict
#   FM_SHUTDOWN_RECORDED_AT  recorded UTC timestamp
#   FM_SHUTDOWN_AGE          seconds since it was recorded, or empty
#   FM_SHUTDOWN_ROWS         the raw task rows
#   FM_SHUTDOWN_STALE        ids whose worktree moved on, or cannot be verified
#   FM_SHUTDOWN_GONE         recorded ids with no metadata left
#   FM_SHUTDOWN_NEW          in-flight ids with no row (see SUPERSESSION)
#   FM_SHUTDOWN_SUPERSEDED   1 when the record no longer describes this fleet
#   FM_SHUTDOWN_AT_REST      1 when supervision is genuinely not needed
# Returns 0 when a record is present, 1 when there is none.
fm_shutdown_record_scan() {  # <state-dir> <home>
  local state=$1 home=${2:-} record version recorded_epoch now
  local row id wt meta recorded_fp live_fp

  FM_SHUTDOWN_PRESENT=0
  FM_SHUTDOWN_USABLE=0
  FM_SHUTDOWN_PROBLEM=
  FM_SHUTDOWN_VERDICT=
  FM_SHUTDOWN_RECORDED_AT=
  FM_SHUTDOWN_AGE=
  FM_SHUTDOWN_ROWS=
  FM_SHUTDOWN_STALE=
  FM_SHUTDOWN_GONE=
  FM_SHUTDOWN_NEW=
  FM_SHUTDOWN_SUPERSEDED=0
  FM_SHUTDOWN_AT_REST=0

  record=$(fm_shutdown_record_path "$state")
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  # shellcheck disable=SC2034 # Read by callers (the digest, the supervision predicate) after the scan.
  FM_SHUTDOWN_PRESENT=1

  version=$(fm_shutdown_record_header "$record" version)
  FM_SHUTDOWN_VERDICT=$(fm_shutdown_record_header "$record" verdict)
  # shellcheck disable=SC2034 # Read by callers (the digest, the supervision predicate) after the scan.
  FM_SHUTDOWN_RECORDED_AT=$(fm_shutdown_record_header "$record" recorded_at)
  recorded_epoch=$(fm_shutdown_record_header "$record" recorded_at_epoch)
  FM_SHUTDOWN_ROWS=$(grep '^task	' "$record" 2>/dev/null || true)

  if [ "$version" != "$FM_SHUTDOWN_RECORD_VERSION" ]; then
    FM_SHUTDOWN_PROBLEM="unrecognized record version '${version:-none}'"
    return 0
  fi
  case "$FM_SHUTDOWN_VERDICT" in
    clean|not-clean) ;;
    *)
      FM_SHUTDOWN_PROBLEM="unrecognized verdict '${FM_SHUTDOWN_VERDICT:-none}'"
      return 0
      ;;
  esac
  if [ "$(fm_shutdown_record_header "$record" home)" != "$home" ]; then
    # shellcheck disable=SC2034 # Read by callers after the scan.
    FM_SHUTDOWN_PROBLEM="recorded for another home"
    return 0
  fi
  FM_SHUTDOWN_USABLE=1

  case "$recorded_epoch" in
    ''|*[!0-9]*) ;;
    *)
      now=$(date +%s)
      # shellcheck disable=SC2034 # Read by callers after the scan.
      FM_SHUTDOWN_AGE=$((now - recorded_epoch))
      ;;
  esac

  # Per-task freshness. A recorded row is believed only while the live worktree
  # still reproduces its fingerprint.
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(fm_shutdown_row_field "$row" 2)
    [ -n "$id" ] || continue
    meta="$state/$id.meta"
    if [ ! -f "$meta" ]; then
      FM_SHUTDOWN_GONE="$FM_SHUTDOWN_GONE $id"
      continue
    fi
    wt=$(grep '^worktree=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    recorded_fp=$(fm_shutdown_row_fingerprint "$row")
    live_fp=$(fm_shutdown_fingerprint "$wt" 2>/dev/null) || live_fp=
    if [ -z "$live_fp" ] || [ "$live_fp" != "$recorded_fp" ]; then
      FM_SHUTDOWN_STALE="$FM_SHUTDOWN_STALE $id"
    fi
  done <<EOF
$FM_SHUTDOWN_ROWS
EOF

  # Supersession: in-flight work the record never described.
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] || continue
    id=$(basename "$meta" .meta)
    if [ -z "$(fm_shutdown_row_for "$id")" ]; then
      FM_SHUTDOWN_NEW="$FM_SHUTDOWN_NEW $id"
      FM_SHUTDOWN_SUPERSEDED=1
    fi
  done

  FM_SHUTDOWN_STALE=${FM_SHUTDOWN_STALE# }
  FM_SHUTDOWN_GONE=${FM_SHUTDOWN_GONE# }
  FM_SHUTDOWN_NEW=${FM_SHUTDOWN_NEW# }

  if [ "$FM_SHUTDOWN_VERDICT" = clean ] \
    && [ "$FM_SHUTDOWN_SUPERSEDED" -eq 0 ] \
    && [ -z "$FM_SHUTDOWN_STALE" ]; then
    FM_SHUTDOWN_AT_REST=1
  fi
  return 0
}

# True when this home is at rest under a current clean-shutdown record, so
# nothing is expected to progress and supervision is genuinely not needed. See
# AT REST in this file's header. Fails closed: an absent, unusable, superseded,
# not-clean, or stale record all leave supervision required.
fm_shutdown_at_rest() {  # <state-dir> <home>
  fm_shutdown_record_scan "$1" "${2:-}" || return 1
  [ "$FM_SHUTDOWN_USABLE" -eq 1 ] && [ "$FM_SHUTDOWN_AT_REST" -eq 1 ]
}

# --- rendering ---------------------------------------------------------------

# One rendered line for one task, or 1 when the record has no row for it.
# Consumed beside the digest's own per-task endpoint line, so a dead endpoint
# the record explains is never read as a crash.
fm_shutdown_task_line() {  # <id>
  local id=$1 row verdict branch head dirty unpushed crew pr pr_state reason out
  row=$(fm_shutdown_row_for "$id")
  [ -n "$row" ] || return 1
  verdict=$(fm_shutdown_row_field "$row" 3)
  branch=$(fm_shutdown_unfield "$(fm_shutdown_row_field "$row" 5)")
  head=$(fm_shutdown_unfield "$(fm_shutdown_row_field "$row" 6)")
  dirty=$(fm_shutdown_unfield "$(fm_shutdown_row_field "$row" 7)")
  unpushed=$(fm_shutdown_unfield "$(fm_shutdown_row_field "$row" 8)")
  crew=$(fm_shutdown_unfield "$(fm_shutdown_row_field "$row" 9)")
  pr=$(fm_shutdown_unfield "$(fm_shutdown_row_field "$row" 10)")
  pr_state=$(fm_shutdown_unfield "$(fm_shutdown_row_field "$row" 11)")
  reason=$(fm_shutdown_unfield "$(fm_shutdown_row_field "$row" 12)")

  if [ "$verdict" = clean ]; then
    out='stable at shutdown'
  else
    out="NOT CLEAN at shutdown: ${reason:-no reason recorded}"
  fi
  if [ -n "$branch" ]; then
    out="$out; $branch@$(printf '%.12s' "$head")"
  elif [ -n "$head" ]; then
    out="$out; detached at $(printf '%.12s' "$head")"
  fi
  [ "${dirty:-0}" = 0 ] || out="$out; $dirty uncommitted"
  [ "${unpushed:-0}" = 0 ] || out="$out; $unpushed unpushed"
  # A recorded `unknown` worker state adds nothing a reader can act on; the git
  # evidence above is what makes the task stable or not.
  case "$crew" in ''|unknown) ;; *) out="$out; worker $crew" ;; esac
  [ -z "$pr" ] || out="$out; PR $pr ${pr_state:-unchecked}"

  case " $FM_SHUTDOWN_STALE " in
    *" $id "*) out="$out - STALE: this local copy has changed since the record, so believe nothing above for this task" ;;
    *) out="$out - record still matches this local copy" ;;
  esac
  printf '%s\n' "$out"
}

# Every recorded PR that was not already merged, one `<url>\t<id>\t<state>` row
# per line: the captain's actual next action the morning after. Reads the current
# scan's rows by default; the writer passes its own rows before any scan exists.
fm_shutdown_open_prs() {  # [rows]
  printf '%s\n' "${1:-${FM_SHUTDOWN_ROWS:-}}" | awk -F'\t' '
    $10 != "-" && $10 != "" && $11 != "merged" { printf "%s\t%s\t%s\n", $10, $2, $11 }
  '
}

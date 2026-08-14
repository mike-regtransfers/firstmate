#!/usr/bin/env bash
# tests/fm-shutdown.test.sh - behavior tests for bin/fm-shutdown.sh, the
# deliberate clean-shutdown procedure, and for the at-rest state its record
# creates.
#
# The record's whole value is that it can be disbelieved, so these cases attack
# the honesty first: a shutdown that is not clean must be recorded not clean,
# with reasons, per task, and must leave supervision exactly where it found it.
# Real processes and real throwaway git repos throughout - a real
# bin/fm-watch.sh holds the watcher singleton, real worktrees carry the dirty and
# unpushed work, and the worker's state comes from the real bin/fm-crew-state.sh
# over a fake no-mistakes run.
#
# Coverage:
#   - a fully clean shutdown: record written, watcher stopped, session lock
#     released, and nothing at all torn down
#   - one dirty and one unpushed task: recorded NOT clean with both reasons while
#     the third task's own clean verdict survives, reported loudly, exit 1, and
#     supervision left armed with the lock still held
#   - a worker still working blocks a clean shutdown
#   - another live session owning this home refuses the shutdown outright
#   - a clean record puts the home at rest (the watcher-down alarm goes quiet)
#     until work is dispatched again, which supersedes it
#   - a NOT-clean record never puts the home at rest
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-shutdown-lib.sh
. "$ROOT/bin/fm-shutdown-lib.sh"

SHUTDOWN="$ROOT/bin/fm-shutdown.sh"
GUARD="$ROOT/bin/fm-guard.sh"
WATCH="$ROOT/bin/fm-watch.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-shutdown-tests)
fm_git_identity fmtest fmtest@example.invalid

WATCHER_PID=
cleanup_all() {
  [ -z "$WATCHER_PID" ] || kill -TERM "$WATCHER_PID" 2>/dev/null || true
  fm_test_cleanup
}
trap cleanup_all EXIT

# --- fixtures ----------------------------------------------------------------

# new_world <name>: a firstmate primary checkout stand-in on `main` (so the
# guard's tangle check behaves as it does against the real repo), an empty home,
# a fakebin, and a project repo with a real bare origin so pushed and unpushed
# both mean what they mean. Echoes "<root>|<home>|<fakebin>|<project>".
new_world() {
  local name=$1 w root home fakebin proj
  w="$TMP_ROOT/$name"
  root="$w/root"
  home="$w/home"
  fakebin="$w/fakebin"
  proj="$w/proj"
  mkdir -p "$home/state" "$home/data" "$home/config" "$fakebin"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  git init -q -b main "$proj"
  printf 'base\n' > "$proj/base.txt"
  git -C "$proj" add base.txt
  git -C "$proj" commit -qm base
  git clone -q --bare "$proj" "$proj.git"
  git -C "$proj" remote add origin "file://$proj.git"
  git -C "$proj" push -q origin main
  printf '%s|%s|%s|%s\n' "$root" "$home" "$fakebin" "$proj"
}

# add_task <home> <project> <id> <branch> <push|nopush|dirty> [kind]
# One task worktree with one commit, in the state the case needs, plus the
# state/<id>.meta a spawn would have written.
add_task() {
  local home=$1 proj=$2 id=$3 branch=$4 mode=$5 kind=${6:-ship} wt
  wt="$(dirname "$proj")/wt-$id"
  git -C "$proj" worktree add -q -b "$branch" "$wt"
  printf 'work by %s\n' "$id" > "$wt/$id.txt"
  git -C "$wt" add "$id.txt"
  git -C "$wt" commit -qm "$id work"
  case "$mode" in
    push) git -C "$wt" push -q -u origin "$branch" ;;
    dirty)
      git -C "$wt" push -q -u origin "$branch"
      printf 'mid-edit\n' >> "$wt/$id.txt"
      ;;
    nopush) ;;
  esac
  fm_write_meta "$home/state/$id.meta" \
    "worktree=$wt" \
    "project=$proj" \
    "harness=claude" \
    "kind=$kind" \
    "mode=no-mistakes" \
    "yolo=off"
  printf '%s\n' "$wt"
}

# A live non-harness process to stand in the session lock. fm-shutdown refuses
# only when the holder is a LIVE harness, so this is the ordinary case: a lock
# left by this session's own tooling that release may reclaim.
seed_lock() {  # <home>
  sleep 300 &
  LOCK_HOLDER_PID=$!
  printf '%s\n' "$LOCK_HOLDER_PID" > "$1/state/.lock"
}
LOCK_HOLDER_PID=
drop_lock_holder() {
  [ -z "$LOCK_HOLDER_PID" ] || { kill "$LOCK_HOLDER_PID" 2>/dev/null || true; wait "$LOCK_HOLDER_PID" 2>/dev/null || true; }
  LOCK_HOLDER_PID=
}

# make_fake_tmux <fakebin>: enough of a tmux boundary for a real watcher cycle.
make_fake_tmux() {
  cat > "$1/tmux" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$1/tmux"
}

# The real watcher, holding this home's singleton, with its periodic work pushed
# far out so a case observes exactly one thing: whether the process is alive.
start_watcher() {  # <home> <fakebin>
  local home=$1 fakebin=$2 i
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_POLL=5 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$home/watch.out" 2>&1 &
  WATCHER_PID=$!
  i=0
  while [ "$i" -lt 80 ]; do
    [ "$(cat "$home/state/.watch.lock/pid" 2>/dev/null || true)" = "$WATCHER_PID" ] \
      && [ -e "$home/state/.last-watcher-beat" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$(cat "$home/state/.watch.lock/pid" 2>/dev/null || true)" = "$WATCHER_PID" ] \
    || fail "the fixture watcher never took this home's lock: $(cat "$home/watch.out" 2>/dev/null)"
}

watcher_alive() {
  [ -n "$WATCHER_PID" ] && kill -0 "$WATCHER_PID" 2>/dev/null
}

reap_watcher() {
  [ -z "$WATCHER_PID" ] || { kill -TERM "$WATCHER_PID" 2>/dev/null || true; wait "$WATCHER_PID" 2>/dev/null || true; }
  WATCHER_PID=
}

run_shutdown() {  # <home> <root> <fakebin>
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$1" FM_ROOT_OVERRIDE="$2" PATH="$3:$BASE_PATH" \
    "$SHUTDOWN"
}

run_guard() {  # <home> <root> <fakebin>
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$1" FM_ROOT_OVERRIDE="$2" PATH="$3:$BASE_PATH" \
    "$GUARD" 2>&1
}

record_row() {  # <home> <id>
  grep -F "	$2	" "$1/state/.clean-shutdown" 2>/dev/null | head -1
}

record_field() {  # <home> <id> <column>
  fm_shutdown_row_field "$(record_row "$1" "$2")" "$3"
}

# --- cases -------------------------------------------------------------------

test_clean_shutdown_records_stops_and_tears_nothing_down() {
  local rec root home fakebin proj out status wt_a wt_b record
  rec=$(new_world clean)
  IFS='|' read -r root home fakebin proj <<EOF
$rec
EOF
  make_fake_tmux "$fakebin"
  wt_a=$(add_task "$home" "$proj" feat-alpha fm/feat-alpha push)
  wt_b=$(add_task "$home" "$proj" fix-beta fm/fix-beta push)
  printf 'pr=https://github.com/o/r/pull/7\n' >> "$home/state/feat-alpha.meta"
  printf 'working: started\n' > "$home/state/feat-alpha.status"
  start_watcher "$home" "$fakebin"
  seed_lock "$home"

  status=0
  out=$(run_shutdown "$home" "$root" "$fakebin") || status=$?
  drop_lock_holder

  expect_code 0 "$status" "a fully clean shutdown must exit 0"
  assert_contains "$out" "CLEAN SHUTDOWN RECORDED - 2 task(s), all stable" \
    "clean shutdown did not report its verdict and task count"
  assert_contains "$out" "https://github.com/o/r/pull/7" \
    "clean shutdown did not surface the PR waiting on the captain"
  assert_contains "$out" "Nothing was torn down" \
    "clean shutdown did not state that every task survives"

  record="$home/state/.clean-shutdown"
  assert_present "$record" "no clean-shutdown record was written"
  assert_grep 'verdict=clean' "$record" "the record does not carry the clean verdict"
  assert_grep "home=$home" "$record" "the record does not name the home it describes"
  assert_grep 'tasks=2' "$record" "the record does not carry its row count"
  [ "$(record_field "$home" feat-alpha 3)" = clean ] || fail "feat-alpha was not recorded clean: $(record_row "$home" feat-alpha)"
  [ "$(record_field "$home" feat-alpha 5)" = fm/feat-alpha ] || fail "feat-alpha's branch was not captured"
  [ "$(record_field "$home" feat-alpha 6)" = "$(git -C "$wt_a" rev-parse HEAD)" ] \
    || fail "feat-alpha's HEAD sha was not captured"
  [ "$(record_field "$home" feat-alpha 7)" = 0 ] || fail "feat-alpha recorded uncommitted changes it does not have"
  [ "$(record_field "$home" feat-alpha 8)" = 0 ] || fail "feat-alpha recorded unpushed commits it does not have"
  [ "$(record_field "$home" feat-alpha 10)" = "https://github.com/o/r/pull/7" ] \
    || fail "the recorded PR is missing from the row"
  # No gh-axi on this PATH, so the forge answer is honestly unchecked rather than
  # guessed.
  [ "$(record_field "$home" feat-alpha 11)" = unchecked ] \
    || fail "an unreachable forge was not recorded as unchecked: $(record_row "$home" feat-alpha)"

  # Supervision stopped and the lock released, so the next session starts clean.
  local i=0
  while [ "$i" -lt 100 ] && watcher_alive; do sleep 0.1; i=$((i + 1)); done
  watcher_alive && fail "the clean shutdown left this home's watcher running: $out"
  WATCHER_PID=
  assert_contains "$out" "watcher: stopped pid=" "clean shutdown did not report stopping the watcher"
  assert_contains "$out" "lock released: was pid" "clean shutdown did not report releasing the session lock"
  assert_absent "$home/state/.lock" "the session lock was not released"

  # Nothing torn down: every task's metadata, status log, worktree, and branch
  # survives the shutdown verbatim.
  assert_present "$home/state/feat-alpha.meta" "teardown-free shutdown removed task metadata"
  assert_present "$home/state/fix-beta.meta" "teardown-free shutdown removed task metadata"
  assert_present "$home/state/feat-alpha.status" "teardown-free shutdown removed a status log"
  assert_present "$wt_a/feat-alpha.txt" "teardown-free shutdown removed a task worktree"
  assert_present "$wt_b/fix-beta.txt" "teardown-free shutdown removed a task worktree"
  git -C "$proj" rev-parse --verify fm/feat-alpha >/dev/null 2>&1 \
    || fail "teardown-free shutdown removed a task branch"

  pass "a clean shutdown records every task, stops supervision, releases the lock, and tears nothing down"
}

test_dirty_and_unpushed_are_recorded_not_clean() {
  local rec root home fakebin proj out status record
  rec=$(new_world not-clean)
  IFS='|' read -r root home fakebin proj <<EOF
$rec
EOF
  make_fake_tmux "$fakebin"
  add_task "$home" "$proj" feat-alpha fm/feat-alpha push >/dev/null
  add_task "$home" "$proj" fix-beta fm/fix-beta dirty >/dev/null
  add_task "$home" "$proj" add-gamma fm/add-gamma nopush >/dev/null
  start_watcher "$home" "$fakebin"
  seed_lock "$home"

  status=0
  out=$(run_shutdown "$home" "$root" "$fakebin") || status=$?

  expect_code 1 "$status" "a shutdown that is not clean must exit non-zero"
  assert_contains "$out" "SHUTDOWN IS NOT CLEAN - 2 of 3 task(s) ARE NOT SAFE TO LEAVE" \
    "the not-clean banner did not name how many tasks are unsafe"
  assert_contains "$out" "fix-beta: 1 uncommitted change(s)" \
    "the dirty task's reason was not reported loudly"
  assert_contains "$out" "add-gamma: 1 unpushed commit(s)" \
    "the unpushed task's reason was not reported loudly"
  assert_contains "$out" "DO NOT" "the not-clean report did not warn against powering off"

  record="$home/state/.clean-shutdown"
  assert_present "$record" "a not-clean shutdown must still write its record"
  assert_grep 'verdict=not-clean' "$record" "the overall verdict was not recorded not-clean"
  [ "$(record_field "$home" fix-beta 3)" = not-clean ] || fail "the dirty task was not recorded not-clean"
  [ "$(record_field "$home" fix-beta 7)" = 1 ] || fail "the dirty task's uncommitted count was not captured"
  [ "$(record_field "$home" fix-beta 12)" = "1 uncommitted change(s)" ] \
    || fail "the dirty task's reason was not recorded: $(record_row "$home" fix-beta)"
  [ "$(record_field "$home" add-gamma 3)" = not-clean ] || fail "the unpushed task was not recorded not-clean"
  [ "$(record_field "$home" add-gamma 8)" = 1 ] || fail "the unpushed task's commit count was not captured"
  # Partial cleanliness stays visible: the third task is still recorded clean.
  [ "$(record_field "$home" feat-alpha 3)" = clean ] \
    || fail "one unclean task erased another task's own clean verdict"
  assert_contains "$out" "Stable and recorded as clean:" \
    "the not-clean report hid the tasks that ARE stable"

  # Nothing is safe to leave unwatched mid-edit, so supervision and the lock stay.
  watcher_alive || fail "a not-clean shutdown stopped this home's watcher"
  assert_present "$home/state/.lock" "a not-clean shutdown released the session lock"
  assert_contains "$out" "STILL ARMED" "the not-clean report did not say supervision stays armed"
  reap_watcher
  drop_lock_holder

  pass "a dirty task and an unpushed task are recorded not clean with reasons, and supervision is left alone"
}

test_working_worker_blocks_a_clean_shutdown() {
  local rec root home fakebin proj out status wt head
  rec=$(new_world working)
  IFS='|' read -r root home fakebin proj <<EOF
$rec
EOF
  wt=$(add_task "$home" "$proj" feat-alpha fm/feat-alpha push)
  head=$(git -C "$wt" rev-parse HEAD)
  # The worker's state comes from the real bin/fm-crew-state.sh, which is
  # authoritative when a no-mistakes run matches this branch and code identity.
  cat > "$fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
set -u
[ "\${1:-}" = axi ] || exit 0
cat <<'TOON'
run:
  id: "01RUN"
  branch: fm/feat-alpha
  status: running
  head: "$head"
  pr: ""
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,running,0,0
TOON
SH
  chmod +x "$fakebin/no-mistakes"

  status=0
  out=$(run_shutdown "$home" "$root" "$fakebin") || status=$?

  expect_code 1 "$status" "a still-working worker must make the shutdown not clean"
  assert_contains "$out" "feat-alpha: the worker is still working" \
    "a working worker was not reported as the reason"
  [ "$(record_field "$home" feat-alpha 9)" = working ] \
    || fail "the worker's state was not captured: $(record_row "$home" feat-alpha)"

  pass "a worker that is still working blocks a clean shutdown, with its state recorded"
}

test_refuses_when_another_live_session_owns_the_home() {
  local rec root home fakebin proj out status
  rec=$(new_world foreign-lock)
  IFS='|' read -r root home fakebin proj <<EOF
$rec
EOF
  add_task "$home" "$proj" feat-alpha fm/feat-alpha push >/dev/null
  sleep 300 &
  LOCK_HOLDER_PID=$!
  printf '%s\n' "$LOCK_HOLDER_PID" > "$home/state/.lock"
  # Report the lock holder - and only the lock holder - as a live claude harness,
  # so this process cannot resolve it in its own ancestry.
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
pid=
prev=
for arg in "\$@"; do
  [ "\$prev" = -p ] && pid=\$arg
  prev=\$arg
done
case "\$*" in
  *comm=*)
    if [ "\$pid" = "$LOCK_HOLDER_PID" ]; then printf '/usr/local/bin/claude\n'; else printf '/bin/bash\n'; fi
    exit 0 ;;
  *args=*)
    if [ "\$pid" = "$LOCK_HOLDER_PID" ]; then printf 'claude\n'; else printf 'bash\n'; fi
    exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"

  status=0
  out=$(run_shutdown "$home" "$root" "$fakebin") || status=$?
  drop_lock_holder

  expect_code 1 "$status" "a home owned by another live session must refuse the shutdown"
  assert_contains "$out" "SHUTDOWN REFUSED - ANOTHER LIVE SESSION OWNS THIS HOME" \
    "the refusal did not name its cause"
  assert_absent "$home/state/.clean-shutdown" \
    "a refused shutdown must not write a record for another session's fleet"

  pass "a home owned by another live session refuses the shutdown and records nothing"
}

test_clean_record_puts_the_home_at_rest_until_work_is_dispatched() {
  local rec root home fakebin proj before after superseded
  rec=$(new_world at-rest)
  IFS='|' read -r root home fakebin proj <<EOF
$rec
EOF
  add_task "$home" "$proj" feat-alpha fm/feat-alpha push >/dev/null

  before=$(run_guard "$home" "$root" "$fakebin")
  assert_contains "$before" "WATCHER DOWN - SUPERVISION IS OFF" \
    "with work in flight and no watcher, supervision must be reported down"

  run_shutdown "$home" "$root" "$fakebin" >/dev/null || fail "the fixture shutdown was not clean"
  after=$(run_guard "$home" "$root" "$fakebin")
  [ -z "$after" ] || fail "a recorded clean shutdown must leave the home at rest, got: $after"

  # Dispatching work supersedes the record, so supervision is required again.
  add_task "$home" "$proj" new-delta fm/new-delta push >/dev/null
  superseded=$(run_guard "$home" "$root" "$fakebin")
  assert_contains "$superseded" "WATCHER DOWN - SUPERVISION IS OFF" \
    "work dispatched after a clean shutdown must supersede the record and require supervision again"

  pass "a clean record puts the home at rest until new work supersedes it"
}

test_a_not_clean_record_never_puts_the_home_at_rest() {
  local rec root home fakebin proj after
  rec=$(new_world not-clean-at-rest)
  IFS='|' read -r root home fakebin proj <<EOF
$rec
EOF
  add_task "$home" "$proj" fix-beta fm/fix-beta dirty >/dev/null

  run_shutdown "$home" "$root" "$fakebin" >/dev/null && fail "the fixture shutdown should not have been clean"
  assert_grep 'verdict=not-clean' "$home/state/.clean-shutdown" "the fixture record is not the not-clean one"

  # Only a CLEAN verdict is an at-rest state. A recorded shutdown that left work
  # unsafe must leave supervision required, or the honesty of the record would
  # buy silence it never earned.
  after=$(run_guard "$home" "$root" "$fakebin")
  assert_contains "$after" "WATCHER DOWN - SUPERVISION IS OFF" \
    "a not-clean record silenced the supervision alarm"

  pass "a not-clean record never puts the home at rest"
}

test_clean_shutdown_records_stops_and_tears_nothing_down
test_dirty_and_unpushed_are_recorded_not_clean
test_working_worker_blocks_a_clean_shutdown
test_refuses_when_another_live_session_owns_the_home
test_clean_record_puts_the_home_at_rest_until_work_is_dispatched
test_a_not_clean_record_never_puts_the_home_at_rest

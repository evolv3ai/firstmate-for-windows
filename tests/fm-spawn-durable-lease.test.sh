#!/usr/bin/env bash
# A worker's pooled worktree is held by the pool's durable lease under its task
# id, so the pool never hands it to another task while the first task's record
# stands, and cleanup is the one path that returns it.
#
# Before this, a launch took its slot with a process lease that ended with the
# launch process (any reboot ended it). The pool then treated a slot with no
# uncommitted files as free and handed it to the next task while the earlier
# record still named it, which left one folder recorded by two or three tasks.
#
# The pool here is a fake with real lease state: a slot is one linked worktree
# of the project under <pool>/<n>/project, a lease is the holder written beside
# it, `treehouse get --lease --lease-holder <holder>` leases the first slot no
# lease names and prints its path, a full pool refuses the way Treehouse does,
# and `treehouse return --force <path>` is the only thing that clears a lease.
# Nothing in it models a live process, which is the point: a lease has to hold
# with nothing running in the slot. The fake tmux pane starts in the project
# and reports whatever directory it was last told to enter.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-durable-lease)

make_lease_fakebin() {  # <dir>
  local fakebin
  fakebin=$(fm_fakebin "$1")
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
pool=${FM_FAKE_POOL:?FM_FAKE_POOL unset}
printf 'treehouse %s\n' "$*" >> "$pool/calls.log"
case "${1:-} ${2:-}" in
  'get --help')
    if [ -n "${FM_FAKE_POOL_NO_LEASE:-}" ]; then
      printf '%s\n' 'Usage: treehouse get [flags]'
    else
      printf '%s\n' 'Usage: treehouse get [--lease] [--lease-holder <holder>]'
    fi
    exit 0
    ;;
  'get --lease')
    if [ -n "${FM_FAKE_POOL_NO_LEASE:-}" ]; then
      printf '%s\n' 'Error: unknown flag: --lease' >&2
      exit 1
    fi
    [ "${3:-}" = --lease-holder ] && [ -n "${4:-}" ] || {
      printf '%s\n' 'fake pool: expected --lease-holder <holder>' >&2
      exit 1
    }
    if [ -n "${FM_FAKE_POOL_REPORT:-}" ]; then
      printf '%s\n' "$FM_FAKE_POOL_REPORT"
      exit 0
    fi
    total=0
    for slot in "$pool"/[0-9]*; do
      [ -d "$slot/project" ] || continue
      total=$((total + 1))
      [ ! -e "$slot/.lease" ] || continue
      printf '%s\n' "$4" > "$slot/.lease"
      printf '%s\n' "$slot/project"
      exit 0
    done
    printf 'all %s worktrees are in use or dirty (max_trees = %s)\n' "$total" "$total" >&2
    exit 1
    ;;
  'return --force')
    want=$(cd "${3:-}" 2>/dev/null && pwd -P) || exit 1
    for slot in "$pool"/[0-9]*; do
      [ "$(cd "$slot/project" 2>/dev/null && pwd -P)" = "$want" ] || continue
      rm -f "$slot/.lease"
      exit 0
    done
    printf 'worktree %s is not managed by treehouse\n' "${3:-}" >&2
    exit 1
    ;;
esac
exit 0
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
cwd_file=${FM_FAKE_PANE_CWD_FILE:?FM_FAKE_PANE_CWD_FILE unset}
case "$*" in
  *"#{pane_current_path}"*) cat "$cwd_file"; exit 0 ;;
esac
case "${1:-}" in
  send-keys)
    for arg in "$@"; do
      printf '%s\n' "$arg" >> "$cwd_file.sent"
      case "$arg" in
        "cd -- '"*"'")
          arg=${arg#"cd -- '"}
          printf '%s\n' "${arg%"'"}" > "$cwd_file"
          ;;
      esac
    done
    exit 0
    ;;
  display-message) printf 'firstmate\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/treehouse" "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" no-mistakes gh gh-axi
  printf '%s\n' "$fakebin"
}

# make_lease_world <name> <slots> builds a home, a project with an origin, and a
# pool of <slots> unleased slots, and leaves their paths in the globals below.
make_lease_world() {
  local name=$1 slots=$2 n
  WORLD="$TMP_ROOT/$name"
  HOME_DIR="$WORLD/home"
  PROJ_DIR="$WORLD/project"
  POOL_DIR="$WORLD/pool"
  PANE_CWD="$WORLD/pane-cwd"
  FAKEBIN_DIR=$(make_lease_fakebin "$WORLD/fake")
  fm_test_spawn_home "$HOME_DIR" codex
  fm_git_init_commit "$PROJ_DIR"
  fm_git_add_origin "$PROJ_DIR" "$PROJ_DIR.origin.git"
  mkdir -p "$POOL_DIR"
  n=1
  while [ "$n" -le "$slots" ]; do
    mkdir -p "$POOL_DIR/$n"
    git -C "$PROJ_DIR" worktree add --quiet --detach "$POOL_DIR/$n/project"
    n=$((n + 1))
  done
  printf '{"worktrees":[]}\n' > "$POOL_DIR/treehouse-state.json"
  : > "$POOL_DIR/calls.log"
  (cd "$PROJ_DIR" && pwd -P) > "$PANE_CWD"
  : > "$PANE_CWD.sent"
}

lease_env() {  # <command...>
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" HOME="$WORLD/user-home" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_POOL="$POOL_DIR" FM_FAKE_PANE_CWD_FILE="$PANE_CWD" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$@" 2>&1
}

run_lease_spawn() {  # <id>
  mkdir -p "$WORLD/user-home"
  fm_test_spawn_brief "$HOME_DIR" "$1" "Exercise the durable worktree lease for $1."
  (cd "$PROJ_DIR" && pwd -P) > "$PANE_CWD"
  lease_env "$SPAWN" "$1" "$PROJ_DIR" --mode no-mistakes --yolo off
}

slot_path() {  # <n>
  (cd "$POOL_DIR/$1/project" && pwd -P)
}

assert_slot_leased_by() {  # <n> <holder> <message>
  [ -f "$POOL_DIR/$1/.lease" ] || fail "$3: slot $1 carries no lease"
  [ "$(cat "$POOL_DIR/$1/.lease")" = "$2" ] \
    || fail "$3: slot $1 is leased by '$(cat "$POOL_DIR/$1/.lease")', expected '$2'"
}

# The regression itself. The first task's record stands and nothing is running
# in its slot - the state a finished, uncleaned task or any reboot leaves - and
# a second launch must be given a different slot. Cleanup of the first task is
# then what puts its slot back.
test_leased_slot_is_never_handed_to_another_task() {
  local first=lease-first-a1 second=lease-second-a2 out status
  make_lease_world two-tasks 2

  out=$(run_lease_spawn "$first")
  status=$?
  expect_code 0 "$status" "the first launch should succeed"$'\n'"$out"
  assert_grep "treehouse get --lease --lease-holder $first" "$POOL_DIR/calls.log" \
    "the launch did not lease its slot under the task id"
  assert_slot_leased_by 1 "$first" "after the first launch"
  assert_grep "worktree=$(slot_path 1)" "$HOME_DIR/state/$first.meta" \
    "the first task's record does not name the slot the pool leased to it"
  assert_grep "task=$first" "$POOL_DIR/1/.fm-slot-owner" \
    "the first task did not claim its leased slot"
  assert_grep "cd -- '$(slot_path 1)'" "$PANE_CWD.sent" \
    "the pane was not told to enter the leased slot"
  assert_no_grep "treehouse get" "$PANE_CWD.sent" \
    "the pool tool was typed into the pane instead of run by the launch"

  out=$(run_lease_spawn "$second")
  status=$?
  expect_code 0 "$status" "the second launch should succeed"$'\n'"$out"
  assert_slot_leased_by 1 "$first" "after the second launch"
  assert_slot_leased_by 2 "$second" "after the second launch"
  assert_grep "worktree=$(slot_path 2)" "$HOME_DIR/state/$second.meta" \
    "the second task was not given its own slot"
  assert_no_grep "worktree=$(slot_path 1)" "$HOME_DIR/state/$second.meta" \
    "the second task was handed the slot the first task's record still names"
  assert_grep "worktree=$(slot_path 1)" "$HOME_DIR/state/$first.meta" \
    "the first task's record no longer names its slot"
  pass "a slot leased to one task is never handed to another while its record stands"

  out=$(lease_env "$TEARDOWN" "$first" --force)
  status=$?
  expect_code 0 "$status" "cleanup of the first task should succeed"$'\n'"$out"
  assert_grep "treehouse return --force $(slot_path 1)" "$POOL_DIR/calls.log" \
    "cleanup did not return the first task's slot"
  [ ! -e "$POOL_DIR/1/.lease" ] || fail "cleanup left the first task's slot leased"
  [ ! -e "$POOL_DIR/1/.fm-slot-owner" ] || fail "cleanup left the first task's claim on a returned slot"
  [ ! -e "$HOME_DIR/state/$first.meta" ] || fail "cleanup left the first task's record"
  assert_slot_leased_by 2 "$second" "after cleaning up the first task"
  pass "cleanup returns a task's leased slot and leaves every other lease alone"
}

# A fresh launch over the same task's existing record takes a new slot and
# replaces the record, so no cleanup can return the earlier slot any more. It
# may hold the previous worker's unlanded work, so it stays leased and the
# launch says so, naming the slot and the command that releases it.
test_fresh_launch_over_a_record_reports_the_slot_it_leaves_leased() {
  local id=lease-again-e1 out status
  make_lease_world superseded 2

  out=$(run_lease_spawn "$id")
  status=$?
  expect_code 0 "$status" "the first launch should succeed"$'\n'"$out"
  out=$(run_lease_spawn "$id")
  status=$?
  expect_code 0 "$status" "a fresh launch over the task's own record should succeed"$'\n'"$out"
  assert_grep "worktree=$(slot_path 2)" "$HOME_DIR/state/$id.meta" \
    "the replacing launch did not record its own slot"
  assert_slot_leased_by 1 "$id" "after the replacing launch"
  assert_slot_leased_by 2 "$id" "after the replacing launch"
  assert_contains "$out" "earlier record named pool slot $(slot_path 1)" \
    "the launch did not report the slot its new record no longer names"
  assert_contains "$out" "treehouse return --force '$(slot_path 1)'" \
    "the report did not give the command that releases the earlier slot"
  assert_no_grep "treehouse return" "$POOL_DIR/calls.log" \
    "the launch returned a slot that may hold the previous worker's work"
  pass "a fresh launch over a task's own record reports the earlier slot it leaves leased"
}

# With every slot leased the pool refuses, and the launch must refuse with it
# rather than wait or take a slot some record still names.
test_full_pool_refuses_the_launch() {
  local id=lease-full-b1 out status
  make_lease_world full-pool 1
  printf 'an-uncleaned-task\n' > "$POOL_DIR/1/.lease"

  out=$(run_lease_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "a launch succeeded against a pool with no free slot"$'\n'"$out"
  assert_contains "$out" "could not lease a worktree for task $id" \
    "the refusal did not say the lease failed"
  assert_contains "$out" "cleaning up finished tasks" \
    "the refusal did not name cleanup as what frees a full pool"
  assert_slot_leased_by 1 an-uncleaned-task "after the refused launch"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a refused launch published a task record"
  assert_no_grep "treehouse return" "$POOL_DIR/calls.log" \
    "a launch that leased nothing returned a slot"
  pass "a full pool refuses the launch and leaves every lease as it was"
}

# A pool tool that predates the durable lease must be named as the cause, and
# the launch must not fall back to a slot the pool could hand to another task.
test_tool_without_the_lease_flags_refuses_the_launch() {
  local id=lease-oldtool-c1 out status
  make_lease_world old-tool 1

  out=$(FM_FAKE_POOL_NO_LEASE=1 run_lease_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "a launch succeeded with a pool tool that has no durable lease"$'\n'"$out"
  assert_contains "$out" "has no durable lease" \
    "the refusal did not name the missing durable lease"
  assert_contains "$out" "Upgrade treehouse" \
    "the refusal did not name the remedy"
  [ ! -e "$POOL_DIR/1/.lease" ] || fail "a refused launch left a slot leased"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a refused launch published a task record"
  assert_no_grep "treehouse get" "$PANE_CWD.sent" \
    "the launch fell back to typing the pool tool into the pane"
  pass "a pool tool without the lease flags refuses the launch and names the upgrade"
}

# A pool that reports a path which is not one of its slots - here the project
# checkout itself - must fail the isolation check, and the aborted launch must
# never point the forced return, which stops processes and resets the folder,
# at that checkout, nor suggest one. It names the path and the pool's status.
test_abort_never_force_returns_a_path_outside_the_pool() {
  local id=lease-notslot-f1 out status proj_real
  make_lease_world not-a-slot 1
  proj_real=$(cd "$PROJ_DIR" && pwd -P)

  out=$(FM_FAKE_POOL_REPORT="$proj_real" run_lease_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "a launch succeeded in the project checkout"$'\n'"$out"
  assert_contains "$out" "did not yield an isolated worktree" \
    "the launch was not refused by the isolation check"
  assert_no_grep "treehouse return" "$POOL_DIR/calls.log" \
    "the aborted launch force-returned a path that is not a pool slot"
  assert_contains "$out" "not a Treehouse pool slot" \
    "the abort did not say why it left the path alone"
  assert_contains "$out" "given $proj_real by treehouse get --lease" \
    "the abort did not name the path it left alone"
  assert_contains "$out" "inspect 'treehouse status'" \
    "the abort did not point at the pool's own status"
  assert_not_contains "$out" "treehouse return --force" \
    "the abort suggested a forced return on a path that is not a pool slot"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a refused launch published a task record"
  pass "an aborted launch never force-returns a path outside the pool"
}

# A record written before workers took the durable lease names a slot no lease
# holds. It needs no migration: its cleanup returns the slot exactly as before.
test_record_from_before_the_lease_still_cleans_up() {
  local id=lease-legacy-d1 out status
  make_lease_world legacy-record 1
  fm_write_meta "$HOME_DIR/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$(slot_path 1)" "project=$PROJ_DIR" "kind=scout"
  printf 'task=%s\nhome=%s\n' "$id" "$HOME_DIR" > "$POOL_DIR/1/.fm-slot-owner"

  out=$(lease_env "$TEARDOWN" "$id" --force)
  status=$?
  expect_code 0 "$status" "cleanup of a record from before the lease should succeed"$'\n'"$out"
  assert_grep "treehouse return --force $(slot_path 1)" "$POOL_DIR/calls.log" \
    "cleanup did not return the unleased slot"
  [ ! -e "$POOL_DIR/1/.fm-slot-owner" ] || fail "cleanup left the claim on a returned slot"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "cleanup left the record"
  pass "a record from before the durable lease cleans up with no migration"
}

test_leased_slot_is_never_handed_to_another_task
test_fresh_launch_over_a_record_reports_the_slot_it_leaves_leased
test_full_pool_refuses_the_launch
test_tool_without_the_lease_flags_refuses_the_launch
test_abort_never_force_returns_a_path_outside_the_pool
test_record_from_before_the_lease_still_cleans_up

echo "# all fm-spawn-durable-lease tests passed"

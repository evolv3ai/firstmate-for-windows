#!/usr/bin/env bash
# Live durable-lease scenario: real bin/fm-spawn.sh + bin/fm-teardown.sh on the
# Herdr backend in a guarded fm-lab-* session, with a real Treehouse pool
# (max_trees=2) in a disposable repo and a disposable marked lab home.
# Usage: live-durable-lease.sh <firstmate-root>
set -u
ROOT=$1
LAB_HELPER="$ROOT/bin/fm-herdr-lab.sh"
. "$ROOT/tests/herdr-test-safety.sh"
unset FM_GATE_REFUSE_BYPASS
herdr_forget_inherited_pane
unset NO_MISTAKES_GATE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
TMP=$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/fm-lease-live.XXXXXX")
LAB="$TMP/home"
PROJ="$TMP/project"
SESSION=$("$LAB_HELPER" name lease-live)
export HERDR_SESSION=$SESSION
LAB_READY=0
step() { printf '\n=== %s\n' "$*"; }
cleanup() {
  step "cleanup"
  for id in task-a task-b task-c; do
    [ -f "$LAB/state/$id.meta" ] && FM_HOME="$LAB" "$ROOT/bin/fm-teardown.sh" "$id" --force >/dev/null 2>&1
  done
  [ -d "$PROJ" ] && (cd "$PROJ" && treehouse status 2>/dev/null | sed 's/^/  pool: /')
  [ -d "$PROJ" ] && (cd "$PROJ" && treehouse destroy --force --all >/dev/null 2>&1)
  [ "$LAB_READY" = 1 ] && "$LAB_HELPER" teardown "$SESSION" && echo "lab session $SESSION torn down"
  rm -rf "$TMP"
}
trap cleanup EXIT

"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null || { echo "lab home create failed"; exit 1; }
mkdir -p "$LAB/data/task-a" "$LAB/data/task-b" "$LAB/data/task-c"
touch "$LAB/state/.last-watcher-beat"
printf 'off\n' > "$LAB/config/herdr-presentation-spaces"
for id in task-a task-b task-c; do
  printf '# Task\n## Captain'"'"'s intent\nLease fixture %s\n\n## Firstmate spec\nNothing.\n' "$id" > "$LAB/data/$id/brief.md"
done
mkdir -p "$PROJ"; git -C "$PROJ" init -q
printf 'max_trees = 2\nroot = "./"\n' > "$PROJ/treehouse.toml"
printf '.treehouse/\n' > "$PROJ/.gitignore"
printf 'fixture\n' > "$PROJ/README.md"
git -C "$PROJ" add -A && git -C "$PROJ" -c user.name=t -c user.email=t@example.invalid commit -qm init
git clone -q --bare "$PROJ" "$PROJ.origin.git"; git -C "$PROJ" remote add origin "file://$PROJ.origin.git"

"$LAB_HELPER" provision "$SESSION" || { echo "lab provision failed"; exit 1; }
LAB_READY=1
echo "lab session: $SESSION  treehouse: $(treehouse --version | head -1)"

spawn() { # id
  FM_SPAWN_NO_GUARD=1 FM_HOME="$LAB" "$ROOT/bin/fm-spawn.sh" "$1" "$PROJ" "sh -c 'while :; do sleep 60; done'" --mode no-mistakes --yolo off --backend herdr
}
wt_of() { grep '^worktree=' "$LAB/state/$1.meta" | cut -d= -f2-; }
pool() { (cd "$PROJ" && treehouse status 2>&1) | sed 's/^/  pool: /'; }
RESULT=0
check() { if eval "$2"; then echo "PASS: $1"; else echo "FAIL: $1"; RESULT=1; fi; }

step "S1 spawn task-a: worker takes its slot with a durable lease held by task-a"
spawn task-a > "$TMP/a.out" 2> "$TMP/a.err"; echo "exit=$?"; tail -3 "$TMP/a.err"
WA=$(wt_of task-a); echo "task-a worktree: $WA"
pool
check "task-a's slot is leased in Treehouse state" "(cd '$PROJ' && treehouse status 2>&1) | grep -i lease >/dev/null"
grep -E '^(herdr_pane_id|herdr_tab_id|herdr_workspace_id)=' "$LAB/state/task-a.meta"

step "S2 end task-a's worker process (pane closed, as at a reboot); record stays"
PANE=$(grep '^herdr_pane_id=' "$LAB/state/task-a.meta" | cut -d= -f2-)
"$LAB_HELPER" run "$SESSION" pane close "$PANE" >/dev/null 2>&1; echo "closed pane $PANE"
sleep 2
pool
check "task-a record still names its slot" "[ \"\$(wt_of task-a)\" = '$WA' ]"

step "S3 spawn task-b: pool must NOT hand task-a's slot on"
spawn task-b > "$TMP/b.out" 2> "$TMP/b.err"; echo "exit=$?"; tail -3 "$TMP/b.err"
WB=$(wt_of task-b); echo "task-b worktree: $WB"
pool
check "task-b got a different slot from finished task-a" "[ -n '$WB' ] && [ '$WB' != '$WA' ]"

step "S4 spawn task-c with pool full (max_trees=2, both leased): launch refused"
spawn task-c > "$TMP/c.out" 2> "$TMP/c.err"; CS=$?; echo "exit=$CS"; cat "$TMP/c.err" | tail -4
check "full pool refuses task-c" "[ $CS -ne 0 ] && [ ! -f '$LAB/state/task-c.meta' ]"
check "refusal names cleanup as the way to free slots" "grep -F 'cleaning up finished tasks' '$TMP/c.err' >/dev/null"
pool

step "S5 teardown task-a returns its slot; task-c then leases it"
FM_HOME="$LAB" "$ROOT/bin/fm-teardown.sh" task-a --force > "$TMP/td.out" 2> "$TMP/td.err"; echo "teardown exit=$?"; tail -3 "$TMP/td.err"; tail -3 "$TMP/td.out"
pool
spawn task-c > "$TMP/c2.out" 2> "$TMP/c2.err"; echo "exit=$?"; tail -3 "$TMP/c2.err"
WC=$(wt_of task-c 2>/dev/null); echo "task-c worktree: $WC"
check "task-c reuses the slot teardown returned" "[ '$WC' = '$WA' ]"
pool
echo; [ $RESULT = 0 ] && echo "OVERALL: PASS" || echo "OVERALL: FAIL"
exit $RESULT

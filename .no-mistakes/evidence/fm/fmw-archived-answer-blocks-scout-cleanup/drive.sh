#!/usr/bin/env bash
# Drives the real bin/fm-captain-hold.sh and bin/fm-teardown.sh from <code-root>
# against disposable FM homes with the real tasks-axi. Usage: drive.sh <code-root> <tmp-root>
set -u
ROOT=$1; TMP=$2
UNSET="-u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE"
mkdir -p "$TMP"
show() { printf '\n$ %s\n' "$*"; }
mkhome() {
  local home="$TMP/fm-lab.$1"
  "$ROOT/bin/fm-lab-home.sh" create "$home" >/dev/null || { echo "lab home create failed" >&2; exit 1; }
  mkdir -p "$home/fakebin"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  for t in tmux treehouse no-mistakes gh gh-axi; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$home/fakebin/$t"; chmod +x "$home/fakebin/$t"
  done
  printf '%s\n' "$home"
}
T() { local h=$1; shift; (cd "$h" && tasks-axi "$@"); }
C() { local h=$1; shift; show "fm-captain-hold.sh $*"
  env $UNSET PATH="$h/fakebin:$PATH" FM_HOME="$h" "$ROOT/bin/fm-captain-hold.sh" "$@" 2>&1; local rc=$?; echo "[exit $rc]"; return $rc; }
TD() { local h=$1 id=$2; show "fm-teardown.sh $id"
  env $UNSET PATH="$h/fakebin:$PATH" FM_HOME="$h" "$ROOT/bin/fm-teardown.sh" "$id" 2>&1; local rc=$?; echo "[exit $rc]"
  if [ -e "$h/state/$id.meta" ]; then echo "[record state/$id.meta: STILL PRESENT]"; else echo "[record state/$id.meta: removed]"; fi
  if [ -e "$h/data/$id" ]; then echo "[scratch data/$id: present: $(ls "$h/data/$id" | tr '\n' ' ')]"; else echo "[scratch data/$id: removed]"; fi; return $rc; }
scout() {  # <home> <id> <call>
  local h=$1 id=$2 call=$3
  mkdir -p "$h/data/$id"
  T "$h" add "$id" "Investigate $id" --kind scout --repo sample --start >/dev/null
  printf '%s\n' "window=firstmate:fm-$id" "worktree=$h/projects/missing-$id" "project=$h/projects/sample" \
    harness=codex kind=scout mode=scout "spawn_gen=fixture-$id" > "$h/state/$id.meta"
  printf 'done: report complete\n' > "$h/state/$id.status"
  printf '# Review\n\nOne captain choice remains.\n' > "$h/data/$id/report.md"
  C "$h" hold "$call" --title "Choose the option" --reason "captain choice pending" --repo sample --origin "$id" >/dev/null
  C "$h" complete "$id" "$call" >/dev/null
  show "grep decision $id.meta"; grep -E '^decision' "$h/state/$id.meta"
}
answer() { printf 'Captain chose option B.\n' > "$1/decision.txt"; C "$1" answer "$2" --decision-file "$1/decision.txt" | tail -3; }
retire() {  # close 11 newer tasks so done_keep=10 retention pushes the call out
  local h=$1 call=$2 i
  for i in 01 02 03 04 05 06 07 08 09 10 11; do
    T "$h" add "filler-$i" "Filler $i" --repo sample >/dev/null; T "$h" "done" "filler-$i" >/dev/null
  done
  T "$h" prune >/dev/null 2>&1
  show "tasks-axi show $call   (active backlog)"; T "$h" show "$call" 2>&1 | head -3
  show "archived row for $call"; grep -rn -A6 -- "- \[.\] $call - " "$h"/data/done-archive.md "$h"/cold 2>/dev/null | head -12
}

echo "================ S1: answered call, then retired by Done retention (default archive)"
h=$(mkhome s1); scout "$h" inv-one inv-one-call; answer "$h" inv-one-call; retire "$h" inv-one-call
C "$h" verify inv-one
C "$h" complete inv-one inv-one-call | tail -4
TD "$h" inv-one | tail -8

echo; echo "================ S2: archive relocated by [markdown] archive = cold/finished.md"
h=$(mkhome s2)
printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\narchive = "cold/finished.md"\ndone_keep = 10\n' > "$h/.tasks.toml"
scout "$h" inv-two inv-two-call; answer "$h" inv-two-call; retire "$h" inv-two-call
ls "$h/data/done-archive.md" 2>&1 | sed 's/^/[default archive] /'
C "$h" verify inv-two
TD "$h" inv-two | tail -5

echo; echo "================ S3 (adversarial): call closed with NO recorded answer, then archived"
h=$(mkhome s3); scout "$h" inv-three inv-three-call
T "$h" "done" inv-three-call >/dev/null; retire "$h" inv-three-call
C "$h" verify inv-three
TD "$h" inv-three | tail -6

echo; echo "================ S4 (adversarial): inventory names an id in neither backlog nor archive (prefix of a real archived id)"
h=$(mkhome s4); scout "$h" inv-four inv-four-call; answer "$h" inv-four-call; retire "$h" inv-four-call
printf 'decision_keys=inv-four-call,inv-four\n' >> "$h/state/inv-four.meta"
C "$h" verify inv-four
TD "$h" inv-four | tail -6

echo; echo "================ S5 (adversarial): archived answer, but a keyed status decision is still open"
h=$(mkhome s5); scout "$h" inv-five inv-five-call; answer "$h" inv-five-call; retire "$h" inv-five-call
printf 'needs-decision [key=route]: choose route north or route south\n' >> "$h/state/inv-five.status"
C "$h" verify inv-five
TD "$h" inv-five | tail -6

echo; echo "================ S6 (adversarial): archive tampered - answered row reopened as '- [ ]', and a newer unanswered closed row appended"
h=$(mkhome s6); scout "$h" inv-six inv-six-call; answer "$h" inv-six-call; retire "$h" inv-six-call
cp "$h/data/done-archive.md" "$h/archive.orig"
sed -i 's/^- \[x\] inv-six-call - /- [ ] inv-six-call - /' "$h/data/done-archive.md"
echo "-- 6a: row is unchecked in the archive"; C "$h" verify inv-six
cp "$h/archive.orig" "$h/data/done-archive.md"
printf '\n## Archived 2026-12-12\n\n- [x] inv-six-call - Choose the option (repo: sample)\n' >> "$h/data/done-archive.md"
echo "-- 6b: newest archived row for the id has no recorded answer"; C "$h" verify inv-six
cp "$h/archive.orig" "$h/data/done-archive.md"
echo "-- 6c: archive restored (control)"; C "$h" verify inv-six

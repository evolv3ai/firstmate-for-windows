#!/usr/bin/env bash
# Behavioral tests for bin/fm-procevent-orbit.sh and its Orbit helper
# bin/fm-orbit.mjs: whose comment counts as the captain's answer, that each is
# applied once, how it is routed to the captain-hold intake and back to the
# Orbit task, what a failure does, and what a Fleet Bearings page may show.
#
# Orbit is tests/orbit-fake-server.mjs on loopback; nothing here uses a network.
# The cases share no state, so they run side by side. Name some of them as
# arguments to run only those.
# shellcheck disable=SC2016 # the single-quoted $ signs belong to jq programs.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

ADAPTER="$ROOT/bin/fm-procevent-orbit.sh"
TMP_ROOT=$(fm_test_tmproot fm-procevent-orbit)
SERVERS="$TMP_ROOT/servers"
: > "$SERVERS"

stop_servers() {
  local pid
  while IFS= read -r pid; do kill "$pid" 2>/dev/null || true; done < "$SERVERS"
}
trap 'stop_servers; fm_test_cleanup' EXIT

# A path the native node process can open when it is read from a file.
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }

# A home with the fake Orbit beside it. Decision tasks: Q-1 closes fleet task
# q-one, Q-2 releases q-two.
new_home() {  # <name>; sets HOME_DIR and FAKE
  HOME_DIR="$TMP_ROOT/$1"
  FAKE="$HOME_DIR/fake"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/projects" "$FAKE"
  fm_test_track_procevent_home "$HOME_DIR" "$HOME_DIR/claims"
  cat > "$FAKE/db.json" <<'EOF'
{"tokens":["tasks-secret","docs-secret"],
 "statuses":[{"id":"st-human","name":"Ready for Human"},{"id":"st-agent","name":"Ready for Agent"},{"id":"st-done","name":"Done"}],
 "tasks":{"Q-1":{"id":"t1","project_id":"p","status_id":"st-human","version":1},
          "Q-2":{"id":"t2","project_id":"p","status_id":"st-human","version":1}},
 "comments":{},
 "docs":{"page-a":{"version":1,"markdown":"old"}}}
EOF
  printf 'process.stdout.write(process.argv[2] + "\\n")\n' > "$FAKE/token.cjs"
  node "$ROOT/tests/orbit-fake-server.mjs" "$FAKE" >/dev/null 2>"$FAKE/server.err" &
  printf '%s\n' "$!" >> "$SERVERS"
  local tries=0
  while [ ! -s "$FAKE/port" ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 200 ] || fail "the fake Orbit did not start: $(cat "$FAKE/server.err")"
    sleep 0.1
  done
  jq -n --arg port "$(cat "$FAKE/port")" --arg token "$(native "$FAKE/token.cjs")" '
    {schema:"fm-orbit.v1", endpoint:("http://127.0.0.1:" + $port + "/mcp"),
     workspaces:[{name:"main", captain_user_id:"user-captain", token_command:["node",$token,"tasks-secret"],
       decisions:[{task:"Q-1",fleet_task:"q-one",on_answer:"done"},{task:"Q-2",fleet_task:"q-two",on_answer:"release"}]}]}
  ' > "$HOME_DIR/config/orbit.json"
}

edit_json() {  # <file> <jq args...>
  local file=$1
  shift
  jq "$@" "$file" > "$file.new" && mv -f "$file.new" "$file"
}
edit_db() { edit_json "$FAKE/db.json" "$@"; }
edit_config() { edit_json "$HOME_DIR/config/orbit.json" "$@"; }

comment() {  # <task> <id> <body> [author] [service-account]
  edit_db --arg task "$1" --arg id "$2" --arg body "$3" --arg author "${4:-user-captain}" --arg svc "${5:-}" '
    .comments[$task] |= . + [{id:$id, author_id:$author, body:$body,
      created_at:(1767225600 + (. // [] | length) | todate),
      author_service_account:(if $svc == "" then null else {id:$svc,name:$svc} end)}]'
}

in_home() {
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_PROCEVENT_CLAIM_ROOT="$HOME_DIR/claims" "$@"
}
orbit() {  # <command> [options...]
  local command=$1
  shift
  node "$ROOT/bin/fm-orbit.mjs" "$command" --config "$HOME_DIR/config/orbit.json" --state "$HOME_DIR/state/orbit" "$@"
}
intake() {  # <key> <status> <detail>
  printf '%s\n' "$3" > "$HOME_DIR/detail"
  orbit intake-result --key "$1" --status "$2" --detail-file "$HOME_DIR/detail"
}
state_is() {  # <jq filter> <message>
  jq -e "$1" "$HOME_DIR/state/orbit/state.json" >/dev/null || fail "$2: $(cat "$HOME_DIR/state/orbit/state.json")"
}
db_is() {  # <jq filter> <message>
  jq -e "$1" "$FAKE/db.json" >/dev/null || fail "$2: $(cat "$FAKE/db.json")"
}
calls() { grep -c " $1 " "$FAKE/calls.log" 2>/dev/null || true; }

case_only_the_captain_counts() {
  local work exact
  new_home authors
  comment Q-1 c-svc "a" user-captain svc-1
  comment Q-1 c-other "b" user-other
  comment Q-1 c-signed $'go with b\n\nWritten by Some Agent.'
  work=$(orbit collect)
  assert_equals "" "$work" "a service account, another person or a signed comment became an answer"
  state_is '[.events[] | .kind] == ["needs-handling"] and (.events[0].words | startswith("go with b"))' \
    "only the comment signed under the captain's own key should reach firstmate"
  exact=$'  a, but  *only* `x`\r\nand "y" \\ z\ttab'
  comment Q-1 c-real "$exact"
  work=$(orbit collect)
  assert_equals $'c-real\tanswer\tq-one\t-' "$work" "the captain's comment was not routed to its fleet task"
  printf '%s' "$exact" | cmp -s - "$HOME_DIR/state/orbit/answers/c-real.txt" || fail "the answer is not the comment's exact words"
  assert_equals "$work" "$(orbit collect)" "a second read changed the waiting answer"
  edit_db '.comments["Q-2"] = [{id:"c-odd", author_id:"user-captain", body:"b"}]'
  orbit collect >/dev/null
  orbit collect >/dev/null
  state_is '(.items | length) == 1 and ([.events[] | select(.kind == "failure" and .scope == "task:main/Q-2")] | length) == 1' \
    "a comment without author_service_account must be a reported fault, never an answer"
  pass "only an unsigned comment by the captain's own user is an answer, in its exact words"
}

case_batches_and_deferrals() {
  local work
  new_home batches
  edit_config '.workspaces[0].decisions += [range(3;11) | {task:"Q-\(.)", fleet_task:"q-\(.)", on_answer:"done"}]'
  edit_db '.sse = true | reduce range(3;11) as $n (.; .tasks["Q-\($n)"] = {id:"t\($n)",project_id:"p",status_id:"st-human",version:1})'
  comment Q-1 c1 "a"
  comment Q-1 c2 "actually b"
  comment Q-2 c3 "release it"
  comment Q-3 c4 "Later 2999-01-31"
  comment Q-4 c5 "later"
  comment Q-5 c6 "later 2001-01-01"
  comment Q-6 c7 "later 2999-02-31"
  comment Q-7 c8 " Reconcile "
  comment Q-8 c9 "later 2999-01-31"
  comment Q-8 c10 "or maybe a"
  comment Q-9 c12 "reconcile"
  comment Q-9 c13 "I think that PR already merged"
  comment Q-10 c14 "What does option b cost per month? I lean to it."
  work=$(orbit collect)
  assert_equals $'c1\tanswer\tq-one\t-\nc3\trelease\tq-two\t-\nc4\tdefer\tq-3\t2999-01-31' "$work" "answers were routed wrongly"
  assert_equals $'a\n\nactually b' "$(cat "$HOME_DIR/state/orbit/answers/c1.txt")" "two new comments are one answer, in order"
  state_is '[.events[] | select(.kind == "needs-handling") | .task] == ["Q-4","Q-5","Q-6","Q-7","Q-8","Q-9","Q-10"]' \
    "an unclear later, a reconcile request or a question must go to firstmate"
  state_is '.events[-1].words == "What does option b cost per month? I lean to it."' "a question must carry its exact words"
  db_is '.tasks["Q-10"].status_id == "st-human"' "a question moved its Orbit task"
  comment Q-10 c15 "b"
  assert_contains "$(orbit collect)" $'c15\tanswer\tq-10\t-' "the answer after a question was not taken"
  intake c1 0 ok
  comment Q-1 c11 "one more thing"
  orbit collect >/dev/null
  state_is '(.comments | has("c11") | not)' "a comment was taken while the earlier answer was still being settled"
  orbit settle
  orbit collect >/dev/null
  state_is '.events[-1] | .kind == "needs-handling" and .words == "one more thing"' \
    "a comment after the decision was recorded must go to firstmate, not to the intake"
  pass "several comments make one answer, and only a clear date defers"
}

case_reply_then_move() {
  new_home settle
  comment Q-1 c1 "a"
  comment Q-2 c2 "go"
  orbit collect >/dev/null
  intake c1 0 ok
  intake c2 0 ok
  printf 'refuse-reply\n' > "$FAKE/mode"
  orbit settle
  assert_equals 0 "$(calls update_task)" "a task was moved although its reply failed"
  printf 'lost-reply\n' > "$FAKE/mode"
  orbit settle
  printf 'refuse-move\n' > "$FAKE/mode"
  orbit settle
  rm -f "$FAKE/mode"
  # A directory in its place makes the finished words file impossible to delete.
  rm -f "$HOME_DIR/state/orbit/answers/c1.txt"
  mkdir "$HOME_DIR/state/orbit/answers/c1.txt"
  orbit settle || fail "a words file that cannot be deleted stopped the cycle"
  orbit settle
  db_is '.tasks["Q-1"].status_id == "st-done" and .tasks["Q-2"].status_id == "st-agent"' "the tasks did not reach Done and Ready for Agent"
  db_is '[.comments[] | map(select(.author_service_account != null)) | length] == [1,1]' "a reply was lost or posted twice"
  db_is '[.comments[][] | select(.author_service_account != null) | .body | endswith("\nWritten by firstmate.")] | all' "a reply is not signed"
  grep -n 'create_comment.*Q-1' "$FAKE/calls.log" | head -n 1 | cut -d: -f1 > "$HOME_DIR/first-reply"
  grep -n 'update_task.*Q-1' "$FAKE/calls.log" | head -n 1 | cut -d: -f1 > "$HOME_DIR/first-move"
  [ "$(cat "$HOME_DIR/first-reply")" -lt "$(cat "$HOME_DIR/first-move")" ] || fail "the status changed before the reply"
  state_is '.items == {} and ([.events[] | select(.kind == "answer-recorded")] | length) == 2' "settled answers were not cleared"
  state_is '[.events[] | select(.kind == "failure")] | length == 2' "a task that cannot be settled must be announced once"
  pass "the reply comes first, exactly once, then the status"
}

case_refused_and_interrupted_intake() {
  new_home intake
  comment Q-1 c1 "a"
  comment Q-2 c2 "b"
  orbit collect >/dev/null
  intake c1 1 "task q-one is not held for the captain"
  intake c2 124 "read bound"
  assert_equals $'c2\trelease\tq-two\t-' "$(orbit collect)" "an interrupted answer must be retried and a refused one must not"
  assert_equals b "$(cat "$HOME_DIR/state/orbit/answers/c2.txt")" "the retry changed the words"
  intake c2 124 "read bound"
  intake c2 124 "read bound"
  state_is '[.events[] | .kind] == ["needs-handling","failure"]' "each fault must be announced exactly once"
  state_is '.events[0] | .words == "a" and (.detail | contains("not held for the captain"))' "a refusal must carry the words and the reason"
  orbit settle
  assert_equals 0 "$(calls create_comment)" "Orbit was told an unrecorded answer was recorded"
  pass "a refused answer is handed over with its words, and an interrupted one is retried"
}

case_outages() {
  local out
  new_home outage
  comment Q-1 c1 "a"
  printf 'down\n' > "$FAKE/mode"
  orbit collect >/dev/null
  state_is '.events == []' "one failed cycle is not news yet"
  orbit collect >/dev/null
  orbit collect >/dev/null
  state_is '[.events[] | .scope] == ["workspace:main"]' "an outage must be announced once"
  rm -f "$FAKE/mode"
  assert_equals $'c1\tanswer\tq-one\t-' "$(orbit collect)" "the answer was lost in the outage"
  state_is '.failures == {}' "a recovered outage is still counted"
  edit_config '.workspaces[0].token_command = ["node","-e","console.log(\"leaky-secret\"); console.error(\"leaky-secret\"); process.exit(4)"]'
  orbit collect >/dev/null
  orbit collect >/dev/null
  state_is '.events[-1].detail | contains("token command failed (exit 4)")' "a failing token command was not announced"
  edit_config '.schema = "other"'
  orbit collect >/dev/null
  out=$(orbit collect)
  assert_equals $'c1\tanswer\tq-one\t-' "$out" "a broken configuration hid an answer already in hand"
  state_is '.events[-1].scope == "config"' "a broken configuration was not announced"
  ! grep -rqE 'tasks-secret|leaky-secret' "$HOME_DIR/state" || fail "a token reached the state directory"
  pass "an outage is announced once, loses nothing and leaks no token"
}

case_bearings_page() {
  local page
  new_home pages
  edit_config --arg token "$(native "$FAKE/token.cjs")" '
    .workspaces[0].bearings = {page_id:"page-a", token_command:["node",$token,"docs-secret"],
      projects:{"open-app":"show","private-app":"hide"},
      labels:{"priv-labelled":"Neutral title","mate/priv-mate":"Neutral mate title","id-labelled":"Neutral id title"}}
    | .workspaces[0].decisions += [{task:"Q-3",fleet_task:"q-aged",on_answer:"done"},{task:"Q-4",fleet_task:"q-dated",on_answer:"done"}]'
  cat > "$HOME_DIR/snapshot.json" <<'EOF'
{"schema":"fm-bearings.v1",
 "decisions_open":[{"id":"q-one","owner":"(main)","summary":"cut off: reason with details"},
                   {"id":"mate/q-one","owner":"mate","summary":"cut off"}],
 "in_flight":[{"id":"open-1","repo":"open-app","name":"Fix [the] import","state":"working","doing":"secret detail"},
              {"id":"priv-labelled","repo":"private-app","name":"Elm Street 12","state":"working"},
              {"id":"path-1","repo":"/home/x/projects/open-app","name":"Path row","state":"working"},
              {"id":"path-2","repo":"C:\\x\\projects\\private-app\\","name":"Birch Street 3","state":"paused"},
              {"id":"mate/path-3","repo":"/home/mate/projects/open-app","name":"Mate path row","state":"working"},
              {"id":"mate/priv-labelled","repo":"private-app","name":"Elm Street 13","state":"parked"},
              {"id":"mate/priv-mate","repo":"private-app","name":"Elm Street 14","state":"working"},
              {"id":"id-elm","repo":"open-app","name":"id-elm","state":"untitled"},
              {"id":"mate/id-oak","repo":"open-app","name":"mate/id-oak","state":"mate-untitled"},
              {"id":"mate/id-ash","repo":"open-app","name":"id-ash","state":"mate-bare"},
              {"id":"id-labelled","repo":"open-app","name":"id-labelled","state":"working"},
              {"id":"priv-bare","repo":"private-app","name":"Oak Street 9","state":"blocked"}],
 "gates":[{"id":"(return-catchup)","title":"notice","owner":"(main)"},
          {"id":"q-aged","title":"Old question","owner":"(main)"},
          {"id":"q-dated","title":"Parked question","owner":"(main)"},
          {"id":"q-aged","title":"Old mate question","owner":"mate"},
          {"id":"trust-1","title":"Trust matter","owner":"(main)"},
          {"id":"nobody-knows","title":"Unattributed matter","owner":"(main)"}],
 "landed":[{"id":"open-2","what":"Shipped thing","artifact":"https://example.com/pull/2","owner":"(main)"}],
 "projects":[{"id":"q-one","owner":"(main)","repo":"open-app","title":"Pick a colour","hold_bucket":"live"},
             {"id":"q-one","owner":"mate","repo":"open-app","title":"Mate question","hold_bucket":"live"},
             {"id":"q-aged","owner":"(main)","repo":"open-app","title":"Old question","hold_bucket":"aged"},
             {"id":"q-dated","owner":"(main)","repo":"open-app","title":"Parked question","hold_bucket":"dated"},
             {"id":"q-aged","owner":"mate","repo":"open-app","title":"Old mate question","hold_bucket":"aged"},
             {"id":"trust-1","owner":"(main)","repo":"trust-app","title":"Trust matter"},
             {"id":"open-2","owner":"(main)","repo":"open-app","title":"Shipped thing"}]}
EOF
  orbit pages --snapshot "$HOME_DIR/snapshot.json"
  page=$(jq -r '.docs["page-a"].markdown' "$FAKE/db.json")
  assert_contains "$page" $'- **open-app** - Pick a colour - answer by commenting on Q-1\n- **open-app** - Mate question\n- **open-app** - Old question - answer by commenting on Q-3\n\n' \
    "the open decisions are wrong: an aged one stays, and only this home's carry a pointer"
  assert_contains "$page" $'## Up next\n\n- **open-app** - Parked question\n- **open-app** - Old mate question\n\n' "the parked and secondmate holds are not up next"
  assert_contains "$page" '- **open-app** - Fix \[the\] import' "a listed project's title is missing or not escaped"
  assert_contains "$page" "- **private-app** - Neutral title - working" "a neutral label was not used"
  assert_contains "$page" "- **private-app** - Neutral mate title - working" "a secondmate's neutral label was not used"
  assert_contains "$page" "- **private-app** - (title withheld) - parked" "a secondmate's task took the label of this home's task"
  assert_contains "$page" "- **open-app** - Path row - working" "a project given as a path was not matched by its name"
  assert_contains "$page" "- **open-app** - Mate path row - working" "a secondmate's project given as a path was not matched by its name"
  assert_contains "$page" "- **private-app** - (title withheld) - paused" "a hidden project given as a Windows path was not matched by its name"
  assert_contains "$page" "- **private-app** - (title withheld) - blocked" "a hidden project's row is missing"
  assert_contains "$page" "- **open-app** - (title withheld) - untitled" "a task without a title is not shown as untitled"
  assert_contains "$page" "- **open-app** - (title withheld) - mate-untitled" "a secondmate's task without a title is not shown as untitled"
  assert_contains "$page" "- **open-app** - (title withheld) - mate-bare" "a secondmate's task named by its bare id is not shown as untitled"
  assert_contains "$page" "- **open-app** - Neutral id title - working" "a label did not replace a task id"
  assert_contains "$page" "- **open-app** - Shipped thing - https://example.com/pull/2" "finished work is missing"
  assert_contains "$page" "2 more items belong to projects this page does not list." "unlisted work must be counted"
  for leak in "Street" "Trust" "trust" "Unattributed" "projects/" "secret detail" "reason with" "old" "priv-" "id-"; do
    assert_not_contains "$page" "$leak" "the page shows something it must not"
  done
  orbit pages --snapshot "$HOME_DIR/snapshot.json"
  assert_equals 1 "$(calls update_doc)" "an unchanged page was written again"
  jq '.landed = []' "$HOME_DIR/snapshot.json" > "$HOME_DIR/changed.json"
  orbit pages --snapshot "$HOME_DIR/changed.json"
  assert_equals 2 "$(calls update_doc)" "a changed page was not rewritten"
  ! grep '^docs-secret ' "$FAKE/calls.log" | grep -qvE '^docs-secret (get_doc|update_doc) ' || fail "the docs token was used beyond docs"
  ! grep -q '^tasks-secret .*_doc ' "$FAKE/calls.log" || fail "the tasks token was used for docs"
  printf 'not json\n' > "$HOME_DIR/changed.json"
  orbit pages --snapshot "$HOME_DIR/changed.json"
  orbit snapshot-failed --status 1
  state_is '[.events[].scope] == ["snapshot"]' "a failing snapshot was not announced"
  pass "the bearings page lists only configured projects and withholds what it must"
}

# The real hold script and a real backlog, through the adapter's own cycle.
case_whole_cycle() {
  local out
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; return 0; }
  new_home cycle
  cp "$ROOT/.tasks.toml" "$HOME_DIR/.tasks.toml"
  # More newer work in another project than the snapshot shows by default.
  {
    printf '## In flight\n\n## Queued\n'
    for n in $(seq 1 21); do printf -- '- [ ] other-%s - Other work %s (repo: other) (kind: ship)\n' "$n" "$n"; done
    printf -- '- [ ] late-demo - Last in line (repo: demo) (kind: ship)\n\n## Done\n'
    for n in 1 2 3 4 5 6 7; do
      printf -- '- [x] shipped-%s - Other https://example.com/o/r/pull/%s (repo: other) (kind: ship) (merged 2026-07-1%s)\n' "$n" "$n" "$n"
    done
    printf -- '- [x] old-demo - Early delivery https://example.com/o/r/pull/9 (repo: demo) (kind: ship) (merged 2026-07-01)\n'
  } > "$HOME_DIR/data/backlog.md"
  edit_config --arg token "$(native "$FAKE/token.cjs")" '
    .workspaces[0].decisions += [{task:"Q-3",fleet_task:"q-three",on_answer:"done"},{task:"Q-4",fleet_task:"q-four",on_answer:"done"}]
    | .workspaces[0].bearings = {page_id:"page-a", token_command:["node",$token,"docs-secret"], projects:{demo:"show"}}'
  edit_db '.tasks["Q-3"] = {id:"t3",project_id:"p",status_id:"st-human",version:1} | .tasks["Q-4"] = {id:"t4",project_id:"p",status_id:"st-human",version:1}'
  for id in q-one q-two q-three; do
    in_home "$ROOT/bin/fm-captain-hold.sh" hold "$id" --title "Title of $id" --reason 'which: "a" or b' --repo demo >/dev/null \
      || fail "could not hold $id"
  done
  comment Q-1 c1 "a, the first one"
  comment Q-2 c2 "go ahead"
  comment Q-3 c3 "later 2999-01-31"
  comment Q-4 c4 "a"
  out=$(in_home "$ADAPTER" once) || fail "the cycle failed"
  printf '%s\n' "$out" > "$HOME_DIR/result"
  assert_equals attention "$(in_home "$ADAPTER" classify "$HOME_DIR/result")" "a refused answer must ask for attention: $out"
  assert_contains "$out" 'a, the first one' "the notification does not carry the captain's words"
  assert_contains "$out" 'task q-four is absent' "the refusal of an unheld task was not announced"
  out=$(in_home "$ROOT/bin/fm-tasks-axi.sh" show q-one --full)
  assert_contains "$out" "state: done" "the answered question is still open"
  assert_contains "$out" "a, the first one" "the exact words were not recorded"
  out=$(in_home "$ROOT/bin/fm-tasks-axi.sh" show q-two --full)
  assert_contains "$out" "held: no" "the released work is still held"
  assert_contains "$out" "state: queued" "the released work was closed"
  out=$(in_home "$ROOT/bin/fm-tasks-axi.sh" show q-three --full)
  assert_contains "$out" "hold_until: 2999-01-31" "the deferral date was not stored"
  assert_contains "$out" 'which: \"a\" or b' "the deferral lost the reason"
  db_is '[.tasks[].status_id] == ["st-done","st-agent","st-human","st-human"]' "the Orbit tasks are in the wrong status"
  db_is '.docs["page-a"].markdown | contains("Title of q-two") and contains("**demo**")' "the bearings page was not written from the snapshot"
  db_is '.docs["page-a"].markdown | contains("Last in line") and contains("Early delivery") and contains("28 more items belong")' \
    "another project's work crowded this page's own out"
  in_home "$ADAPTER" once >/dev/null
  assert_equals 3 "$(calls create_comment)" "a second cycle replied again"
  pass "one cycle records, releases, defers, replies and rewrites the page"
}

case_check_reports_a_wrong_task() {
  local out before
  new_home check
  edit_db '.labels = [{id:"l-other",name:"Other"},{id:"l-decision",name:"Decision"}]
    | .tasks["Q-1"] += {label_ids:["l-decision"], assignee_ids:["user-captain"]}
    | .tasks["Q-2"] += {label_ids:["l-decision"], assignee_ids:["user-captain"]}'
  out=$(in_home "$ADAPTER" check) || fail "correctly shaped decision tasks failed the check: $out"
  edit_db '.tasks["Q-1"].status_id = "st-agent" | .tasks["Q-2"] += {label_ids:["l-other"], assignee_ids:["user-other"]}'
  before=$(cat "$FAKE/db.json")
  ! out=$(in_home "$ADAPTER" check) || fail "a wrong decision task passed the check: $out"
  assert_contains "$out" "FAIL main Q-1: its status is Ready for Agent, not Ready for Human" "a wrong status was not reported"
  assert_contains "$out" "FAIL main Q-2: it does not have the label Decision; it is not assigned to the captain" "a wrong label or assignee was not reported"
  assert_equals "$before" "$(cat "$FAKE/db.json")" "the check changed Orbit"
  assert_absent "$HOME_DIR/state/orbit/state.json" "the check wrote state"
  pass "check reports a decision task with the wrong status, label or assignee and changes nothing"
}

case_process_event_source() {
  local out result
  new_home source
  out=$(in_home "$ADAPTER" arm --interval 2) || fail "arm failed"
  assert_contains "$out" "armed: orbit" "arm did not report the source"
  comment Q-1 c1 $'x\n\nWritten by Some Agent.'
  out=$(in_home "$ROOT/bin/fm-procevent.sh" start orbit 2>/dev/null)
  result=$(find "$HOME_DIR/state/procevent-inbox" -name 'orbit.*.result' | head -n 1)
  [ -n "$result" ] || fail "nothing was captured: $out"
  assert_equals attention "$(in_home "$ROOT/bin/fm-procevent.sh" classify "$result")" "the captured result is not classified"
  grep -q 'procevent orbit orbit' "$HOME_DIR/state/.wake-queue" || fail "firstmate was not woken"
  state_is '.events == []' "a captured notification would be repeated"
  in_home "$ROOT/bin/fm-procevent.sh" list | grep -q orbit || fail "the source did not stay registered for the next cycle"
  printf 'garbage\n' > "$HOME_DIR/state/orbit/state.json"
  in_home "$ROOT/bin/fm-procevent.sh" start orbit >/dev/null 2>&1
  grep -lq '^status: broken' "$HOME_DIR"/state/procevent-inbox/orbit.*.result || fail "an unreadable record was not reported"
  assert_absent "$HOME_DIR/state/procevent/orbit.source" "a broken source must retire instead of waking firstmate again and again"
  assert_equals garbage "$(cat "$HOME_DIR/state/orbit/state.json")" "the unreadable record was overwritten"
  pass "a cycle's result wakes firstmate once and the source keeps its registration"
}

case_unconfigured_home() {
  local pid
  HOME_DIR="$TMP_ROOT/bare"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config"
  ! in_home "$ADAPTER" arm >/dev/null 2>&1 || fail "arm accepted a home with no Orbit configuration"
  in_home "$ADAPTER" poll --interval 1 > "$HOME_DIR/out" 2>&1 &
  pid=$!
  sleep 3
  kill "$pid" 2>/dev/null || fail "poll stopped in a home with no Orbit configuration: $(cat "$HOME_DIR/out")"
  wait "$pid" 2>/dev/null || true
  [ ! -s "$HOME_DIR/out" ] || fail "poll said something in a home with no Orbit configuration"
  assert_absent "$HOME_DIR/state/orbit" "poll wrote state in a home with no Orbit configuration"
  pass "a home with no Orbit configuration is left alone"
}

CASES="only_the_captain_counts batches_and_deferrals reply_then_move refused_and_interrupted_intake outages
bearings_page whole_cycle check_reports_a_wrong_task process_event_source unconfigured_home"
[ "$#" -eq 0 ] || CASES="$*"
for name in $CASES; do
  ("case_$name") > "$TMP_ROOT/$name.out" 2>&1 &
  eval "pid_$name=$!"
done
failed=0
for name in $CASES; do
  eval "wait \"\$pid_$name\"" || failed=1
  cat "$TMP_ROOT/$name.out"
done
[ "$failed" -eq 0 ]

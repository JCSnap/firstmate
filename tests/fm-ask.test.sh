#!/usr/bin/env bash
# Behavior tests for the captain-ask ledger (bin/fm-ask.sh): every captain
# prompt opens an ask, and the ask stays in front of firstmate until it is
# linked to a durable outcome.
#
# Asks are opened through `fm-ask.sh open`, the call the dialog mirror's
# writer makes for each captain entry (tests/fm-host-mirror.test.sh drives the
# writer itself). The cases pin:
#   1. An unlinked ask surfaces in `list`, in the wake drain, and once in the
#      turn-end stop-check, which never blocks twice for the same ask.
#   2. A link closes the ask everywhere; a backlog link needs a real task, and
#      an unknown ask id links nothing.
#   3. A steer sent with bin/fm-send.sh --ask whose doorbell never reached the
#      worker keeps its ask open until the worker acknowledges the record, and
#      a later inbox cleanup cannot reopen it.
#   4. A secondmate request that later fails delivery reopens its ask.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ASK="$ROOT/bin/fm-ask.sh"
SEND="$ROOT/bin/fm-send.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-ask)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE TASKS_AXI_FILE TASKS_AXI_BACKEND

# A home with a stub tmux whose send-keys fails when FM_FAKE_TMUX_SEND_FAIL=1,
# so a doorbell can be made to miss the worker.
make_home() {  # <name> -> echoes the home
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/fakebin"
  cat > "$home/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  send-keys) [ "${FM_FAKE_TMUX_SEND_FAIL:-0}" = 1 ] && exit 1; exit 0 ;;
  display-message) for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) printf 'fm-t1\nfm-domain\n'; exit 0 ;;
esac
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$home/fakebin/sleep"
  chmod +x "$home/fakebin/tmux" "$home/fakebin/sleep"
  printf '%s\n' "$home"
}

in_home() {  # <home> <command...>
  local home=$1
  shift
  env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_SEND_SETTLE=0 "$@"
}

open_ask() {  # <home> <mirror-seq> <text>
  printf '%s' "$3" | in_home "$1" "$ASK" open --key main-1 --mirror-seq "$2"
}

test_unlinked_ask_surfaces_and_blocks_once() {
  local home out
  home=$(make_home surfaces)
  open_ask "$home" 1 "add a cost chart to the dashboard"
  open_ask "$home" 1 "add a cost chart to the dashboard"

  out=$(in_home "$home" "$ASK" list)
  assert_contains "$out" "UNLINKED ASKS" "an open ask must print the UNLINKED ASKS section"
  assert_contains "$out" "a1 [" "the ask must be listed by its id"
  assert_contains "$out" "add a cost chart to the dashboard" "the ask must carry the captain's words"
  assert_contains "$out" "bin/fm-ask.sh link <ask>" "the section must say how to link an ask"
  [ "$(printf '%s\n' "$out" | grep -c 'cost chart')" = 1 ] \
    || fail "the same mirror entry opened two asks: $out"

  out=$(in_home "$home" "$DRAIN")
  assert_contains "$out" "a1 [" "the wake drain must list the open ask"
  assert_contains "$out" "add a cost chart" "the wake drain must carry the ask's words"

  out=$(in_home "$home" "$ASK" stop-check)
  [ "$(printf '%s' "$out" | jq -r .decision)" = block ] \
    || fail "the turn that left an ask unlinked did not block: $out"
  assert_contains "$(printf '%s' "$out" | jq -r .reason)" "a1 [" "the block must name the unlinked ask"
  out=$(in_home "$home" "$ASK" stop-check)
  [ -z "$out" ] || fail "stop-check blocked twice for the same ask: $out"

  out=$(in_home "$home" "$ASK" list)
  assert_contains "$out" "a1 [" "an ask the stop-check already named must stay listed until linked"
  pass "fm-ask: an unlinked ask surfaces in list and the drain, and blocks one turn end only"
}

test_link_closes_the_ask() {
  local home out
  home=$(make_home links)
  open_ask "$home" 1 "what does the cost chart show"
  open_ask "$home" 2 "ship the cost chart"
  open_ask "$home" 3 "thanks"

  if in_home "$home" "$ASK" link a9 chat 2>"$home/err"; then
    fail "linking an unknown ask succeeded"
  fi
  assert_contains "$(cat "$home/err")" "no ask" "an unknown ask must be named in the refusal"

  in_home "$home" "$ASK" link a1,a3 chat "answered in chat" || fail "a chat link failed"
  out=$(in_home "$home" "$ASK" list)
  case "$out" in *"what does the cost chart"*|*thanks*) fail "a chat-linked ask is still listed: $out" ;; esac
  assert_contains "$out" "ship the cost chart" "an ask not yet linked must stay listed"

  if command -v tasks-axi >/dev/null 2>&1; then
    fm_test_tasks_toml "$home/.tasks.toml"
    printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
    if in_home "$home" "$ASK" link a2 backlog cost-chart 2>"$home/err"; then
      fail "a backlog link to a missing task succeeded"
    fi
    in_home "$home" "$ROOT/bin/fm-tasks-axi.sh" add cost-chart "Cost chart" >/dev/null || fail "filing the task failed"
    in_home "$home" "$ASK" link a2 backlog cost-chart || fail "a backlog link to a filed task failed"
  else
    in_home "$home" "$ASK" link 2 none || fail "a none link failed"
  fi
  out=$(in_home "$home" "$ASK" list)
  [ -z "$out" ] || fail "every ask is linked, yet list printed: $out"
  out=$(in_home "$home" "$DRAIN")
  case "$out" in *"UNLINKED ASKS"*) fail "the drain still listed a linked ask: $out" ;; esac
  out=$(in_home "$home" "$ASK" stop-check)
  [ -z "$out" ] || fail "stop-check blocked with every ask linked: $out"
  pass "fm-ask: a link closes the ask, and a backlog link needs a filed task"
}

test_undelivered_steer_keeps_the_ask_open() {
  local home out
  home=$(make_home undelivered)
  fm_write_meta "$home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude"
  open_ask "$home" 1 "tell the worker to add the cost chart"

  if in_home "$home" "$SEND" t1 --ask a7 "add the cost chart" 2>"$home/err"; then
    fail "a steer naming an unknown ask was sent"
  fi
  [ ! -e "$home/state/t1.inbox/001.msg" ] || fail "a steer naming an unknown ask was recorded"

  in_home "$home" FM_FAKE_TMUX_SEND_FAIL=1 "$SEND" t1 --ask a1 "add the cost chart" 2>"$home/err" \
    || fail "a steer whose doorbell failed was not sent: $(cat "$home/err")"
  assert_contains "$(cat "$home/err")" "watcher will re-ring" "the doorbell must have missed the worker"
  out=$(in_home "$home" "$ASK" list)
  assert_contains "$out" "steer to t1 not yet acknowledged" \
    "a steer the worker never acknowledged must keep its ask open with the reason"
  out=$(in_home "$home" "$ASK" stop-check)
  [ -z "$out" ] || fail "stop-check blocked on an ask already linked to a steer: $out"

  mkdir -p "$home/state/t1.inbox/handled"
  mv "$home/state/t1.inbox/001.msg" "$home/state/t1.inbox/handled/"
  out=$(in_home "$home" "$ASK" list)
  [ -z "$out" ] || fail "an acknowledged steer still kept its ask open: $out"
  rm -rf "$home/state/t1.inbox"
  out=$(in_home "$home" "$ASK" list)
  [ -z "$out" ] || fail "removing the inbox after the acknowledgement reopened the ask: $out"
  pass "fm-ask: a steer whose doorbell missed keeps its ask open until the worker acknowledges it"
}

test_failed_secondmate_request_reopens_the_ask() {
  local home out corr rec
  home=$(make_home secondmate)
  fm_write_secondmate_meta "$home/state/domain.meta" "$home" "sess:fm-domain"
  open_ask "$home" 1 "ask the domain mate for fleet health"

  in_home "$home" "$SEND" fm-domain --ask a1 "summarize fleet health" 2>"$home/err" \
    || fail "a secondmate steer failed: $(cat "$home/err")"
  out=$(in_home "$home" "$ASK" list)
  assert_contains "$out" "steer to domain not yet acknowledged" "an unread request must keep its ask open"

  mkdir -p "$home/state/domain.inbox/handled"
  mv "$home/state/domain.inbox/001.msg" "$home/state/domain.inbox/handled/"
  out=$(in_home "$home" "$ASK" list)
  [ -z "$out" ] || fail "a delivered and acknowledged request still kept its ask open: $out"

  corr=$(ls "$home/state/pending-replies")
  rec="$home/state/pending-replies/$corr"
  [ -f "$rec" ] || fail "the request left no pending-reply record"
  bash -c '. "$1"; fm_pending_reply_set "$2" phase recovery_failed' _ "$ROOT/bin/fm-pending-reply-lib.sh" "$rec" \
    || fail "marking the request's recovery failed did not work"
  out=$(in_home "$home" "$ASK" list)
  assert_contains "$out" "request to domain undelivered (recovery_failed)" \
    "a request whose delivery later failed must reopen its ask"
  pass "fm-ask: a secondmate request that later fails delivery reopens its ask"
}

test_unlinked_ask_surfaces_and_blocks_once
test_link_closes_the_ask
test_undelivered_steer_keeps_the_ask_open
test_failed_secondmate_request_reopens_the_ask

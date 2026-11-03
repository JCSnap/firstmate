#!/usr/bin/env bash
# tests/fm-wake-defer.test.sh - the deferral table (bin/fm-wake-defer-lib.sh):
# which main-only closes may wait for main's next real wake. Each case builds a
# real wake queue and status log, primes the real drain's presentation cursor
# where a case needs read history, and asks fm_wake_defer_verdict through the
# sourced library. The host behavior that keeps deferred rows durable is
# covered in tests/fm-supervision-host.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-defer-tests)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

NOW=$(date +%s)

# Mark every line now in the status log as already presented to main.
prime_cursor() {  # <state> <task>
  printf 'note: bootstrap cursor line\n' > "$1/$2.status"
  FM_STATE_OVERRIDE="$1" "$DRAIN" >/dev/null 2>&1 || fail "priming drain failed"
}

queue_row() {  # <state> <seq> <kind> <key> [epoch]
  printf '%s\t%s\t%s\t%s\t%s\n' "${5:-$NOW}" "$2" "$3" "$4" "$3: $1/$4" >> "$1/.wake-queue"
}

# Prints "<rc> <why>" for one verdict.
verdict() {  # <state> <reason> [bound]
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-wake-defer-lib.sh"
    fm_wake_defer_verdict "$2" "$3" "$4"
    printf "%s %s\n" "$?" "$FM_WAKE_DEFER_WHY"
  ' _ "$ROOT" "$2" "${3:-3600}" "$NOW"
}

expect_defer() {  # <state> <reason> <label>
  local out
  out=$(verdict "$1" "$2")
  case "$out" in 0\ *) pass "defers: $3" ;; *) fail "$3 must wait for main's next wake, got: $out" ;; esac
}

expect_wake() {  # <state> <reason> <label> [bound]
  local out
  out=$(verdict "$1" "$2" "${4:-3600}")
  case "$out" in 1\ *) pass "wakes main: $3" ;; *) fail "$3 must wake main now, got: $out" ;; esac
}

test_routine_status_lines_may_wait() {
  local state verb
  for verb in working paused resolved; do
    state="$(make_case "routine-$verb")/state"
    prime_cursor "$state" demo
    printf '%s [at=%s]: routine step\n' "$verb" "$NOW" >> "$state/demo.status"
    queue_row "$state" 1 signal demo.status
    expect_defer "$state" "signal: $state/demo.status" "an unread $verb line"
  done
}

test_captain_relevant_and_unknown_lines_wake_main() {
  local state line i=0
  for line in 'done: PR https://example.test/pull/1' 'needs-decision: which format?' \
    'blocked: stuck' 'failed: broke' 'captain-held: waiting' 'note: answer' 'plain prose with no verb'; do
    i=$((i + 1))
    state="$(make_case "wake-$i")/state"
    prime_cursor "$state" demo
    printf 'working [at=%s]: step\n%s\n' "$NOW" "$line" >> "$state/demo.status"
    queue_row "$state" 1 signal demo.status
    expect_wake "$state" "signal: $state/demo.status" "an unread '${line%%:*}' line behind a working line"
  done
}

test_turn_end_rows_may_wait_unless_their_log_has_news() {
  local state
  state="$(make_case turn-end-quiet)/state"
  prime_cursor "$state" demo
  queue_row "$state" 1 signal demo.turn-ended
  expect_defer "$state" "signal: $state/demo.turn-ended" "a bare turn end whose status log has nothing unread"

  state="$(make_case turn-end-no-log)/state"
  queue_row "$state" 1 signal demo.turn-ended
  expect_defer "$state" "signal: $state/demo.turn-ended" "a bare turn end for a task with no status log"

  state="$(make_case turn-end-news)/state"
  prime_cursor "$state" demo
  printf 'done [at=%s]: finished\n' "$NOW" >> "$state/demo.status"
  queue_row "$state" 1 signal demo.turn-ended
  expect_wake "$state" "signal: $state/demo.turn-ended" "a turn end whose status log has an unread done line"
}

test_non_signal_rows_wake_main() {
  local state kind
  for kind in stale check heartbeat; do
    state="$(make_case "row-$kind")/state"
    prime_cursor "$state" demo
    printf 'working [at=%s]: step\n' "$NOW" >> "$state/demo.status"
    queue_row "$state" 1 signal demo.status
    queue_row "$state" 2 "$kind" "other-$kind"
    expect_wake "$state" "signal: $state/demo.status" "a routine signal queued beside a $kind row"
  done
}

test_close_reason_decides_first() {
  local state reason
  state="$(make_case reasons)/state"
  prime_cursor "$state" demo
  printf 'working [at=%s]: step\n' "$NOW" >> "$state/demo.status"
  queue_row "$state" 1 signal demo.status
  expect_defer "$state" 'check: rearm-resurface' "a resurface over only routine rows"
  for reason in 'stale: fm-demo' 'heartbeat' 'check: tt.check.sh: merged' 'supervision-host: cycle boundary'; do
    expect_wake "$state" "$reason" "a '$reason' close even over only routine rows"
  done

  state="$(make_case empty-queue)/state"
  expect_defer "$state" 'check: rearm-resurface' "a resurface with nothing queued"
  expect_wake "$state" "signal: $state/demo.status" "a signal close with no queued row"
}

test_age_bound_and_off_switch() {
  local state
  state="$(make_case aged)/state"
  prime_cursor "$state" demo
  printf 'working [at=%s]: step\n' "$NOW" >> "$state/demo.status"
  queue_row "$state" 1 signal demo.status $((NOW - 600))
  expect_defer "$state" "signal: $state/demo.status" "a routine row younger than the bound"
  expect_wake "$state" "signal: $state/demo.status" "a routine row at the age bound" 600
  expect_wake "$state" "signal: $state/demo.status" "any close while deferral is off" 0
}

test_malformed_or_unreadable_input_wakes_main() {
  local state
  state="$(make_case malformed)/state"
  printf 'garbage row\n' > "$state/.wake-queue"
  expect_wake "$state" 'check: rearm-resurface' "a malformed queued row"

  state="$(make_case missing-log)/state"
  queue_row "$state" 1 signal demo.status
  expect_wake "$state" "signal: $state/demo.status" "a status row whose log is missing"

  state="$(make_case bad-key)/state"
  queue_row "$state" 1 signal '../escape.status'
  expect_wake "$state" 'check: rearm-resurface' "a signal row naming no valid task"
}

fm_test_run \
  test_routine_status_lines_may_wait \
  test_captain_relevant_and_unknown_lines_wake_main \
  test_turn_end_rows_may_wait_unless_their_log_has_news \
  test_non_signal_rows_wake_main \
  test_close_reason_decides_first \
  test_age_bound_and_off_switch \
  test_malformed_or_unreadable_input_wakes_main

#!/usr/bin/env bash
# fm-wake-defer-lib.sh - which main-only wakes may wait for main's next real
# wake instead of opening a main turn now. The attended supervision host
# (bin/fm-supervision-host.sh) consults it before it hands a main-only close to
# main; docs/supervision-host.md "Deferred routine wakes" owns the design.
#
# A deferred wake is never dropped. Its rows stay in the durable wake queue,
# untouched, so main's next drain presents them with whatever woke it. The
# host wakes main itself once the oldest queued row reaches the age bound.
#
# THE TABLE. This header and fm_wake_defer_verdict below are its one owner.
#
#   Close reason (first reason line)     Verdict
#   signal: ...                          decided by the queued rows
#   check: rearm-resurface               decided by the queued rows
#   any other close                      wake main now
#
#   Queued row                           Verdict
#   signal <task>.status                 may wait when every unread line in
#   signal <task>.turn-ended             the task's status log has a routine
#                                        verb; a turn-ended row whose task has
#                                        no status log may wait
#   stale, check, heartbeat              wake main now
#   any row at or past the age bound     wake main now
#   a malformed row or unreadable input  wake main now
#
# The routine verbs are working, the declared-wait verb (paused, or
# FM_CLASSIFY_PAUSED_VERB), and the resolve verb (resolved, or
# FM_CLASSIFY_RESOLVE_VERB). Every other unread line wakes main now, including
# done, needs-decision, blocked, failed, captain-held, PR-ready prose, an
# unknown verb, and a continuation line with no verb. "Unread" is the span past
# the drain's presentation cursor (status_presentation_cursor_offset in
# bin/fm-classify-lib.sh). A row whose log has nothing unread may wait: main
# already saw every line it holds. An empty queue under a rearm-resurface close
# may wait too, because nothing durable is pending.
# Captain outcomes the supervision session records are not in this table: they
# wake main through the host's branch-outcome exit, and routine outcomes never
# wake main.
#
# Usage (sourced; needs STATE, plus FM_WAKE_QUEUE from bin/fm-wake-lib.sh):
#   fm_wake_defer_verdict <first-reason-line> <age-bound-seconds> [<now>]
# Returns 0 when the close may wait and 1 when main must have it now. It sets
# FM_WAKE_DEFER_WHY to a one-line reason for the host log, and
# FM_WAKE_DEFER_OLDEST to the oldest queued row's epoch, or empty for an empty
# queue. An age bound that is not a positive integer disables deferral.

# shellcheck disable=SC2034 # FM_WAKE_DEFER_WHY and FM_WAKE_DEFER_OLDEST are output globals read by the supervision host.
if [ -z "${FM_WAKE_LIB_DIR:-}" ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "$d" && pwd)/fm-wake-lib.sh"
fi
_fm_wake_require_classify

FM_WAKE_DEFER_WHY=
FM_WAKE_DEFER_OLDEST=

# 0 when every unread line of the status log has a routine verb or nothing is
# unread. Sets FM_WAKE_DEFER_WHY when it returns 1.
_fm_wake_defer_status_routine() {  # <status-path> <missing-ok 0|1>
  local path=$1 missing_ok=$2 offset size line verb paused resolved
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    [ "$missing_ok" -eq 1 ] && return 0
    FM_WAKE_DEFER_WHY="${path##*/} is missing"
    return 1
  fi
  if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -r "$path" ]; then
    FM_WAKE_DEFER_WHY="${path##*/} is unreadable"
    return 1
  fi
  if ! offset=$(fm_wake_status_cursor_offset "$path"); then
    FM_WAKE_DEFER_WHY="${path##*/} has no readable presentation cursor"
    return 1
  fi
  size=$(LC_ALL=C wc -c < "$path" 2>/dev/null | tr -d ' ')
  case "$size" in ''|*[!0-9]*) FM_WAKE_DEFER_WHY="${path##*/} is unreadable"; return 1 ;; esac
  [ "$size" -gt "$offset" ] || return 0
  if ! fm_wake_unread_events "$path" 0 "$offset"; then
    FM_WAKE_DEFER_WHY="${path##*/} has unread bytes that could not be read as lines"
    return 1
  fi
  paused=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  resolved=${FM_CLASSIFY_RESOLVE_VERB:-resolved}
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    # A line with no colon has no verb: it is prose that may carry anything.
    case "$line" in *:*) ;; *) FM_WAKE_DEFER_WHY="${path##*/} has an unread line with no verb"; return 1 ;; esac
    status_line_verb "$line" verb
    case "$verb" in
      working|"$paused"|"$resolved") ;;
      *)
        FM_WAKE_DEFER_WHY="${path##*/} has an unread ${verb:-verbless} line"
        return 1
        ;;
    esac
  done <<EOF
$FM_WAKE_UNREAD_LINES
EOF
  return 0
}

fm_wake_defer_verdict() {  # <first-reason-line> <age-bound-seconds> [<now>]
  local reason=$1 bound=$2 now=${3:-} queue epoch seq kind key payload extra oldest=
  FM_WAKE_DEFER_WHY=
  FM_WAKE_DEFER_OLDEST=
  case "$bound" in ''|*[!0-9]*|0) FM_WAKE_DEFER_WHY="deferral is off"; return 1 ;; esac
  case "$reason" in
    signal:*|'check: rearm-resurface') ;;
    *) FM_WAKE_DEFER_WHY="this close is not deferrable"; return 1 ;;
  esac
  [ -n "$now" ] || now=$(date +%s)
  if [ -e "${FM_WAKE_QUEUE:-}" ] || [ -L "${FM_WAKE_QUEUE:-}" ]; then
    if [ -L "$FM_WAKE_QUEUE" ] || [ ! -f "$FM_WAKE_QUEUE" ] || ! queue=$(cat "$FM_WAKE_QUEUE" 2>/dev/null); then
      FM_WAKE_DEFER_WHY="the wake queue is unreadable"
      return 1
    fi
  else
    queue=
  fi
  if [ -z "$queue" ]; then
    case "$reason" in
      'check: rearm-resurface') FM_WAKE_DEFER_WHY="a resurface with nothing queued"; return 0 ;;
      *) FM_WAKE_DEFER_WHY="a signal with no queued row"; return 1 ;;
    esac
  fi
  while IFS=$(printf '\t') read -r epoch seq kind key payload extra; do
    [ -n "$epoch$seq$kind$key$payload$extra" ] || continue
    case "$epoch:$seq" in
      *[!0-9:]*|:*|*:) FM_WAKE_DEFER_WHY="a malformed queued row"; return 1 ;;
    esac
    if [ -z "$key" ] || [ -n "$extra" ]; then
      FM_WAKE_DEFER_WHY="a malformed queued row"
      return 1
    fi
    if [ $((now - epoch)) -ge "$bound" ]; then
      FM_WAKE_DEFER_WHY="row $seq has waited ${bound}s or longer"
      return 1
    fi
    if [ -z "$oldest" ] || [ "$epoch" -lt "$oldest" ]; then oldest=$epoch; fi
    case "$kind" in
      signal) ;;
      *) FM_WAKE_DEFER_WHY="row $seq is a $kind wake"; return 1 ;;
    esac
    if ! fm_wake_status_key_map "$key"; then
      FM_WAKE_DEFER_WHY="row $seq names no task status log"
      return 1
    fi
    if [ "$FM_WAKE_STATUS_HISTORICAL" = true ]; then
      _fm_wake_defer_status_routine "$STATE/$FM_WAKE_STATUS_KEY" 1 || return 1
    else
      _fm_wake_defer_status_routine "$STATE/$FM_WAKE_STATUS_KEY" 0 || return 1
    fi
  done <<EOF
$queue
EOF
  FM_WAKE_DEFER_OLDEST=$oldest
  FM_WAKE_DEFER_WHY="only routine rows are queued"
  return 0
}

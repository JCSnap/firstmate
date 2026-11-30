#!/usr/bin/env bash
# fm-ask.sh - the captain-ask ledger: every captain prompt is an open ask until
# firstmate links it to a durable outcome.
#
# WHY. An ask held only in conversation memory drops at compaction or session
# handover. The dialog mirror (bin/fm-host-mirror.sh) already records each
# captain prompt, and its writer opens one ask here for every captain entry it
# records. Nothing classifies prompts: a non-actionable ask costs one short
# close.
#
# LEDGER. $DATA/asks.jsonl, one JSON object per ask, rewritten whole and
# renamed into place under $STATE/.asks.lock:
#   {"id":N,"epoch":N,"key":"<main session>","mirror_seq":N,"text":"<excerpt>",
#    "link":null | {"kind":"backlog|hold|steer|chat|none","ref":"...","epoch":N,
#                   "record":"<inbox record>","corr":"<pending-reply id>","acked":bool}}
# Every ask that is not closed is kept, plus the newest 300 closed asks.
#
# OPEN AND CLOSED. An ask with no link is open. A link closes it, except a
# steer link, which closes only once delivery is proven:
#   - a local inbox record closes once the worker moved it into handled/
#     (bin/fm-task-inbox-lib.sh). The sighting is stored as acked, so a later
#     cleanup that removes the inbox cannot reopen the ask.
#   - a secondmate pending-reply correlation (bin/fm-pending-reply-lib.sh)
#     stays open while delivered_epoch is empty or the phase is
#     delivery_unknown, recovery_failed, recovery_unknown, or escalated. It is
#     read live on every listing, because a delivered request can still fail
#     its recovery later.
# bin/fm-send.sh --ask writes the steer link only after a durable enqueue, so
# a send that fails leaves the ask unlinked.
#
# GRACE: one turn. On Claude, the Stop hook (bin/fm-host-mirror.sh) runs
# stop-check when the turn that received an ask ends. It blocks once with the
# UNLINKED ASKS section for unlinked asks that no earlier stop-check named, and
# never blocks twice for the same ask. The turn is the deadline because
# firstmate decides what an ask is while answering it; a clock would either nag
# mid-work or let an ask slide past a compaction inside its window. The wake
# drain (bin/fm-wake-drain.sh), and through it the session-start digest and its
# compaction re-emit, list every open ask with no grace: they are the recovery
# view after context loss, and the only surface on a harness whose turn end
# cannot block.
#
# Usage:
#   fm-ask.sh link <ask>[,<ask>...] backlog|hold <task-id>
#   fm-ask.sh link <ask>[,<ask>...] chat|none [<note>]
#   fm-ask.sh link <ask>[,<ask>...] steer <task> [--record <path>] [--corr <id>]
#   fm-ask.sh exists <ask>[,<ask>...]
#   fm-ask.sh list
#   fm-ask.sh open --key <session> --mirror-seq <n>   (text on stdin)
#   fm-ask.sh stop-check
# <ask> is a ledger id such as a12 (or 12). backlog and hold refuse a task id
# that bin/fm-tasks-axi.sh show cannot find. A steer link is normally written
# by bin/fm-send.sh <task> --ask <ask> '<text>'. Linking an already linked ask
# replaces its link. link exits 0 when every ask was linked, 1 on a refusal;
# exists exits 0 when every named ask is in the ledger, else 1 naming the rest.
# list prints the UNLINKED ASKS section, or nothing when no ask is open.
# open is the mirror writer's call and prints nothing. stop-check prints one
# Claude block decision or nothing. open, list, and stop-check exit 0 even when
# the ledger cannot be read, so no caller is held up by it.
# shellcheck disable=SC2016 # single-quoted jq programs name jq variables
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

LEDGER="$DATA/asks.jsonl"
LOCK="$STATE/.asks.lock"
STOP_MARK="$STATE/.asks-stop-checked"
KEEP_CLOSED=300
EXCERPT=300

usage() {
  sed -n '/^# Usage:/,/^# <ask> is/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 2
}

case "${1:-}" in
  link|exists|list|open|stop-check) ;;
  -h|--help) sed -n '2,/^# shellcheck disable/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) usage ;;
esac
CMD=$1
shift

if ! command -v jq >/dev/null 2>&1 || [ ! -d "$STATE" ]; then
  case "$CMD" in link|exists) ;; *) exit 0 ;; esac
  echo "error: fm-ask needs jq and the home's state directory" >&2
  exit 1
fi

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"

umask 077

# Retention, applied on every write: every ask that is not closed survives,
# plus the newest closed ones.
RETAIN='def held: .link == null or (.link.kind == "steer" and (.link.acked | not)
    and (.link.record != "" or .link.corr != ""));
  (map(select(held)) + (map(select(held | not)) | .[-'"$KEEP_CLOSED"':])) | sort_by(.id)'

# Replace the ledger with the result of <jq filter> applied to its asks. The
# caller holds the lock. Extra arguments go to jq.
ledger_rewrite() {  # <filter> [jq args...]
  local filter=$1 tmp
  shift
  mkdir -p "$DATA" 2>/dev/null || return 1
  tmp=$(mktemp "$LEDGER.tmp.XXXXXX" 2>/dev/null) || return 1
  if { [ -f "$LEDGER" ] && cat "$LEDGER"; } 2>/dev/null | jq -cs "$@" "$filter | $RETAIN | .[]" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$LEDGER" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  return 1
}

age_of() {  # <epoch> -> 45s, 12m, 3h, 2d
  local d=$(( $(date +%s) - $1 ))
  [ "$d" -ge 0 ] || d=0
  if [ "$d" -lt 60 ]; then printf '%ss' "$d"
  elif [ "$d" -lt 3600 ]; then printf '%sm' $((d / 60))
  elif [ "$d" -lt 86400 ]; then printf '%sh' $((d / 3600))
  else printf '%sd' $((d / 86400))
  fi
}

# Why a steer-linked ask is still open, or nothing when its delivery is proven.
steer_open_reason() {  # <task> <record> <corr>
  local task=$1 record=$2 corr=$3 rec phase delivered base
  if [ -n "$record" ]; then
    base=${record##*/}
    if [ -f "$STATE/$task.inbox/$base" ]; then
      printf 'steer to %s not yet acknowledged' "$task"
      return 0
    fi
    printf 'steer to %s: record gone before its acknowledgement was seen' "$task"
    return 0
  fi
  [ -n "$corr" ] || return 0
  rec=$(fm_pending_reply_path "$STATE" "$corr")
  if [ ! -f "$rec" ]; then
    printf 'request to %s has no delivery record' "$task"
    return 0
  fi
  phase=$(fm_pending_reply_get "$rec" phase)
  delivered=$(fm_pending_reply_get "$rec" delivered_epoch)
  case "$phase" in
    delivery_unknown|recovery_failed|recovery_unknown|escalated)
      printf 'request to %s undelivered (%s)' "$task" "$phase"; return 0 ;;
  esac
  [ -n "$delivered" ] || printf 'request to %s not confirmed delivered' "$task"
}

# Print "<id> <epoch> <reason> <text>", separated by \037, for every open ask, oldest first.
# A record newly seen in handled/ is stored: as acked when the link has no
# correlation, else as a cleared record, so the request's phase is still read
# on later listings. The caller holds the lock.
open_asks() {
  local rows id epoch task record corr text reason acked='' cleared='' base
  [ -f "$LEDGER" ] || return 0
  rows=$(jq -r 'select(.link == null or (.link.kind == "steer" and (.link.acked | not)))
    | [.id, .epoch, (.link.task // ""), (.link.record // ""), (.link.corr // ""),
       (.link != null), (.text | gsub("[\u001f\n\r]+"; " "))] | map(tostring) | join("\u001f")' "$LEDGER" 2>/dev/null) || return 1
  while IFS=$'\037' read -r id epoch task record corr linked text; do
    [ -n "$id" ] || continue
    reason=
    if [ -n "$corr" ] && ! declare -F fm_pending_reply_get >/dev/null; then
      # shellcheck source=bin/fm-pending-reply-lib.sh
      . "$SCRIPT_DIR/fm-pending-reply-lib.sh"
    fi
    if [ "$linked" = true ]; then
      base=${record##*/}
      if [ -n "$record" ] && [ -f "$STATE/$task.inbox/handled/$base" ]; then
        if [ -n "$corr" ]; then
          cleared="$cleared${cleared:+,}$id"
        else
          acked="$acked${acked:+,}$id"
        fi
        record=
      fi
      reason=$(steer_open_reason "$task" "$record" "$corr")
      # A resolved request is final; store it so the ask leaves the ledger.
      if [ -z "$reason" ] && [ -z "$record" ] && [ -n "$corr" ] \
        && [ "$(fm_pending_reply_get "$(fm_pending_reply_path "$STATE" "$corr")" phase)" = resolved ]; then
        acked="$acked${acked:+,}$id"
      fi
      [ -n "$reason" ] || continue
    fi
    printf '%s\037%s\037%s\037%s\n' "$id" "$epoch" "$reason" "$text"
  done <<EOF
$rows
EOF
  [ -z "$acked$cleared" ] || ledger_rewrite \
    'def listed($l): (.id | tostring) as $i | ($l | split(",") | index($i)) != null;
    map(if listed($cleared) then .link.record = "" else . end
      | if listed($acks) then .link.acked = true else . end)' \
    --arg acks "$acked" --arg cleared "$cleared" || true
}

# The UNLINKED ASKS section for <rows> from open_asks: 160 characters per
# entry and 1200 in all, oldest first. It is kept small because the wake drain
# prints it inside the session-start re-emit, which must fit the hook output
# cap beside OPEN DECISIONS. Linking the shown asks brings the rest into view.
print_section() {  # <rows>
  local id epoch reason text line used=0 shown=0 omitted=0 output=''
  while IFS=$'\037' read -r id epoch reason text; do
    [ -n "$id" ] || continue
    line="a$id [$(age_of "$epoch") ago]${reason:+ $reason}: $text"
    fm_cap_line_var "$line" 159
    line=$FM_LINE_CAP_LINE
    if [ $((used + ${#line} + 1)) -gt 1200 ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + ${#line} + 1))
    shown=$((shown + 1))
  done <<EOF
$1
EOF
  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'UNLINKED ASKS (captain prompts not yet linked to a durable outcome):\n'
  printf '%s' "$output"
  [ "$omitted" -eq 0 ] || printf 'UNLINKED ASKS: %d more asks omitted; link the ones shown, then run bin/fm-ask.sh list.\n' "$omitted"
  printf 'UNLINKED ASKS: link each: bin/fm-ask.sh link <ask> backlog|hold <task-id>, or chat|none [note]; steer with bin/fm-send.sh <task> --ask <ask>.\n'
}

case "$CMD" in
  open)
    KEY='' SEQ=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --key) KEY=${2:-}; shift 2 || exit 0 ;;
        --mirror-seq) SEQ=${2:-}; shift 2 || exit 0 ;;
        *) exit 0 ;;
      esac
    done
    case "$SEQ" in ''|*[!0-9]*) exit 0 ;; esac
    # The captain's words reach jq through a file, never a process argument
    # (the dialog mirror's privacy rule).
    TEXT_FILE=$(mktemp "$STATE/.asks-text.XXXXXX" 2>/dev/null) || exit 0
    cat > "$TEXT_FILE" 2>/dev/null || true
    if fm_lock_acquire_wait "$LOCK"; then
      ledger_rewrite 'if any(.[]; .key == $key and .mirror_seq == $seq) then .
        else . + [{id: ((map(.id) | max // 0) + 1), epoch: $now, key: $key, mirror_seq: $seq,
          text: ($text | gsub("\\s+"; " ") | ltrimstr(" ") | .[0:$cap]), link: null}] end' \
        --arg key "$KEY" --argjson seq "$SEQ" --argjson now "$(date +%s)" \
        --rawfile text "$TEXT_FILE" --argjson cap "$EXCERPT" || true
      fm_lock_release "$LOCK"
    fi
    rm -f "$TEXT_FILE"
    exit 0
    ;;
  list)
    [ "$#" -eq 0 ] || usage
    [ -f "$LEDGER" ] || exit 0
    fm_lock_acquire_wait "$LOCK" || exit 0
    ROWS=$(open_asks) || ROWS=
    fm_lock_release "$LOCK"
    print_section "$ROWS"
    exit 0
    ;;
  stop-check)
    [ "$#" -eq 0 ] || usage
    [ -f "$LEDGER" ] || exit 0
    fm_lock_acquire_wait "$LOCK" || exit 0
    ROWS=$(open_asks) || ROWS=
    MAX=$(jq -s 'map(.id) | max // 0' "$LEDGER" 2>/dev/null) || MAX=0
    SEEN=0
    [ ! -f "$STOP_MARK" ] || read -r SEEN < "$STOP_MARK" 2>/dev/null || true
    case "$SEEN" in ''|*[!0-9]*) SEEN=0 ;; esac
    case "$MAX" in ''|*[!0-9]*) MAX=0 ;; esac
    # Only unlinked asks no earlier stop-check named; a steer awaiting delivery
    # is linked and stays in the drain's view instead.
    NEW=$(printf '%s\n' "$ROWS" | awk -F'\037' -v seen="$SEEN" '$1 > seen && $3 == ""')
    [ "$MAX" -le "$SEEN" ] || printf '%s\n' "$MAX" > "$STOP_MARK" 2>/dev/null || true
    fm_lock_release "$LOCK"
    [ -n "$NEW" ] || exit 0
    { printf 'fm-ask: this turn ended with a captain ask linked to nothing durable. Link each one before you stop, so it survives compaction.\n'
      print_section "$NEW"
    } | jq -Rsc '{decision: "block", reason: sub("\n$"; "")}'
    exit 0
    ;;
esac

# link <ask>[,<ask>...] <kind> [<ref>] [--record <path>] [--corr <id>]
# exists <ask>[,<ask>...]
if [ "$CMD" = exists ]; then
  [ "$#" -eq 1 ] || usage
  set -- "$1" exists
fi
[ "$#" -ge 2 ] || usage
ASKS=$1 KIND=$2
shift 2
REF='' RECORD='' CORR=''
case "$ASKS" in
  ''|,*|*,|*,,*) echo "error: '$ASKS' is not an ask id list such as a12 or a12,a13" >&2; exit 1 ;;
esac
IDS=
for one in $(printf '%s' "$ASKS" | tr ',' ' '); do
  case "${one#a}" in ''|*[!0-9]*) echo "error: '$ASKS' is not an ask id list such as a12 or a12,a13" >&2; exit 1 ;; esac
  IDS="$IDS${IDS:+,}${one#a}"
done
case "$KIND" in
  backlog|hold)
    [ "$#" -eq 1 ] || usage
    REF=$1
    if ! "$SCRIPT_DIR/fm-tasks-axi.sh" show "$REF" >/dev/null 2>&1; then
      echo "error: no backlog task '$REF' (bin/fm-tasks-axi.sh show found nothing); file it first, then link" >&2
      exit 1
    fi
    ;;
  chat|none)
    REF=$*
    ;;
  exists) [ "$#" -eq 0 ] || usage ;;
  steer)
    [ "$#" -ge 1 ] || usage
    REF=$1
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --record) RECORD=${2:-}; shift 2 || usage ;;
        --corr) CORR=${2:-}; shift 2 || usage ;;
        *) usage ;;
      esac
    done
    ;;
  *) usage ;;
esac

fm_lock_acquire_wait "$LOCK" || { echo "error: cannot lock $LOCK" >&2; exit 1; }
MISSING=$(jq -rs --arg ids "$IDS" '($ids | split(",") | map(tonumber)) - map(.id) | map("a\(.)") | join(" ")' \
  "$LEDGER" 2>/dev/null) || MISSING="$ASKS"
if [ -n "$MISSING" ]; then
  fm_lock_release "$LOCK"
  echo "error: no ask $MISSING in $LEDGER; nothing was linked" >&2
  exit 1
fi
if [ "$KIND" = exists ]; then
  fm_lock_release "$LOCK"
  exit 0
fi
if ! ledger_rewrite 'map(if (.id as $i | $ids | split(",") | map(tonumber) | index($i)) then
    .link = {kind: $kind, ref: $ref, epoch: $now, task: (if $kind == "steer" then $ref else "" end),
             record: $record, corr: $corr, acked: false}
  else . end)' \
  --arg ids "$IDS" --arg kind "$KIND" --arg ref "$REF" --argjson now "$(date +%s)" \
  --arg record "$RECORD" --arg corr "$CORR"; then
  fm_lock_release "$LOCK"
  echo "error: could not write $LEDGER; nothing was linked" >&2
  exit 1
fi
fm_lock_release "$LOCK"
exit 0

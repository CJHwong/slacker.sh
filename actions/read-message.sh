# shellcheck shell=bash
# shellcheck source-path=SCRIPTDIR
# help: read | one message in full thread context; --export pages a known thread
# actions/read-message.sh — read a message in full context.
# Resolves a permalink (or --channel/--ts) to a message. If it belongs to a
# thread, inlines the whole thread with target="true" on the linked message.
# --no-thread collapses to just that single message.
# Sourced by slacker.sh with the action args as "$@".

# The <error> for a message that is not where the link says. $1 ts, $2 channel,
# $3 the thread root that was searched (empty when none was known).
slacker_message_missing() {
  local missing_action="escalate" missing_next
  missing_next="The supplied thread root did not yield this reply. Do not retry with guessed roots; surface the missing message to the user."
  if [ -z "$3" ]; then
    missing_action="recover"
    missing_next="If you already know this reply's root timestamp, add thread_ts=<root-ts> to the same permalink and retry once, keeping its channel and reply timestamp. Otherwise stop and ask for the full reply permalink."
  fi
  slacker_error message_not_found "$missing_action" "message $1 not found in $2." "$missing_next"
}

slacker_read_message() {
  local arg
  for arg in "$@"; do
    if [ "$arg" = --export ]; then
      # shellcheck source=../lib/export.sh
      . "$SLACKER_ROOT/lib/export.sh"
      slacker_sh_export_page replies "$@"; return $?
    fi
  done
  local url="" chan="" ts="" with_thread=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --channel)    slacker_flag_value "$1" "$#" || return 1; chan="$2"; shift 2 ;;
      --ts)         slacker_flag_value "$1" "$#" || return 1; ts="$2"; shift 2 ;;
      --no-thread)  with_thread=0; shift ;;
      -*)           echo "read-message: unknown flag $1" >&2; return 1 ;;
      *)            url="$1"; shift ;;
    esac
  done

  local users_file channels_file chan_id msg_ts thread="" single_msg=""
  users_file=$(slacker_users_cache) || return 1
  channels_file=$(slacker_channels_cache) || return 1

  if [ -n "$url" ]; then
    local parsed
    parsed=$(slacker_parse_permalink "$url") || return 1
    chan_id=$(printf '%s' "$parsed" | cut -f1)
    msg_ts=$(printf '%s' "$parsed" | cut -f2)
    thread=$(printf '%s' "$parsed" | cut -f3)
  else
    if [ -z "$chan" ] || [ -z "$ts" ]; then
      echo "usage: slacker.sh read-message <permalink> | --channel <#ch|id> --ts <ts> [--no-thread]; export: read-message --export --channel <id> --ts <root-ts> --before <ts> [--cursor <cursor>] [--limit 1..200]" >&2
      return 1
    fi
    chan_id=$(slacker_resolve_channel "$chan" "$channels_file") || return 1
    msg_ts="$ts"
  fi

  # Find the thread root, if any.
  local root=""
  if [ -n "$thread" ] && [ "$thread" != "$msg_ts" ]; then
    root="$thread"                      # link points at a reply
  else
    # latest=ts (no oldest) is reliable; the zero-width latest==oldest window can
    # return empty. Take the newest message <= ts and confirm it IS the target.
    local hbody rc
    hbody=$(slacker_api conversations.history --data-urlencode "channel=$chan_id" \
      --data-urlencode "latest=$msg_ts" \
      --data-urlencode "inclusive=true" --data-urlencode "limit=1") || return 1
    single_msg=$(printf '%s' "$hbody" | jq -c --arg t "$msg_ts" '(.messages[0] | select(.ts == $t)) // empty')
    rc=$(printf '%s' "$single_msg" | jq -r '.reply_count // 0' 2>/dev/null); [ -n "$rc" ] || rc=0
    [ "$rc" -gt 0 ] && root="$msg_ts"
  fi

  # Threaded + thread wanted. The outer <message> is always the linked message;
  # the whole conversation is nested as context.
  #   root link  -> outer = root, nested thread = replies
  #   reply link -> outer = the reply, nested thread = full conversation (root + replies)
  if [ "$with_thread" -eq 1 ] && [ -n "$root" ]; then
    # A thread can be large; keep the conversation in files and pass via stdin/
    # --slurpfile so nothing big hits the command line (ARG_MAX-safe).
    local rdata convof trunc focus threadsf umap cmap
    rdata=$(slacker_fetch_replies "$chan_id" "$root" "${SLACKER_REPLY_CAP:-200}" "$msg_ts") || return 1
    convof=$(mktemp "${TMPDIR:-/tmp}/slacker_convo.XXXXXX")
    printf '%s' "$rdata" | jq -c '.messages' > "$convof"
    trunc=$(printf '%s' "$rdata" | jq -c 'if .truncated then [{slacker_more:true}] else [] end')
    focus=$(mktemp "${TMPDIR:-/tmp}/slacker_focus.XXXXXX")
    jq -c --arg t "$msg_ts" 'first(.[] | select(.ts == $t)) // empty' "$convof" > "$focus"
    [ -s "$focus" ] || { slacker_message_missing "$msg_ts" "$chan_id" "$root"; return 1; }
    # threads map {msg_ts: context}; context = whole convo (reply link) or replies (root link)
    threadsf=$(mktemp "${TMPDIR:-/tmp}/slacker_thr.XXXXXX")
    if [ "$msg_ts" = "$root" ]; then
      jq -c --arg t "$msg_ts" --arg r "$root" --argjson tr "$trunc" '{($t): ([.[] | select(.ts != $r)] + $tr)}' "$convof" > "$threadsf"
    else
      jq -c --arg t "$msg_ts" --argjson tr "$trunc" '{($t): (. + $tr)}' "$convof" > "$threadsf"
    fi
    umap=$(mktemp "${TMPDIR:-/tmp}/slacker_umap.XXXXXX")
    slacker_augment_users "$users_file" < "$convof" > "$umap"
    cmap=$(mktemp "${TMPDIR:-/tmp}/slacker_cmap.XXXXXX")
    slacker_augment_channels "$channels_file" < "$convof" > "$cmap"
    jq -rn -L "$SLACKER_ROOT/lib" 'include "render";
      ($users[0]) as $u | ($channels[0]) as $c | ($threads[0]) as $tmap |
      ($focus[0] | render_msg($u; $c; $tmap; $target))
    ' \
      --slurpfile users "$umap" \
      --slurpfile channels "$cmap" \
      --slurpfile threads "$threadsf" \
      --slurpfile focus "$focus" \
      --arg target "$msg_ts"
    rm -f "$umap" "$cmap" "$convof" "$threadsf" "$focus"
    return 0
  fi

  # Single message: standalone, --no-thread, or a reply with --no-thread.
  local msg="" umap cmap
  if [ -n "$single_msg" ]; then
    msg="$single_msg"
  elif [ -n "$thread" ]; then
    local rbody
    rbody=$(slacker_fetch_replies "$chan_id" "${root:-$thread}" 1 "$msg_ts") || return 1
    msg=$(printf '%s' "$rbody" | jq -c --arg t "$msg_ts" 'first(.messages[] | select(.ts == $t)) // empty')
  fi
  if [ -z "$msg" ] || [ "$msg" = "null" ]; then
    slacker_message_missing "$msg_ts" "$chan_id" "$thread"
    return 1
  fi

  umap=$(mktemp "${TMPDIR:-/tmp}/slacker_umap.XXXXXX")
  printf '%s' "$msg" | slacker_augment_users "$users_file" > "$umap"
  cmap=$(mktemp "${TMPDIR:-/tmp}/slacker_cmap.XXXXXX")
  printf '%s' "$msg" | slacker_augment_channels "$channels_file" > "$cmap"
  jq -rn -L "$SLACKER_ROOT/lib" 'include "render";
    ($users[0]) as $u | ($channels[0]) as $c |
    ($msg[0] | render_msg($u; $c; {}; ""))
  ' \
    --slurpfile users "$umap" \
    --slurpfile channels "$cmap" \
    --slurpfile msg <(printf '%s' "$msg")
  rm -f "$umap" "$cmap"
}

slacker_read_message "$@"

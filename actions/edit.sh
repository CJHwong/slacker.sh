# shellcheck shell=bash
# help: write | edit one of your messages
# actions/edit.sh — edit a message (own messages only).
# chat.update with markdown_text by default (--mrkdwn for raw Slack mrkdwn), or
# blocks + a text fallback when a signature is configured, so an edit preserves
# the footer instead of replacing the message without it.
# Sourced by slacker.sh with the action args as "$@".

slacker_edit() {
  local url="" chan="" ts="" text="" raw_mrkdwn="" plain_at="" endopts=""
  while [ $# -gt 0 ]; do
    if [ -z "$endopts" ]; then
      case "$1" in
        --)        endopts=1; shift; continue ;;
        --channel) slacker_flag_value "$1" "$#" || return 1; chan="$2"; shift 2; continue ;;
        --ts)      slacker_flag_value "$1" "$#" || return 1; ts="$2"; shift 2; continue ;;
        --mrkdwn)  raw_mrkdwn="true"; shift; continue ;;
        --plain-at) plain_at="true"; shift; continue ;;
        -*)        echo "edit: unknown flag $1 (use -- before text that starts with a dash)" >&2; return 1 ;;
      esac
    fi
    # Only the first permalink is the target, and only when --channel/--ts did not
    # name one. Any other URL is message text.
    if [ -z "$endopts$url$chan$ts" ]; then
      case "$1" in
        *[[:space:]]*) : ;;
        http*/archives/*) url="$1"; shift; continue ;;
      esac
    fi
    if [ -z "$text" ]; then text="$1"; else text="$text $1"; fi
    shift
  done
  if [ -z "$text" ]; then
    echo "usage: slacker.sh edit <permalink>|--channel <ch> --ts <ts> \"new text\" [--mrkdwn] [--plain-at]" >&2
    return 1
  fi

  slacker_check_mentions "$text" "$raw_mrkdwn" "$plain_at" || return 1

  local channels_file parsed cid mts perma
  channels_file=$(slacker_channels_cache) || return 1
  parsed=$(slacker_resolve_message "$url" "$chan" "$ts" "$channels_file") || return 1
  cid=$(printf '%s' "$parsed" | cut -f1); mts=$(printf '%s' "$parsed" | cut -f2)

  # Same body builder as send/schedule. chat.update REPLACES the message, so a
  # bare text field drops the blocks the original send wrote. That silently
  # removed the signature footer, which is the only marker of an agent-composed
  # message when the token posts as a real person.
  slacker_body_args "$text" "$raw_mrkdwn"
  slacker_api chat.update --data-urlencode "channel=$cid" --data-urlencode "ts=$mts" \
    "${SLACKER_SH_BODY_ARGS[@]}" >/dev/null || return 1
  perma=$(slacker_api chat.getPermalink --data-urlencode "channel=$cid" \
    --data-urlencode "message_ts=$mts" 3>/dev/null | jq -r '.permalink // ""') || perma=""

  jq -rn -L "$SLACKER_ROOT/lib" 'include "render";
    "<edited channel=\"" + attr($cid) + "\" ts=\"" + attr($ts) + "\" permalink=\"" + attr($perma) + "\"/>"
  ' --arg cid "$cid" --arg ts "$mts" --arg perma "$perma"
}

slacker_edit "$@"

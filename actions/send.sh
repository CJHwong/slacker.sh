# shellcheck shell=bash
# help: write | post a message, DM, or file
# actions/send.sh — post a message, optionally with file attachments.
# Text-only: chat.postMessage. With --file: the 3-step external upload flow
# (getUploadURLExternal -> POST bytes -> completeUploadExternal), where the
# message text becomes the upload's initial_comment.
# Sourced by slacker.sh with the action args as "$@".

# Resolve --thread (permalink or raw ts) to a thread_ts, echoed on stdout.
slacker_thread_ts() {
  local thread="$1"
  case "$thread" in
    http*) local parsed pt p2
           parsed=$(slacker_parse_permalink "$thread") || return 1
           pt=$(printf '%s' "$parsed" | cut -f3); p2=$(printf '%s' "$parsed" | cut -f2)
           printf '%s' "${pt:-$p2}" ;;
    *)     printf '%s' "$thread" ;;
  esac
}

slacker_send() {
  local channel="" text="" thread="" broadcast="" thread_ts="" no_unfurl="" raw_mrkdwn="" plain_at="" endopts=""
  local files=() with_users=()
  export SLACKER_SH_PARTIAL_NOTE=""
  SLACKER_SH_DM_CHANNEL="" SLACKER_SH_DM_AUDIENCE=null SLACKER_SH_DM_TYPE=""
  while [ $# -gt 0 ]; do
    if [ -z "$endopts" ]; then
      case "$1" in
        --)           endopts=1; shift; continue ;;
        --with)       slacker_flag_value "$1" "$#" || return 1; with_users+=("$2"); shift 2; continue ;;
        --thread)     slacker_flag_value "$1" "$#" || return 1; thread="$2"; shift 2; continue ;;
        --broadcast)  broadcast="true"; shift; continue ;;
        --no-unfurl)  no_unfurl="true"; shift; continue ;;
        --mrkdwn)     raw_mrkdwn="true"; shift; continue ;;
        --plain-at)   plain_at="true"; shift; continue ;;
        --file)       slacker_flag_value "$1" "$#" || return 1; files+=("$2"); shift 2; continue ;;
        -*)           echo "send: unknown flag $1 (use -- before text that starts with a dash)" >&2; return 1 ;;
      esac
    fi
    if [ -z "$channel" ]; then channel="$1"
    elif [ -z "$text" ]; then text="$1"
    else text="$text $1"; fi
    shift
  done
  if [ -z "$channel" ] || { [ -z "$text" ] && [ ${#files[@]} -eq 0 ]; }; then
    echo "usage: slacker.sh send <#ch|@user|id> <text> [--thread <permalink|ts>] [--broadcast] [--no-unfurl] [--mrkdwn] [--plain-at] [--file <path>]... [--with <@user|id|email>]..." >&2
    echo "  text is standard Markdown by default (**bold**, [label](url), - lists); Slack renders it." >&2
    echo "  --mrkdwn: treat text as raw Slack mrkdwn (*bold*, <url|label>) instead." >&2
    echo "  a plain @Name notifies nobody: write <@Uxxxx>, or pass --plain-at to send it as text." >&2
    echo "  note: --file captions are raw Slack mrkdwn only (Slack's upload API ignores markdown_text)." >&2
    return 1
  fi

  # Check every file before anything is opened or posted. A caption that is already
  # out when a path turns out to be wrong gets posted again on the retry.
  local path
  if [ "${#files[@]}" -gt 0 ]; then
    for path in "${files[@]}"; do
      if [ ! -f "$path" ] || [ ! -r "$path" ]; then
        slacker_error file_not_found escalate "file not found: $path." "Check the path and retry."
        return 1
      fi
    done
  fi

  # A caption that goes out with the upload is raw mrkdwn, whatever the flag says.
  local text_is_raw="$raw_mrkdwn"
  if [ "${#files[@]}" -gt 0 ] && [ -n "$thread" ]; then text_is_raw="true"; fi
  slacker_check_mentions "$text" "$text_is_raw" "$plain_at" || return 1

  local channels_file chan_id uploads
  if [ "${#with_users[@]}" -gt 0 ]; then
    if [ -n "$thread" ] || [ -n "$broadcast" ]; then
      slacker_error bad_group_options recover "--with cannot be combined with --thread or --broadcast." \
        "Start the group first, then reply using its verified conversation id and thread."
      return 1
    fi
    slacker_prepare_dm "$channel" "${with_users[@]}" || return 1
    chan_id="$SLACKER_SH_DM_CHANNEL"
  else
    channels_file=$(slacker_channels_cache) || return 1
    chan_id=$(slacker_resolve_target "$channel" "$channels_file") || return 1
  fi
  [ -n "$thread" ] && { thread_ts=$(slacker_thread_ts "$thread") || return 1; }

  if [ ${#files[@]} -gt 0 ]; then
    uploads=$(slacker_upload_files "${files[@]}") || return 1
    # Render-friendly caption: with a caption and no explicit thread (and not
    # raw mode), post the caption as a markdown_text message and thread the
    # file(s) under it, so the caption renders (uploads can't render Markdown).
    if [ -n "$text" ] && [ -z "$thread_ts" ] && [ -z "$raw_mrkdwn" ]; then
      # Seed with the mandatory channel so the array is never empty: expanding an
      # empty array under `set -u` is fatal on bash < 4.4 (macOS /bin/bash 3.2).
      local cap_args cap_resp cap_ts
      cap_args=(--data-urlencode "channel=$chan_id")
      [ -n "$no_unfurl" ] && cap_args+=(--data-urlencode "unfurl_links=false" --data-urlencode "unfurl_media=false")
      slacker_body_args "$text" ""
      cap_resp=$(slacker_api chat.postMessage "${cap_args[@]}" "${SLACKER_SH_BODY_ARGS[@]}") || return 1
      cap_ts=$(printf '%s' "$cap_resp" | jq -r '.ts')
      SLACKER_SH_PARTIAL_NOTE="The caption is already posted (ts $cap_ts). Do not send it again: add the files with --thread $cap_ts and no text."
      slacker_send_with_files "$channel" "$chan_id" "" "$cap_ts" "$uploads"
      return $?
    fi
    slacker_send_with_files "$channel" "$chan_id" "$text" "$thread_ts" "$uploads"
    return $?
  fi

  # Seed with the mandatory channel so the array is never empty: expanding an
  # empty array under `set -u` is fatal on bash < 4.4 (macOS /bin/bash 3.2), and
  # it fails *before* the request goes out — a silent no-post, not a Slack error.
  local post_args resp ts perma
  post_args=(--data-urlencode "channel=$chan_id")
  if [ -n "$thread_ts" ]; then
    post_args+=(--data-urlencode "thread_ts=$thread_ts")
    [ -n "$broadcast" ] && post_args+=(--data-urlencode "reply_broadcast=true")
  fi
  [ -n "$no_unfurl" ] && post_args+=(--data-urlencode "unfurl_links=false" --data-urlencode "unfurl_media=false")
  # Body: markdown_text by default (Slack converts standard Markdown to rich_text,
  # which renders correctly regardless of CJK word-boundary quirks; --mrkdwn sends
  # raw). When a signature is configured, the body moves into blocks + a context
  # footer, since markdown_text and blocks are mutually exclusive.
  slacker_body_args "$text" "$raw_mrkdwn"
  resp=$(slacker_api chat.postMessage "${post_args[@]}" "${SLACKER_SH_BODY_ARGS[@]}") || return 1
  ts=$(printf '%s' "$resp" | jq -r '.ts')
  perma=$(slacker_api chat.getPermalink --data-urlencode "channel=$chan_id" \
    --data-urlencode "message_ts=$ts" 3>/dev/null | jq -r '.permalink // ""') || perma=""

  jq -rn -L "$SLACKER_ROOT/lib" 'include "render";
    "<sent channel=\"" + attr($name) + "\" id=\"" + attr($cid)
    + "\" ts=\"" + attr($ts) + "\" permalink=\"" + attr($perma) + "\""
    + (if $audience == null then "/>"
       else " type=\"" + attr($kind) + "\" members_verified=\"true\">\n"
         + render_dm_audience($audience) + "</sent>" end)
  ' --arg name "$channel" --arg cid "$chan_id" --arg ts "$ts" --arg perma "$perma" \
    --argjson audience "$SLACKER_SH_DM_AUDIENCE" --arg kind "$SLACKER_SH_DM_TYPE"
}

# Upload the bytes of each file and print the [{id,title}] list that
# completeUploadExternal takes. Nothing is visible in Slack until that call.
slacker_upload_files() {
  local uploads="[]" path len fn up url fid
  for path in "$@"; do
    len=$(slacker_fsize "$path"); fn=$(basename "$path")
    up=$(slacker_api files.getUploadURLExternal \
      --data-urlencode "filename=$fn" --data-urlencode "length=$len") || return 1
    url=$(printf '%s' "$up" | jq -r '.upload_url')
    fid=$(printf '%s' "$up" | jq -r '.file_id')
    curl -fsSL --connect-timeout 10 --max-time 300 --data-binary @"$path" "$url" >/dev/null \
      || { slacker_error upload_failed escalate "byte upload failed for $path." \
           "Retry; if it persists the file may be too large or the upload URL expired."; return 1; }
    uploads=$(jq -cn --argjson a "$uploads" --arg id "$fid" --arg t "$fn" '$a + [{id:$id,title:$t}]')
  done
  printf '%s' "$uploads"
}

slacker_send_with_files() {
  local name="$1" chan_id="$2" text="$3" thread_ts="$4" uploads="$5" resp

  # NB: completeUploadExternal ignores markdown_text and treats initial_comment as
  # raw Slack mrkdwn (verified) — file captions are the one non-Markdown surface.
  # The upload API has no blocks param, so a configured signature degrades here to
  # an appended mrkdwn line. A bare file (no caption) gets no footer.
  local comp_args=(--data-urlencode "files=$uploads" --data-urlencode "channel_id=$chan_id")
  if [ -n "$text" ]; then
    local sig; sig=$(slacker_signature_text)
    [ -n "$sig" ] && text="$text"$'\n\n'"$sig"
    comp_args+=(--data-urlencode "initial_comment=$text")
  fi
  [ -n "$thread_ts" ] && comp_args+=(--data-urlencode "thread_ts=$thread_ts")
  resp=$(slacker_api files.completeUploadExternal "${comp_args[@]}") || return 1

  # When threaded (e.g. under a rendered caption), report the parent permalink.
  local parent_perma=""
  if [ -n "$thread_ts" ]; then
    parent_perma=$(slacker_api chat.getPermalink --data-urlencode "channel=$chan_id" \
      --data-urlencode "message_ts=$thread_ts" 3>/dev/null | jq -r '.permalink // ""') || parent_perma=""
  fi

  jq -rn -L "$SLACKER_ROOT/lib" 'include "render";
    "<sent channel=\"" + attr($name) + "\" id=\"" + attr($cid) + "\""
    + (if $audience != null then " type=\"" + attr($kind) + "\" members_verified=\"true\"" else "" end)
    + (if $tts != "" then " thread_ts=\"" + attr($tts) + "\"" else "" end)
    + (if $pp != "" then " permalink=\"" + attr($pp) + "\"" else "" end) + ">\n"
    + (([ $res.files[] | "  <file id=\"" + attr(.id) + "\" title=\"" + attr(.title // "")
          + "\" permalink=\"" + attr(.permalink // "") + "\"/>\n" ] | add) // "")
    + render_dm_audience($audience)
    + "</sent>"
  ' --arg name "$name" --arg cid "$chan_id" --argjson res "$resp" \
    --arg tts "$thread_ts" --arg pp "$parent_perma" \
    --argjson audience "$SLACKER_SH_DM_AUDIENCE" --arg kind "$SLACKER_SH_DM_TYPE"
}

slacker_send "$@"

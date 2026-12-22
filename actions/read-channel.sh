# shellcheck shell=bash
# shellcheck source-path=SCRIPTDIR
# help: read | channel/DM history; --export returns one resumable, no-retry page
# actions/read-channel.sh — the flagship composite.
# One intention ("show me what's happening in #channel") composed from
# conversations.list + conversations.history + users.list + conversations.replies
# + conversations.info, rendered into a single fully-resolved XML payload.
# Sourced by slacker.sh with the action args as "$@".
# Shared helpers (slacker_resolve_channel, slacker_to_epoch) live in lib/parse.sh.

# Parallel worker: fetch one thread and write its {ts: replies(+marker)} map to a
# file. Run via xargs -P (see below); reads its inputs from the SLACKER_RC_* env.
slacker__rc_reply_worker() {
  local pts="$1" rdata
  [ -n "$pts" ] || return 0
  rdata=$(slacker_fetch_replies "$SLACKER_RC_CHAN" "$pts" "$SLACKER_RC_CAP") || return 0
  printf '%s' "$rdata" | jq -c --arg p "$pts" \
    '{($p): ([.messages[] | select(.ts != $p)] + (if .truncated then [{slacker_more:true}] else [] end))}' \
    > "$SLACKER_RC_DIR/$pts.json"
}

slacker_read_channel() {
  local arg
  for arg in "$@"; do
    if [ "$arg" = --export ]; then
      # shellcheck source=../lib/export.sh
      . "$SLACKER_ROOT/lib/export.sh"
      slacker_sh_export_page history "$@"; return $?
    fi
  done
  # Threads are NOT inlined by default — each message shows replies="N" instead,
  # so the agent sees thread sizes cheaply and can read-message to drill in.
  # --threads inlines them (one Slack call per thread; slower on busy channels).
  local channel="" since="" before="" limit=200 with_threads=0 reply_cap=200
  while [ $# -gt 0 ]; do
    case "$1" in
      --since)      slacker_flag_value "$1" "$#" || return 1; since="$2"; shift 2 ;;
      --before)     slacker_flag_value "$1" "$#" || return 1; before="$2"; shift 2 ;;
      --limit)      slacker_flag_value "$1" "$#" || return 1; limit="$2"; shift 2 ;;
      --reply-cap)  slacker_flag_value "$1" "$#" || return 1; reply_cap="$2"; shift 2 ;;
      --threads)    with_threads=1; shift ;;
      --no-threads) with_threads=0; shift ;;  # explicit; this is also the default
      -*)           echo "read-channel: unknown flag $1" >&2; return 1 ;;
      *)            channel="$1"; shift ;;
    esac
  done
  if [ -z "$channel" ]; then
    echo "usage: slacker.sh read-channel <#ch|@user|id> [--since <date|7d>] [--before <ts|date>] [--limit N] [--threads] [--reply-cap N]; export: read-channel <id> --export --before <ts> [--after <ts>] [--cursor <cursor>] [--limit 1..200]" >&2
    return 1
  fi
  slacker_count_value --limit "$limit" || return 1
  slacker_count_value --reply-cap "$reply_cap" || return 1

  local users_file channels_file chan_id
  users_file=$(slacker_users_cache) || return 1
  channels_file=$(slacker_channels_cache) || return 1
  chan_id=$(slacker_resolve_target "$channel" "$channels_file") || return 1

  # Seed with the mandatory channel so the array is never empty: expanding an
  # empty array under `set -u` is fatal on bash < 4.4 (macOS /bin/bash 3.2).
  local hist_args
  hist_args=(--data-urlencode "channel=$chan_id")
  if [ -n "$since" ]; then
    local oldest; oldest=$(slacker_to_epoch "$since") || return 1
    hist_args+=(--data-urlencode "oldest=$oldest")
  fi
  # --before takes a message ts as is, so the next page starts exactly where the
  # last one stopped. Slack treats latest= as exclusive, so nothing repeats.
  if [ -n "$before" ]; then
    case "$before" in
      *[!0-9.]*) before=$(slacker_to_epoch "$before") || return 1 ;;
    esac
    hist_args+=(--data-urlencode "latest=$before")
  fi

  # Paginate history up to limit into a JSONL temp file (one message per line),
  # so nothing large is ever passed on the command line (ARG_MAX-safe).
  local msgsf threadsf cursor="" body got=0 more=false page
  msgsf=$(mktemp "${TMPDIR:-/tmp}/slacker_msgs.XXXXXX")
  while :; do
    page=$(( limit - got )); [ "$page" -gt 200 ] && page=200
    if [ "$page" -le 0 ]; then more=true; break; fi
    if [ -n "$cursor" ]; then
      body=$(slacker_api conversations.history "${hist_args[@]}" \
        --data-urlencode "limit=$page" --data-urlencode "cursor=$cursor") || { rm -f "$msgsf"; return 1; }
    else
      body=$(slacker_api conversations.history "${hist_args[@]}" \
        --data-urlencode "limit=$page") || { rm -f "$msgsf"; return 1; }
    fi
    printf '%s' "$body" | jq -c '.messages[]?' >> "$msgsf"
    got=$(grep -c . "$msgsf" 2>/dev/null || printf 0)
    cursor=$(printf '%s' "$body" | jq -r '.response_metadata.next_cursor // ""')
    if [ "$(printf '%s' "$body" | jq -r '.has_more')" = "true" ] && [ -n "$cursor" ]; then
      if [ "$got" -ge "$limit" ]; then more=true; break; fi
    else
      break
    fi
  done

  # Inline thread replies into a JSONL temp file of {ts: replies} maps. Each
  # parent's conversations.replies is fetched in parallel (one Slack call per
  # thread is the read-channel bottleneck) bounded by SLACKER_CONCURRENCY.
  threadsf=$(mktemp "${TMPDIR:-/tmp}/slacker_thr.XXXXXX")
  if [ "$with_threads" -eq 1 ]; then
    local parents wdir
    parents=$(jq -r 'select((.reply_count // 0) > 0) | (.thread_ts // .ts)' "$msgsf" | sort -u)
    if [ -n "$parents" ]; then
      wdir=$(mktemp -d "${TMPDIR:-/tmp}/slacker_thrd.XXXXXX")
      export SLACKER_RC_CHAN="$chan_id" SLACKER_RC_CAP="$reply_cap" SLACKER_RC_DIR="$wdir"
      export -f slacker__rc_reply_worker slacker_fetch_replies slacker_api slacker_api_raw \
        slacker_method_is_read slacker_post_write \
        slacker_require_token slacker_explain_error slacker_error
      # 3>/dev/null in the worker: a thread fetch is best-effort, so a failed one
      # must not leak an <error> onto fd 3 (the real stdout) mid-payload.
      printf '%s\n' "$parents" \
        | xargs -P "${SLACKER_CONCURRENCY:-8}" -I {} bash -c 'slacker__rc_reply_worker "$@" 3>/dev/null' _ {} 2>/dev/null || true
      cat "$wdir"/*.json > "$threadsf" 2>/dev/null || true
    fi
  fi

  # Channel meta (name + topic) for the wrapper element.
  local info name topic meta
  info=$(slacker_api conversations.info --data-urlencode "channel=$chan_id" 3>/dev/null) || info='{}'
  name=$(printf '%s' "$info" | jq -r '.channel.name // empty')
  if [ -z "$name" ]; then
    # DM: conversations.info gives the counterpart user id directly.
    local dmuser; dmuser=$(printf '%s' "$info" | jq -r '.channel.user // empty')
    if [ -n "$dmuser" ]; then
      name="dm:$(jq -r --arg id "$dmuser" '.[$id].n // $id' "$users_file")"
    else
      name=$(slacker_dm_label "$(jq -r --arg id "$chan_id" '.[$id] // $id' "$channels_file")" "$users_file")
    fi
  fi
  topic=$(printf '%s' "$info" | jq -r '.channel.topic.value // ""')
  meta=$(jq -n --arg id "$chan_id" --arg name "$name" --arg topic "$topic" '{id:$id,name:$name,topic:$topic}')

  # Resolve external/unknown users referenced here (msgs + threads, via files).
  local umap; umap=$(mktemp "${TMPDIR:-/tmp}/slacker_umap.XXXXXX")
  jq -cn --slurpfile m "$msgsf" --slurpfile t "$threadsf" '{m:$m,t:$t}' \
    | slacker_augment_users "$users_file" > "$umap"

  # Same for channels mentioned here but absent from the directory.
  local cmap; cmap=$(mktemp "${TMPDIR:-/tmp}/slacker_cmap.XXXXXX")
  jq -cn --slurpfile m "$msgsf" --slurpfile t "$threadsf" '{m:$m,t:$t}' \
    | slacker_augment_channels "$channels_file" > "$cmap"

  # The oldest ts read is where the next --before page starts. Compared as
  # (seconds, fraction) because a float loses the last digits of a Slack ts.
  local next_before
  next_before=$(jq -rs 'map(.ts) | min_by(split(".") | [(.[0] | tonumber), .[1]]) // ""' "$msgsf")

  # Render. --slurpfile turns each JSONL file into an array; threads merge to a map.
  jq -rn -L "$SLACKER_ROOT/lib" 'include "render";
    ($users[0]) as $u | ($channels[0]) as $c | ($threads | add // {}) as $t |
    "<channel name=\"" + attr($meta.name) + "\" id=\"" + attr($meta.id) + "\""
      + (if ($meta.topic // "") != "" then " topic=\"" + attr($meta.topic) + "\"" else "" end) + ">\n"
    + (($msgs | reverse | map(render_msg($u; $c; $t; ""))) | add // "")
    + (if $more then "  <more note=\"limit reached — rerun with --before " + attr($next_before) + " for older messages\" next_before=\"" + attr($next_before) + "\"/>\n" else "" end)
    + "</channel>"
  ' \
    --slurpfile users "$umap" \
    --slurpfile channels "$cmap" \
    --slurpfile threads "$threadsf" \
    --slurpfile msgs "$msgsf" \
    --argjson meta "$meta" \
    --argjson more "$more" \
    --arg next_before "$next_before"
  rm -f "$umap" "$cmap" "$msgsf" "$threadsf"
}

slacker_read_channel "$@"

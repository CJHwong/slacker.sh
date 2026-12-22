# shellcheck shell=bash
# lib/parse.sh — shell-side input parsing shared across actions.
# Sourced by slacker.sh. Depends on: jq, date.

# Parse a date/time string to epoch — portable (BSD `date -j`, then GNU `date -d`).
# Accepts YYYY-MM-DD, "YYYY-MM-DD HH:MM[:SS]", the T form, and a trailing Z or
# ±HH:MM offset. Without an offset the time is local. Nonzero if unparseable.
#
# Every field is filled in before `date` sees it. BSD `date -j` takes a missing
# field from the current clock and ignores trailing text, so "2026-10-06" meant
# that day at this hour, and "...T09:40:00Z" silently meant 09:40 local.
slacker_parse_when() {
  local when_re='^([0-9]{4}-[0-9]{2}-[0-9]{2})([T ]([0-9]{2}:[0-9]{2})(:[0-9]{2})?(\.[0-9]+)?(Z|[+-][01][0-9]:?[0-5][0-9])?)?$'
  local stamp zone offset=0 epoch
  if ! [[ "$1" =~ $when_re ]]; then
    date -d "$1" +%s 2>/dev/null && return 0
    return 1
  fi
  stamp="${BASH_REMATCH[1]} ${BASH_REMATCH[3]:-00:00}${BASH_REMATCH[4]:-:00}"
  zone="${BASH_REMATCH[6]}"
  if [ -z "$zone" ]; then slacker__stamp_epoch "$stamp"; return $?; fi
  if [ "$zone" != Z ]; then
    offset=$(( 10#${zone:1:2} * 3600 + 10#${zone:${#zone}-2} * 60 ))
    [ "${zone:0:1}" = + ] || offset=$(( -offset ))
  fi
  epoch=$(TZ=UTC0 slacker__stamp_epoch "$stamp") || return 1
  printf '%s\n' "$(( epoch - offset ))"
}

# "YYYY-MM-DD HH:MM:SS" in the current TZ -> epoch.
slacker__stamp_epoch() {
  date -j -f "%Y-%m-%d %H:%M:%S" "$1" +%s 2>/dev/null && return 0
  date -d "$1" +%s 2>/dev/null
}

# A "since" value -> epoch seconds. Accepts raw epoch, YYYY-MM-DD[ HH:MM], or a
# relative span ago: 7d, 2w, 24h (handy for "catch me up on the last week").
slacker_to_epoch() {
  local input="$1" num
  case "$input" in
    ''|*[!0-9]*)
      # relative "N<unit> ago": now minus the span. Falls through to date parsing
      # if the prefix isn't a clean number (e.g. "7days", "tomorrow"). 10# keeps
      # "08d" decimal instead of an invalid octal number.
      case "$input" in
        [0-9]*[dwh])
          num=${input%?}
          case "$num" in
            ''|*[!0-9]*) : ;;
            *) case "$input" in
                 *h) printf '%s' "$(( $(date +%s) - 10#$num * 3600 ))";  return 0 ;;
                 *d) printf '%s' "$(( $(date +%s) - 10#$num * 86400 ))"; return 0 ;;
                 *w) printf '%s' "$(( $(date +%s) - 10#$num * 604800 ))"; return 0 ;;
               esac ;;
          esac ;;
      esac
      slacker_parse_when "$input" \
        || { slacker_error bad_date recover "can't parse date '$input'." \
             "Use YYYY-MM-DD, an epoch, or a span like 7d/2w/24h, then retry."; return 1; } ;;
    *) printf '%s' "$input" ;;
  esac
}

# Epoch -> YYYY-MM-DD — portable (BSD `date -r`, then GNU `date -d @`). BSD-first
# is safe here, unlike `stat`: GNU's `-r` wants a filename, so on an epoch it
# exits nonzero with nothing on stdout rather than leaking a stray line.
slacker_epoch_to_date() {
  date -r "$1" +%Y-%m-%d 2>/dev/null && return 0
  date -d "@$1" +%Y-%m-%d 2>/dev/null && return 0
  return 1
}

# A "since" value -> the date for Slack's `after:` modifier. Same inputs as
# slacker_to_epoch (epoch, YYYY-MM-DD[ HH:MM], or a 7d/2w/24h span).
#
# `after:` is day-granular AND exclusive: after:2026-07-27 returns nothing from
# the 27th, only the 28th onward. Passing the boundary date straight through
# would silently drop a whole day, so shift back one. --since then means "from
# this day onward, inclusive", matching read-channel's oldest=. An intraday span
# (24h) widens to the whole calendar day — Slack has no finer grain, and
# over-including beats dropping messages the caller asked for.
slacker_since_to_after() {
  local epoch
  epoch=$(slacker_to_epoch "$1") || return 1
  slacker_epoch_to_date "$(( epoch - 86400 ))" && return 0
  slacker_error bad_date recover "can't render '$1' as a calendar date." \
    "Use YYYY-MM-DD, an epoch, or a span like 7d/2w/24h, then retry."
  return 1
}

# The <next> line for a name that did not resolve. $1 is the refresh exit code,
# $2 the guidance to keep when a rebuild really did run and still came up empty.
# Two of the three states used to claim the directory had been rebuilt when it
# had not, which is worse than saying nothing: the reader acts on it. For the
# same reason the failed-rebuild line leads with the rate limit rather than the
# token: conversations.list is the thing that actually refuses, and it says
# ratelimited long before it says anything about a scope.
slacker__miss_hint() {
  case "$1" in
    0) printf '%s' "$2" ;;
    1) printf '%s' "The directory was refreshed less than a minute ago, so it was not rebuilt again. Wait a minute and retry." ;;
    *) printf '%s' "The directory rebuild failed, so the map may be missing recent entries. Slack rate-limits the workspace listing, so retry in a minute; if it keeps failing, check SLACKER_SH_TOKEN and its scopes." ;;
  esac
}

# slacker_is_id <prefix-letters> <value>: is this a Slack id, not a name?
# In bash 3.2, ranges such as [A-Z] also match lowercase under en_US.UTF-8, which made
# "@Wendy" look like a user id. Named classes do not. All-letter values need the
# length of a real id, so "@WENDY" stays a name.
slacker_is_id() {
  local rest="${2#?}"
  case "$2" in ["$1"]?*) : ;; *) return 1 ;; esac
  case "$rest" in *[![:upper:][:digit:]]*) return 1 ;; esac
  case "$rest" in *[[:digit:]]*) return 0 ;; esac
  [ "${#2}" -ge 9 ]
}

# #name / name / Cxxxx -> channel id (reverse lookup in the channels cache).
slacker_resolve_channel() {
  local input="${1#\#}" channels_file="$2" id refresh=0
  if slacker_is_id CGD "$input"; then printf '%s' "$input"; return 0; fi
  id=$(jq -r --arg n "$input" 'to_entries | map(select(.value == $n)) | (.[0].key // "")' "$channels_file")
  # A miss is the signal the directory is out of date, so rebuild once and look
  # again before calling the channel missing. Without this a long TTL turns every
  # channel created since the snapshot into a permanent channel_not_found.
  # `|| refresh=$?` rather than a bare call: under the dispatcher's `set -e` a
  # standalone command that returns non-zero kills slacker.sh, and two of the
  # three outcomes here are non-zero by design.
  if [ -z "$id" ]; then
    slacker_channels_cache_refresh || refresh=$?
    if [ "$refresh" -eq 0 ]; then
      id=$(jq -r --arg n "$input" 'to_entries | map(select(.value == $n)) | (.[0].key // "")' "$channels_file")
    fi
  fi
  if [ -z "$id" ]; then
    slacker_error channel_not_found escalate \
      "channel '$input' not found in the workspace directory." \
      "$(slacker__miss_hint "$refresh" "The directory was rebuilt and still lacks it. A Slack Connect channel hosted in another workspace may be absent from the directory. Ask the user for the channel id (Cxxxx) or a permalink.")"
    return 1
  fi
  printf '%s' "$id"
}

# @name / name / Uxxxx -> user id. Matches display name, real name, or handle:
# exact (case-insensitive) wins; else substring (preferring active accounts).
# Duplicate exact names and ambiguous substrings -> error listing candidates.
# Optional $3=strict rejects history-based guesses when opening a conversation.
# Strict email failures propagate instead of falling back.
slacker_resolve_user() {
  local input="${1#@}" users_file="$2" result program refresh=0 strict="${3:-}"
  if slacker_is_id UW "$input"; then printf '%s' "$input"; return 0; fi
  case "$input" in
    *@*.*)  # an email -> Slack lookup, then exact message-history fallback
      if [ "$strict" = strict ]; then
        result=$(slacker_api users.lookupByEmail --data-urlencode "email=$input") || return 1
      else
        result=$(slacker_api users.lookupByEmail --data-urlencode "email=$input" 3>/dev/null) || result=""
      fi
      if [ -n "$result" ]; then
        result=$(printf '%s' "$result" | jq -r '.user.id // ""')
        if [ -n "$result" ]; then
          printf '%s' "$result"; return 0
        fi
      fi
      if [ "$strict" = strict ]; then
        slacker_error user_not_found escalate "No Slack user id was returned for that email." \
          "Ask for the exact Slack user id; no conversation was opened."
        return 1
      fi
      # Slack Connect users may not be returned by users.lookupByEmail. Try the
      # email's local-part as an exact username/author match in message history,
      # which is the same external-user fallback used for name/handle inputs.
      local email_local="${input%@*}"
      result=$(slacker_resolve_user_via_search "$email_local") || result=""
      if [ -z "$result" ] && [ "$email_local" != "$input" ]; then
        result=$(slacker_resolve_user_via_search "$input") || result=""
      fi
      if [ -n "$result" ]; then
        printf '%s' "$result"; return 0
      fi
      slacker_error user_not_found escalate \
        "user '$input' not found by email lookup or message history." \
        "Ask for the Slack user id (Uxxxx) or handle, then retry."
      return 1 ;;
  esac
  # shellcheck disable=SC2016  # a jq program: $q arrives through --arg, not the shell.
  program='
    ($q | ascii_downcase) as $ql |
    [ to_entries[] | { id: .key, n: (.value.n // ""), r: (.value.r // ""), h: (.value.h // ""), d: (.value.d // false) } ] as $all |
    ([ $all[] | select((.n | ascii_downcase) == $ql or (.r | ascii_downcase) == $ql or (.h | ascii_downcase) == $ql) ]) as $exact |
    if ($exact | length) > 1
    then "AMBIG:" + ([ $exact[] | .n + " (" + .id + ")" ] | join(", "))
    elif ($exact | length) >= 1 then $exact[0].id
    else
      ([ $all[] | select((.n | ascii_downcase | contains($ql)) or (.r | ascii_downcase | contains($ql)) or (.h | ascii_downcase | contains($ql))) ]) as $sub |
      ([ $sub[] | select(.d | not) ]) as $active |
      (if ($active | length) > 0 then $active else $sub end) as $cands |
      if   ($cands | length) == 1 then $cands[0].id
      elif ($cands | length) == 0 then ""
      else "AMBIG:" + ([ $cands[] | (if .n != "" then .n else .h end) + " (" + .id + ")" ] | join(", ")) end
    end
  '
  result=$(jq -r --arg q "$input" "$program" "$users_file")
  # Same shape as slacker_resolve_channel: a name that does not resolve is the
  # signal the directory is stale, so rebuild once and look again. Without this a
  # long TTL turns everyone who joined since the snapshot into a permanent
  # user_not_found. An ambiguous match is a real answer, so it is left alone.
  if [ -z "$result" ]; then
    slacker_users_cache_refresh || refresh=$?
    if [ "$refresh" -eq 2 ] && [ "$strict" = strict ]; then
      slacker_error directory_refresh_failed escalate "The user directory could not be refreshed." \
        "Stop and check directory access; no conversation was opened."
      return 1
    fi
    if [ "$refresh" -eq 0 ]; then
      result=$(jq -r --arg q "$input" "$program" "$users_file")
    fi
  fi
  # Last route before giving up. An external / Slack Connect user is absent from
  # users.list, so no amount of directory rebuilding will find them; their username
  # on a message they posted is the only handle-to-id route that works. Skipped when
  # the result is AMBIG, because an ambiguous match is already a real answer.
  if [ -z "$result" ] && [ "$strict" != strict ]; then
    result=$(slacker_resolve_user_via_search "$input") || result=""
  fi
  if [ -z "$result" ] && [ "$strict" = strict ]; then
    slacker_error user_not_found escalate "user '$input' not found in the workspace directory." \
      "Pass the exact Slack user id, or an email Slack can look up. Conversation participants are never inferred from message history."
    return 1
  fi
  case "$result" in
    "")       slacker_error user_not_found escalate \
                "user '$input' not found, in the workspace directory or in message history." \
                "$(slacker__miss_hint "$refresh" "The directory was rebuilt and still lacks them, and no message carries that exact username. Ask the user for the user id (Uxxxx) or an email, which whois resolves exactly.")"
              return 1 ;;
    AMBIG:*)  slacker_error user_ambiguous escalate \
                "'$input' matches multiple users: ${result#AMBIG:}." \
                "Ask the user which one they mean and pass that user id (Uxxxx)."
              return 1 ;;
    *)        printf '%s' "$result" ;;
  esac
}

# A channel display name: if it resolves to a user id (a DM), render dm:Name.
slacker_dm_label() {
  local value="$1" users_file="$2"
  if slacker_is_id UW "$value"; then
    printf 'dm:%s' "$(jq -r --arg id "$value" '.[$id].n // $id' "$users_file")"
  else
    printf '%s' "$value"
  fi
}

# A Slack permalink -> "channel_id<TAB>ts<TAB>thread_ts" (thread_ts may be empty).
# https://x.slack.com/archives/C123/p1700000000123456?thread_ts=1699999999.000100&cid=C123
slacker_parse_permalink() {
  local url cid ppart secs micros ts="" thread
  # Links copied out of HTML or XML carry &amp; (sometimes escaped twice).
  url=$(printf '%s' "$1" | sed 's/&\(amp;\)\{1,\}/\&/g')
  cid=$(printf '%s' "$url"   | sed -n 's#.*/archives/\([A-Z0-9][A-Z0-9]*\)/.*#\1#p')
  ppart=$(printf '%s' "$url" | sed -n 's#.*/archives/[A-Z0-9]*/p\([0-9][0-9]*\).*#\1#p')
  thread=$(printf '%s' "$url" | sed -n 's#.*[?&]thread_ts=\([0-9.][0-9.]*\).*#\1#p')
  if [ -n "$ppart" ]; then
    secs=${ppart%??????}; micros=${ppart#"$secs"}; ts="$secs.$micros"
  fi
  if [ -z "$cid" ] || [ -z "$ts" ]; then
    slacker_error bad_permalink escalate \
      "couldn't parse the Slack permalink: $url" \
      "Pass a full archives permalink like https://<workspace>.slack.com/archives/C.../p..., then retry."
    return 1
  fi
  printf '%s\t%s\t%s' "$cid" "$ts" "$thread"
}

# A message target -> "channel_id<TAB>ts<TAB>thread". Accepts a permalink ($1)
# OR a channel ($2) + ts ($3). Shared by react/edit/delete/pin.
slacker_resolve_message() {
  local url="$1" chan="$2" ts="$3" channels_file="$4"
  if [ -n "$url" ]; then slacker_parse_permalink "$url"; return $?; fi
  if [ -z "$chan" ] || [ -z "$ts" ]; then
    slacker_error missing_target escalate \
      "need a permalink, or both --channel and --ts." \
      "Provide a permalink, or pass --channel <#ch|id> and --ts <ts>."
    return 1
  fi
  local cid; cid=$(slacker_resolve_channel "$chan" "$channels_file") || return 1
  printf '%s\t%s\t' "$cid" "$ts"
}

# A send/post recipient -> a postable channel id. Accepts #channel / Cxxx / Dxxx
# OR @user / Uxxx / email (opens the DM). The users cache is built only when a
# person is targeted. Shared by send/schedule (and read-channel).
slacker_resolve_target() {
  local input="$1" channels_file="$2" uid resp uf
  case "$input" in
    @*|*@*.*)
      uf=$(slacker_users_cache) || return 1
      uid=$(slacker_resolve_user "$input" "$uf") || return 1
      resp=$(slacker_api conversations.open --data-urlencode "users=$uid") || return 1
      printf '%s' "$(printf '%s' "$resp" | jq -r '.channel.id')" ;;
    *)
      if slacker_is_id UW "$input"; then
        resp=$(slacker_api conversations.open --data-urlencode "users=$input") || return 1
        printf '%s' "$(printf '%s' "$resp" | jq -r '.channel.id')"
      else
        slacker_resolve_channel "$input" "$channels_file"
      fi ;;
  esac
}

# Guard a flag that takes a value. $1 the flag as typed, $2 the arg count still
# on the loop ("$#"). A trailing flag left "$2" unset, and under `set -u` that
# aborted the action with a raw bash diagnostic and an empty stdout, so the agent
# got no <error> to parse. Returns 1 after emitting one.
slacker_flag_value() {
  [ "$2" -ge 2 ] && return 0
  slacker_error missing_flag_value recover "$1 needs a value." \
    "Pass a value after $1, then retry."
  return 1
}

# Validate a count flag's value. $1 the flag as typed, $2 the value. Non-numeric
# input reached `$(( ))` and aborted with a raw bash arithmetic error and an empty
# stdout. Whole numbers only: a negative count has no meaning for a page size.
slacker_count_value() {
  case "$2" in
    ''|*[!0-9]*)
      slacker_error bad_count recover "$1 needs a whole number, got '$2'." \
        "Pass a non-negative whole number after $1, then retry."
      return 1 ;;
  esac
  return 0
}

# Reject markdown whose tables carry blank lines where rows belong. Slack builds
# a canvas table only from contiguous rows: a blank line ends the table, and the
# pipes then render as ordinary text. The API still answers ok, so the canvas is
# created "successfully" holding prose the caller never intended. Writing a
# generator that joins rows with "\n\n" is the easy way to hit this.
#
# The rule, and why it does not fire on good input. A row line starts with `|`;
# a separator row is made only of `-`, `:`, `|` and spaces and holds a dash.
#   - A row line that follows a blank line must be a header, meaning the next
#     line is a separator row. Two stacked tables are legal, because the second
#     one opens with a header. A stray data row is not legal.
#   - A separator row must follow a row line. A blank line above it means the
#     header was cut away from it.
# Prints the first offending line number (1-based); empty when the file is fine.
slacker_table_break_line() {
  jq -rn --rawfile md "$1" '
    def is_row:   startswith("|");
    def is_blank: gsub("[ \\t]"; "") == "";
    def is_sep:   (test("^[-:| ]+$") and contains("-"));
    # Strip a trailing CR and any leading indent before classifying a line. The
    # CR keeps a CRLF body from hiding its blank lines; the indent keeps a table
    # nested under a list item from escaping the check entirely.
    ($md | split("\n") | map(sub("\r$"; "") | sub("^[ \\t]+"; ""))) as $L
    | [ range(0; $L | length)
        | . as $i
        | $L[$i] as $cur
        | select($cur | is_row)
        | if ($cur | is_sep)
          then (if $i == 0 or ($L[$i - 1] | is_blank) then $i + 1 else empty end)
          else (if $i > 0 and ($L[$i - 1] | is_blank)
                   and (($L[$i + 1] // "") | is_sep | not)
                then $i + 1 else empty end)
          end
      ]
    | .[0] // empty
  '
}

# slacker_check_table_rows <file> — the error-emitting wrapper. Returns 1 after
# emitting an <error> the agent can act on.
slacker_check_table_rows() {
  local line
  line=$(slacker_table_break_line "$1") || return 1
  [ -n "$line" ] || return 0
  slacker_error table_not_contiguous recover \
    "the markdown table at line $line has a blank line where a row belongs." \
    "Slack renders a canvas table only from contiguous rows, so one blank line ends the table and the pipes show as plain text. Remove the blank lines between the header, the separator and the data rows, then retry."
  return 1
}

# The VALUE of the document_content parameter, which is what curl's name@path
# form puts in the field. The parameter's own JSON, not a wrapper around it:
# sending {"document_content":{...}} gives Slack an object with no type and no
# markdown, so the canvas comes back empty. Compare slacker_canvas_changes, where
# document_content IS nested because that is the shape of one changes entry.
slacker_canvas_document() {
  jq -n --rawfile md "$1" '{type:"markdown",markdown:$md}'
}

# The canvases.edit changes array. The API takes one operation per call, so the
# caller picks the operation and this emits a single-entry array.
slacker_canvas_changes() {
  jq -n --rawfile md "$1" --arg op "$2" \
    '[{operation:$op, document_content:{type:"markdown",markdown:$md}}]'
}

# A canvas id from a bare id or from a permalink, which ends in the file id
# (…/docs/T1/F0800CANV). Prints the id, or nothing when the input holds none, so
# the caller decides the error. Shared by read-canvas and edit-canvas: two copies
# of this rule would drift the first time either one changed.
slacker_canvas_id_from() {
  if slacker_is_id F "$1"; then printf '%s' "$1"; return 0; fi
  printf '%s' "$1" | LC_ALL=C grep -oE 'F[A-Z0-9]{6,}' | head -1 || true
}

# slacker_plain_mentions <text> <raw flag> <users.json> <users_extra.json> <groups.json>
# The "@Name" text that Slack would post without notifying anyone. See mentions.jq.
slacker_plain_mentions() {
  jq -cn -L "$SLACKER_ROOT/lib" 'include "mentions";
    $text | plain_mentions(($base[0] // {}) + ($extra[0] // {}); $groups[0].usergroups // []; $raw != "")
  ' --arg text "$1" --arg raw "$2" --slurpfile base "$3" --slurpfile extra "$4" --slurpfile groups "$5"
}

# slacker_check_mentions <text> <raw flag> <plain-at flag>: refuse a body whose "@Name" was
# meant to notify someone and would not. Call it before the first write. It reports
# only an exact name, and a failed lookup lets the text through: this check must
# not be a new reason for a good message to fail.
slacker_check_mentions() {
  local text="$1" raw="$2" users_file extra groups_file=/dev/null found list fixes
  [ -z "$3" ] || return 0
  case "$text" in *@*) ;; *) return 0 ;; esac
  users_file=$(slacker_users_cache 2>/dev/null 3>/dev/null) || users_file=/dev/null
  extra="$SLACKER_CACHE_DIR/users_extra.json"
  [ -f "$extra" ] || extra=/dev/null
  found=$(slacker_plain_mentions "$text" "$raw" "$users_file" "$extra" "$groups_file" 2>/dev/null) || return 0
  # Groups have no cache, so ask Slack only when a name is still unknown.
  if [ "$(printf '%s' "$found" | jq -r '.unknown')" != 0 ]; then
    groups_file=$(mktemp "${TMPDIR:-/tmp}/slacker_groups.XXXXXX")
    if slacker_api usergroups.list >"$groups_file" 2>/dev/null 3>/dev/null; then
      found=$(slacker_plain_mentions "$text" "$raw" "$users_file" "$extra" "$groups_file" 2>/dev/null) || return 0
    fi
  fi
  list=$(printf '%s' "$found" | jq -r '.found | map("@" + .text) | join(", ")')
  [ -n "$list" ] || return 0
  fixes=$(printf '%s' "$found" | jq -r -L "$SLACKER_ROOT/lib" 'include "mentions"; .found | map(mention_fix) | join("; ")')
  slacker_error plain_mention recover \
    "nothing was sent: Slack posts $list as plain text, so nobody is notified." \
    "Write each mention in the form that notifies: $fixes. Check that each one is the person meant. If nobody should be notified, keep the text and add --plain-at."
  return 1
}

# Raw-mrkdwn flag ($1 non-empty) -> the chat field name. Keeps send/edit/schedule
# consistent: standard Markdown via markdown_text by default, raw via --mrkdwn.
slacker_text_field() { if [ -n "$1" ]; then printf 'text'; else printf 'markdown_text'; fi; }

# Resolve the message footer (opt-out): echoes the footer mrkdwn, or nothing when
# disabled. The footer ships by default; clearing SLACKER_SH_SIGNATURE removes it.
#   unset / 1 / true / on         -> default footer (linked "Sent using slacker.sh")
#   empty / 0 / false / off / no  -> off (nothing echoed)
#   any other string              -> that string verbatim (treated as Slack mrkdwn)
# unset vs set-empty are distinguished via ${VAR+x}, so a missing line keeps the
# footer while SLACKER_SH_SIGNATURE= in .env turns it off.
slacker_signature_text() {
  # Bare URL (no scheme, no <|> link): Slack auto-links it but does NOT unfurl it
  # into a preview card, so the footer needs no unfurl suppression and leaves the
  # message body's own link-unfurl behavior untouched.
  local default='Sent using github.com/CJHwong/slacker.sh'
  if [ -z "${SLACKER_SH_SIGNATURE+x}" ]; then printf '%s' "$default"; return; fi
  case "$SLACKER_SH_SIGNATURE" in
    ''|0|false|FALSE|off|OFF|no|NO)  ;;
    1|true|TRUE|on|ON|yes|YES)       printf '%s' "$default" ;;
    *)                               printf '%s' "$SLACKER_SH_SIGNATURE" ;;
  esac
}

# Block Kit JSON for a signed message: the body as a block (markdown by default, a
# raw-mrkdwn section under --mrkdwn) followed by a small-gray context footer.
# $1 body text, $2 raw-mrkdwn flag (non-empty = raw), $3 footer mrkdwn.
slacker_signed_blocks() {
  jq -cn --arg text "$1" --arg raw "$2" --arg sig "$3" '
    (if $raw != "" then {type:"section", text:{type:"mrkdwn", text:$text}}
     else {type:"markdown", text:$text} end) as $body
    | [$body, {type:"context", elements:[{type:"mrkdwn", text:$sig}]}]'
}

# Populate the global SLACKER_SH_BODY_ARGS with the chat.postMessage /
# chat.scheduleMessage body params. Signed -> blocks + a text fallback for
# notifications; unsigned -> the plain field, byte-identical to the legacy path.
# An out-param array (not echoed) so body text with spaces/newlines survives.
# $1 body text, $2 raw-mrkdwn flag.
# shellcheck disable=SC2034  # consumed by callers in actions/
slacker_body_args() {
  local text="$1" raw="$2" sig; sig=$(slacker_signature_text)
  if [ -n "$sig" ]; then
    SLACKER_SH_BODY_ARGS=(--data-urlencode "blocks=$(slacker_signed_blocks "$text" "$raw" "$sig")" \
                          --data-urlencode "text=$text")
  else
    SLACKER_SH_BODY_ARGS=(--data-urlencode "$(slacker_text_field "$raw")=$text")
  fi
}

# A "when" -> epoch. epoch | YYYY-MM-DD[ HH:MM] | ISO | +30m/+2h/+1d. For schedule.
slacker_when_epoch() {
  local w="$1" n unit=0
  case "$w" in +*m) unit=60 ;; +*h) unit=3600 ;; +*d) unit=86400 ;; esac
  n=${w#+}; n=${n%?}
  case "$n" in ''|*[!0-9]*) unit=0 ;; esac
  # 10# for the same reason as in slacker_to_epoch: "+08m" is not octal.
  if [ "$unit" -gt 0 ]; then printf '%s' "$(( $(date +%s) + 10#$n * unit ))"; return 0; fi
  case "$w" in
    ''|*[!0-9]*)
      # A leading + is only ever a span. GNU date would read "+m" as a time zone.
      { [ "$w" = "${w#+}" ] && slacker_parse_when "$w"; } \
        || { slacker_error bad_time recover "can't parse time '$w'." \
             "Use an epoch, 'YYYY-MM-DD HH:MM', or a relative +30m/+2h/+1d, then retry."; return 1; } ;;
    *) printf '%s' "$w" ;;
  esac
}

# Open and verify the audience for send --with, before any message/file write.
# Sets the bounded SLACKER_SH_DM_* receipt fields in the caller, not a subshell.
# shellcheck disable=SC2034  # Out-parameters consumed by send and error rendering.
slacker_prepare_dm() {
  local input wrong_kind
  for input in "$@"; do
    case "$input" in \#*|http://*|https://*) wrong_kind=1 ;; *) wrong_kind="" ;; esac
    if [ -n "$wrong_kind" ] || slacker_is_id CGD "$input"; then
      slacker_error bad_participants recover "--with requires individual people, not a channel or message link." \
        "Pass the first person as the send target and each additional person after --with."
      return 1
    fi
    if printf '%s' "$input" | jq -Re 'test("^[UW][A-Z0-9]+(,[UW][A-Z0-9]+)+$")' >/dev/null; then
      slacker_error bad_participants recover "Not a single Slack user id: $input." \
        "Pass each participant separately; do not use comma-separated ids."
      return 1
    fi
    case "$input" in
      -*) slacker_error bad_participants recover "Invalid participant: $input." \
            "Pass a handle, name, user id, or email after --with."; return 1 ;;
      '') slacker_error bad_participants recover "A participant is empty." \
            "Pass each person as a separate handle, name, user id, or email."; return 1 ;;
    esac
  done

  local auth self users_file uid ids="" count=0
  auth=$(slacker_api auth.test) || return 1
  self=$(printf '%s' "$auth" | jq -er '.user_id | select(type == "string" and test("^[UW][A-Z0-9]+$"))') || {
    slacker_error bad_identity escalate "auth.test returned no valid user identity." \
      "Check the configured Slack user account before opening a conversation."
    return 1
  }
  users_file=$(slacker_users_cache) || return 1
  for input in "$@"; do
    uid=$(slacker_resolve_user "$input" "$users_file" strict) || return 1
    [ "$uid" = "$self" ] && continue
    case ",$ids," in *",$uid,"*) continue ;; esac
    ids="${ids:+$ids,}$uid"
    count=$((count + 1))
    if [ "$count" -gt 8 ]; then
      slacker_error too_many_users recover "A DM supports at most 8 other people." \
        "Choose up to 8 distinct people, excluding the token owner."
      return 1
    fi
  done
  if [ "$count" -eq 0 ]; then
    slacker_error not_enough_users recover "No other participants were supplied." \
      "Name at least one person other than the token owner."
    return 1
  fi

  # Resolve missing directory entries before the write, including the caller.
  # Unlike best-effort read enrichment, failure here must prevent the mutation.
  local expected map info
  expected=$(jq -cn --arg csv "$self,$ids" '$csv | split(",")')
  map=$(mktemp "${TMPDIR:-/tmp}/slacker_dm_users.XXXXXX")
  cp "$users_file" "$map"
  while IFS= read -r uid; do
    if ! jq -e --arg id "$uid" '.[$id] != null' "$map" >/dev/null; then
      info=$(slacker_api users.info --data-urlencode "user=$uid") || return 1
      if ! printf '%s' "$info" | jq -e --arg id "$uid" '.user.id == $id' >/dev/null; then
        slacker_error bad_identity escalate "users.info returned a different participant." \
          "Check the requested user ids; no conversation was opened."
        return 1
      fi
      jq --argjson info "$info" --arg id "$uid" \
        '.[$id] = {n:(($info.user.profile.display_name | select(. != "")) // $info.user.real_name // $id),
                    d:($info.user.deleted // false)}' "$map" > "$map.tmp"
      mv "$map.tmp" "$map"
    fi
    if jq -e --arg id "$uid" '.[$id].d == true' "$map" >/dev/null; then
      slacker_error user_disabled escalate "Participant $uid is deactivated." \
        "Choose an active participant; no conversation was opened."
      return 1
    fi
  done <<EOF
$(printf '%s' "$expected" | jq -r '.[]')
EOF

  local response cid kind=im members
  [ "$count" -gt 1 ] && kind=mpim
  response=$(slacker_api conversations.open --data-urlencode "users=$ids" \
    --data-urlencode "return_im=true") || return 1
  cid=$(printf '%s' "$response" | jq -er '.channel.id | select(type == "string" and test("^[CGD][A-Z0-9]+$"))') || {
    slacker_error bad_open_response escalate "Slack accepted the open but returned no valid conversation id." \
      "The conversation may exist. Inspect list-conversations before retrying; do not blindly repeat the write."
    return 1
  }

  SLACKER_SH_DM_CHANNEL="$cid"
  members=$(slacker_fetch_paginated conversations.members members \
    --data-urlencode "channel=$cid") || return 1
  if ! printf '%s' "$members" | jq -e --argjson expected "$expected" \
      'type == "array" and (sort == ($expected | sort))' >/dev/null 2>&1; then
    slacker_error dm_members_unverified escalate \
      "Conversation $cid opened, but its members do not match the requested audience. Nothing was sent." \
      "Inspect the opened conversation with channel-info before sending. Do not retry the open blindly."
    return 1
  fi
  SLACKER_SH_DM_AUDIENCE=$(jq -cn --slurpfile users "$map" --argjson ids "$expected" \
    '[$ids[] as $id | {id:$id,name:($users[0][$id].n // $id)}]')
  SLACKER_SH_DM_TYPE="$kind"
}

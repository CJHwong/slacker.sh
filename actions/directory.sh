# shellcheck shell=bash
# help: read | one directory page of users, user groups or public channels

slacker_sh_directory() {
  local kind="${1:-}" cursor="" method body args
  case "$kind" in
    users) method=users.list; args=(--data-urlencode 'limit=200') ;;
    channels)
      method=conversations.list
      args=(--data-urlencode 'types=public_channel' --data-urlencode 'exclude_archived=true' --data-urlencode 'limit=200') ;;
    groups)
      method=usergroups.list
      args=(--data-urlencode 'include_users=true' --data-urlencode 'include_disabled=true' --data-urlencode 'include_count=true') ;;
    *) echo 'usage: slacker.sh directory users|channels [--cursor <cursor>] | directory groups' >&2; return 1 ;;
  esac
  shift
  if [ "$#" -gt 0 ]; then
    if [ "$kind" = groups ] || [ "$#" -ne 2 ] || [ "$1" != --cursor ] || [ -z "${2:-}" ]; then
      echo 'directory: only users and channels accept --cursor <cursor>' >&2
      return 1
    fi
    cursor="$2"
    args+=(--data-urlencode "cursor=$cursor")
  fi
  body=$(mktemp "${TMPDIR:-/tmp}/slacker_directory.XXXXXX")
  slacker_api "$method" "${args[@]}" > "$body" || return 1
  if ! jq -ers -L "$SLACKER_ROOT/lib" 'include "render";
    if length == 1 then .[0] | render_directory($kind; $cursor) else error("invalid response") end
  ' --arg kind "$kind" --arg cursor "$cursor" "$body" 2>/dev/null; then
    slacker_error invalid_directory_page escalate \
      'Slack returned an invalid or non-advancing directory page.' \
      'Stop the refresh and keep the previous directory.'
    return 1
  fi
}

slacker_sh_directory "$@"

#!/usr/bin/env bash
# slacker.sh — agent-friendly Slack actions.
# Each action composes several Slack Web API methods into one fully-resolved
# XML payload. Usage: slacker.sh <action> [args]

# Interpreter check, deliberately the very first statement. It has to precede
# `set -o pipefail` (dash rejects that option) and ${BASH_SOURCE[0]} below (unset
# under zsh), or the shells it exists to diagnose die on those instead and the
# clear message is never reached. Tested with $BASH_VERSION, a scalar: a shell
# without arrays cannot parse ${BASH_VERSINFO[0]}, so probing with the subscript
# would trade the message for a syntax error.
if [ -z "${BASH_VERSION:-}" ]; then
  echo "slacker.sh: needs bash (run it with bash, not sh/dash/zsh)" >&2
  exit 1
fi

set -euo pipefail

# Resolve through symlinks so a `ln -s …/slacker.sh /usr/local/bin/slacker.sh`
# install still finds lib/ and actions/ in the real repo (BASH_SOURCE would
# otherwise point at the symlink's dir). readlink (no -f) keeps this portable.
src="${BASH_SOURCE[0]}"
while [ -h "$src" ]; do
  dir="$(cd -P "$(dirname "$src")" && pwd)"
  src="$(readlink "$src")"
  case "$src" in /*) ;; *) src="$dir/$src" ;; esac
done
SLACKER_ROOT="$(cd -P "$(dirname "$src")" && pwd)"
export SLACKER_ROOT

# Minimum version. Array `+=` puts the real floor at bash 3.1, but 3.2 (macOS
# /bin/bash) is the oldest version under test, so anything older is refused rather
# than left to maybe-work.
if [ "${BASH_VERSINFO[0]}" -lt 3 ] ||
   { [ "${BASH_VERSINFO[0]}" -eq 3 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
  echo "slacker.sh: needs bash 3.2 or newer, found $BASH_VERSION" >&2
  exit 1
fi

# Required tools.
for _dep in jq curl; do
  command -v "$_dep" >/dev/null 2>&1 || { echo "slacker.sh: missing required dependency: $_dep" >&2; exit 1; }
done

# Run-scoped temp dir: every action's mktemp lands here (via TMPDIR) and is
# removed on any exit — normal, error, or interrupt — so nothing leaks.
SLACKER_RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/slacker_run.XXXXXX")
export TMPDIR="$SLACKER_RUN_TMP"
trap 'rm -rf "$SLACKER_RUN_TMP"' EXIT

# Stop the action and every process below it. Parents go first, so none of them
# can start its next step (another post) when its child dies. Without pgrep only
# the action itself stops, and a request in flight ends at its own time limit.
# shellcheck disable=SC2317,SC2329  # Reached from the traps below.
slacker_stop_tree() {
  local child children
  children=$(pgrep -P "$1" 2>/dev/null) || children=""
  kill -TERM "$1" 2>/dev/null || true
  for child in $children; do slacker_stop_tree "$child"; done
}
# $1 the exit code. A write may already have reached Slack, so say so.
# shellcheck disable=SC2317,SC2329  # Reached from the traps below.
slacker_interrupted() {
  trap '' INT TERM
  [ -z "${action_pid:-}" ] || slacker_stop_tree "$action_pid"
  slacker_error interrupted recover "the command was stopped before it finished." \
    "If it was a write, check whether it was posted before you run it again." || true
  exit "$1"
}

# fd 3 is a dup of the real stdout. slacker_error writes structured <error> XML
# there so it escapes any internal command-substitution capture and reaches the
# caller as the command's single result (see lib/http.sh). Stdout still carries
# exactly one XML document per run — the payload, or an <error>.
exec 3>&1

# Load the token from .env at runtime (never printed).
if [ -f "$SLACKER_ROOT/.env" ]; then
  set -a
  # shellcheck source=/dev/null
  . "$SLACKER_ROOT/.env"
  set +a
fi

# Snapshot the default token before a workspace selection can overwrite it, so
# the workspaces action can still list it as configured.
# shellcheck disable=SC2034  # read by actions/workspaces.sh (sourced in-process)
SLACKER_SH_DEFAULT_TOKEN="${SLACKER_SH_TOKEN:-}"

# http.sh is sourced before the workspace resolution so a broken selector can
# fail with a structured <error> (slacker_error) on stdout, honoring the
# one-XML-document contract, instead of a stderr line an agent would ignore.
# shellcheck source=lib/http.sh
. "$SLACKER_ROOT/lib/http.sh"

# Workspace selection: SLACKER_SH_WORKSPACE=<name> picks SLACKER_SH_TOKEN_<name>
# as the active token; unset keeps the default token (SLACKER_SH_TOKEN). The
# selection is environment-bound, never a flag, so the agent's command syntax
# stays unchanged. Resolved before cache.sh is sourced so the per-token cache
# namespace keys on the active token. `workspaces` is exempt: it is the debug
# tool for a broken selector, so it must run anyway.
# The ${!tok+x} probe (not ${!tok}) is deliberate: expanding an unset target
# under `set -u` aborts on bash 3.2 with "unbound variable".
case "${1:-}" in
  workspaces) : ;;
  *)
    if [ -n "${SLACKER_SH_WORKSPACE:-}" ]; then
      tok="SLACKER_SH_TOKEN_${SLACKER_SH_WORKSPACE}"
      if [ -z "${!tok+x}" ]; then
        slacker_error unknown_workspace escalate \
          "SLACKER_SH_WORKSPACE=${SLACKER_SH_WORKSPACE} is set but ${tok} is not defined." \
          "Unset SLACKER_SH_WORKSPACE to use the default token (SLACKER_SH_TOKEN), or add ${tok} to .env." || exit 1
      fi
      export SLACKER_SH_TOKEN="${!tok}"
    fi ;;
esac

# shellcheck source=lib/cache.sh
. "$SLACKER_ROOT/lib/cache.sh"
# shellcheck source=lib/parse.sh
. "$SLACKER_ROOT/lib/parse.sh"

# List the commands of one group ($1=read|write), reading each action's
# "# help: <group> | <description>" header. $2 is the section title.
slacker__list_commands() {
  echo "$2:"
  local f line group desc
  for f in "$SLACKER_ROOT"/actions/*.sh; do
    line=$(sed -n 's/^# help: *//p' "$f" | head -1)
    [ -n "$line" ] || continue
    group=${line%%|*}; group=${group%% *}
    desc=${line#*|}; desc=${desc# }
    [ "$group" = "$1" ] || continue
    printf '  %-13s %s\n' "$(basename "$f" .sh)" "$desc"
  done
}

slacker_print_help() {
  cat <<'EOF'
slacker.sh — agent-friendly Slack CLI

Each command composes several Slack Web API calls into one fully-resolved XML
payload: ids become names, mentions and links decoded, threads and reactions
folded in, timestamps humanized.

Usage:
  slacker.sh <command> [args]
  slacker.sh <command> -h     show a command's flags

EOF
  slacker__list_commands read  "Read commands"
  echo
  slacker__list_commands write "Write commands (visible to others)"
  cat <<'EOF'

Environment:
  SLACKER_SH_TOKEN            Slack user token (xoxp-...), required
  SLACKER_SH_WORKSPACE        workspace whose SLACKER_SH_TOKEN_<name> is used
                              (default: SLACKER_SH_TOKEN)
  SLACKER_SH_SIGNATURE        message footer (default on); set empty/0/off to
                              disable, or a string to override the footer text
  SLACKER_CACHE_TTL           users/channels cache TTL in seconds (default 3600).
                              A channel or user name that does not resolve
                              rebuilds that directory once regardless, and an
                              unknown id is resolved on its own, so a long TTL
                              is safe.
  SLACKER_CONCURRENCY         parallel thread fetches for --threads (default 8)
  SLACKER_SH_NO_UPDATE_CHECK  set 1 to silence the update notice
  SLACKER_SH                  path to slacker.sh, if not on PATH

Docs: https://github.com/CJHwong/slacker.sh
EOF
}

action="${1:-}"
# Set before validation so dispatcher errors identify the attempted command too.
export SLACKER_SH_CMD="$action"
case "$action" in
  help|-h|--help) slacker_print_help; exit 0 ;;
  "")             slacker_print_help >&2; exit 1 ;;
esac
shift

# An action name is a bare command word. Without this check the name was pasted
# straight into a path, so `slacker.sh ../../elsewhere/payload` sourced and ran
# any .sh file on disk. Nothing legitimate needs a slash or a dot here.
case "$action" in
  *[!a-z-]*|-*|"")
    slacker_error invalid_command recover \
      'A command name must contain lowercase letters and hyphens only.' \
      'Run slacker.sh help for supported commands; use slacker.sh COMMAND --help for flags.'
    exit 1 ;;
esac

script="$SLACKER_ROOT/actions/$action.sh"
if [ ! -f "$script" ]; then
  slacker_error unsupported_command recover \
    'This Slack command is not supported.' \
    'Run slacker.sh help for supported commands; use slacker.sh COMMAND --help for flags.'
  exit 1
fi

# `<command> -h|--help` -> show that command's usage. Clearing the args makes the
# action fall through to its own usage line. This stays token-free because the
# token is only required at the first API call (see slacker_api), so flags are
# discoverable before setup.
case "${1:-}" in -h|--help) set -- ;; esac

# Export has one bounded request. Do not add a git network check before it.
for _arg in "$@"; do
  if [ "$_arg" = --export ]; then SLACKER_SH_NO_UPDATE_CHECK=1; break; fi
done
slacker_check_update || true
# The action runs as a child and the dispatcher waits for it, because bash runs a
# trap only after a foreground child ends: a stuck request could not be stopped.
trap 'slacker_interrupted 143' TERM
trap 'slacker_interrupted 130' INT
# shellcheck source=/dev/null
( . "$script" ) <&0 &
action_pid=$!
action_rc=0
wait "$action_pid" || action_rc=$?
exit "$action_rc"

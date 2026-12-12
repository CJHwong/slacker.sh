# shellcheck shell=bash
# Sourced by the offline binary harness.
directory_tests(){
  local out
  stub_reset
  errs 'directory: usage without collection' 'usage:' cli directory
  errs 'directory: no custom methods' 'usage:' cli directory chat.postMessage
  errs 'directory: groups has no cursor' 'only users and channels' cli directory groups --cursor page
  errs 'directory: missing cursor' 'only users and channels' cli directory users --cursor
  errs 'directory: rejects extra flags' 'only users and channels' cli directory users --method POST
  out=$(cli directory users)
  want 'directory: users' "$out" 'kind="users"'
  has 'directory: full name' 'real_name="Alice Lee"' "$out"
  has 'directory: email when available' 'email="alice@example.com"' "$out"
  has 'directory: next page' 'next_cursor="UPAGE2"' "$out"
  has 'directory: continuation' '<more ' "$out"
  hasnt 'directory: omits unrelated profile data' 'heads down' "$out"
  eq 'directory: one request' 1 "$(wc -l < "$STUB_STATE/calls.log" | tr -d ' ')"
  out=$(cli directory users --cursor UPAGE2)
  want 'directory: includes former users' "$out" 'deleted="true"'
  has 'directory: flags bots' 'bot="true"' "$out"
  hasnt 'directory: terminal page' '<more ' "$out"
  sent 'directory: passes cursor' 'cursor=UPAGE2'
  stub_reset
  out=$(STUB_VARIANT=directory cli directory groups)
  want 'directory: group and membership' "$out" '<member id="U1"/><member id="U2"/>'
  has 'directory: escapes group description' 'description="A &lt; B"' "$out"
  has 'directory: includes disabled groups' 'deleted="1700000000"' "$out"
  sent 'directory: inline membership' 'include_users=true'
  sent 'directory: disabled groups' 'include_disabled=true'
  stub_reset
  out=$(STUB_VARIANT=directory cli directory channels)
  want 'directory: public channels only' "$out" 'count="1"'
  has 'directory: purpose' 'purpose="News &amp; updates"' "$out"
  hasnt 'directory: excludes private channels' 'restricted' "$out"
  sent 'directory: public channels' 'types=public_channel'
  sent 'directory: excludes archives' 'exclude_archived=true'
  STUB_VARIANT=directory oerr 'directory: stuck cursor' invalid_directory_page cli directory channels --cursor CPAGE2
  STUB_VARIANT=directory-invalid oerr 'directory: invalid row' invalid_directory_page cli directory users
  STUB_TOKEN='' oerr 'directory: no credentials' no_token cli directory users
}

#!/usr/bin/env bash
# mentions.sh: the check that refuses "@Name" text which would notify nobody.
# The first half tests the matching rules directly; the rest drives the binary.
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=helpers.sh
. "$DIR/helpers.sh"

# finds NAME EXPECTED TEXT [raw] : the "@" texts reported, joined with commas.
finds(){
  local out
  out=$(slacker_plain_mentions "$3" "${4:-}" "$STUB_STATE/users" "$STUB_STATE/extra" "$STUB_STATE/groups") \
    || { no "$1" "jq failed"; return; }
  eq "$1" "$2" "$(printf '%s' "$out" | jq -r '.found | map(.text) | join(",")')"
}

mention_rule_tests(){
  echo "== mentions: matching rules =="
  stub_reset
  cat > "$STUB_STATE/users" <<'JSON'
{"U1":{"n":"Alice","r":"Alice Lee","h":"alice"},
 "U2":{"n":"Bob Tan","r":"Bob Tan","h":"b.tan"},
 "U3":{"n":"Carol","r":"Carol Diaz","h":"carol","d":true},
 "U4":{"n":"王小明","r":"Ming Wang","h":"ming-w"},
 "U5":{"n":"Zoë (PM) [TW]","r":"","h":"zoe"},
 "U6":{"n":"Sam","r":"Sam Ho","h":"sam1"},
 "U7":{"n":"Sam","r":"Sam Wu","h":"sam2"},
 "U8":{"n":null,"r":null,"h":"types"},
 "U9":{"n":"J","r":"","h":""}}
JSON
  echo '{"U100":{"n":"Partner Pat","r":"Pat","h":"pat","ext":true}}' > "$STUB_STATE/extra"
  cat > "$STUB_STATE/groups" <<'JSON'
{"usergroups":[{"id":"S01","handle":"ops-team","name":"Ops Team"},
 {"id":"S02","handle":"old","name":"Old","date_delete":1700000000}]}
JSON
  local tick='`' nl=$'\n' quote="'"

  # Refused: text that was meant as a mention.
  finds "rule: a full name with a space"         'Bob Tan'       'hi @Bob Tan can you look'
  finds "rule: a handle"                         'alice'         '@alice ping'
  finds "rule: any letter case"                  'BOB TAN'       '@BOB TAN'
  finds "rule: the longest name wins"            'Alice Lee'     '@Alice Lee: ok?'
  finds "rule: a handle with a dot"              'b.tan'         'cc @b.tan.'
  finds "rule: a handle with a dash"             'ming-w'        '(@ming-w)'
  finds "rule: a possessive"                     'Alice'         "@Alice${quote}s PR"
  finds "rule: Chinese text on both sides"       '王小明'        '請@王小明看一下'
  finds "rule: full-width punctuation"           'Bob Tan'       '（@Bob Tan）'
  finds "rule: regex characters in a name"       'Zoë (PM) [TW]' 'ask @Zoë (PM) [TW] today'
  finds "rule: bold, italic and strike"          'Alice,Bob Tan,王小明' '**@Alice** _@Bob Tan_ ~@王小明~'
  finds "rule: a list item, a quote and a cell"  'Alice,Bob Tan,ming-w' "- @Alice$nl> @Bob Tan$nl|@ming-w|"
  finds "rule: the end of a sentence"            'Alice'         'Thanks, @Alice.'
  finds "rule: one report for a repeated name"   'Alice'         '@Alice and @alice'
  finds "rule: a bare id"                        'U03ABCDEF9'    'hi @U03ABCDEF9'
  finds "rule: broadcasts"                       'channel,everyone,here' '@here @channel @everyone'
  finds "rule: a group handle and its name"      'Ops Team,ops-team' '@ops-team or @Ops Team'
  finds "rule: a person outside the directory"   'Partner Pat'   '@Partner Pat hi'
  finds "rule: two people with one name"         'Sam'           '@Sam?'
  finds "rule: a real mention beside a plain one" 'Bob Tan'      '<@U1> and @Bob Tan'
  finds "rule: an unclosed backtick is not code" 'Alice'         "a $tick b @Alice"
  finds "rule: a backtick pair over paragraphs"  'Alice'         "a ${tick}b$nl$nl@Alice c$tick"
  finds "rule: text between two code spans"      'Alice'         "${tick}a$tick @Alice ${tick}b$tick"
  finds "rule: a plain mention beside a URL"     'Alice'         'https://x.com/@bob @Alice'
  finds "rule: Markdown keeps <@handle> as text" 'alice'         'hi <@alice>'

  # Let through: not a mention, or nobody it could be.
  finds "pass: real mentions"                    '' '<@U1> <@U1|Alice> <!subteam^S01|@ops-team> <!here> <#C1|x>'
  finds "pass: --mrkdwn resolves <@handle>"      '' 'hi <@alice>' raw
  finds "pass: an email"                         '' 'alice@example.com, bob_@alice.com, a.b+c@alice.io'
  finds "pass: a mail link"                      '' '<mailto:x@alice.io|@alice>'
  finds "pass: a fediverse handle"               '' '@alice@mastodon.social'
  finds "pass: a package scope"                  '' 'npm i @types/node, node_modules/@types/node'
  finds "pass: a longer word"                    '' '@alice-bot @alicea @alice_x @alice.dev @here-doc @channels'
  finds "pass: an assignment"                    '' 'Owner=@alice'
  finds "pass: a URL"                            '' 'https://medium.com/@alice/post'
  finds "pass: a link label"                     '' '[@alice](https://github.com/alice)'
  finds "pass: inline code"                      '' "use $tick@alice$tick or $tick$tick@here $tick x$tick$tick"
  finds "pass: a code fence"                     '' "$tick$tick${tick}py$nl@channel$nl@alice$nl$tick$tick$tick"
  finds "pass: a tilde fence"                    '' "~~~$nl@alice$nl~~~"
  finds "pass: a deactivated person"             '' '@Carol'
  finds "pass: a disabled group"                 '' '@old'
  finds "pass: a first name alone"               '' '@Bob can you look'
  finds "pass: an unknown name"                  '' '@octocat'
  finds "pass: a one-letter name"                '' '@J'
  finds "pass: a bare @"                         '' 'meet @ 5pm, @, @@, 3@4 @'
  finds "pass: empty text"                       '' ''

  # A long body against a big directory.
  jq -n '[range(5000) | {("U9" + tostring): {n: ("Person " + tostring), r: "", h: ("p" + tostring)}}] | add' \
    > "$STUB_STATE/users"
  local long; long=$(jq -rn '[range(700) | "word a@b.io text"] | join(" ")')
  finds "scale: 12000 characters, 5000 people" 'Person 4999' "$long @Person 4999"
}

mention_action_tests(){
  echo "== mentions: through the binary =="
  local out capf link=https://x.slack.com/archives/C100/p1700000300000100

  stub_reset
  out=$(cli send '#general' 'hi @Bob Tan' 2>/dev/null)
  want   "send: a plain name is refused"          "$out" 'code="plain_mention" action="recover"'
  want   "send: the error gives the form to use"  "$out" '@Bob Tan -&gt; &lt;@U2&gt; (Bob Tan)'
  want   "send: the error names the way out"      "$out" '--plain-at'
  unsent "send: a refused message is not posted"  'chat.postMessage'
  stub_reset
  oerr   "send: a plain name beside a real mention is refused" plain_mention \
         cli send '#general' '<@U2> and @alice'
  stub_reset
  xml    "send: the corrected text is posted" '<sent' send '#general' 'hi <@U2>'
  sent   "send: a real mention goes out unchanged" 'markdown_text=hi <@U2>'
  unsent "send: a real mention reads no group list" 'usergroups.list'
  stub_reset
  xml    "send: --plain-at posts the text" '<sent' send '#general' 'hi @Bob Tan' --plain-at
  sent   "send: --plain-at keeps the text" 'markdown_text=hi @Bob Tan'
  unsent "send: --plain-at skips the directory" 'users.list'
  stub_reset
  xml    "send: after --, --plain-at is text" '<sent' send '#general' -- 'x' --plain-at
  sent   "send: the flag text is posted" 'markdown_text=x --plain-at'
  stub_reset
  oerr   "send: --mrkdwn is checked too" plain_mention cli send '#general' 'hi @alice' --mrkdwn
  stub_reset
  xml    "send: --mrkdwn allows <@handle>" '<sent' send '#general' 'hi <@alice>' --mrkdwn
  stub_reset
  oerr   "send: a name split over arguments" plain_mention cli send '#general' hi @Bob Tan

  # Text without "@" makes no extra call, so the common send does not change.
  stub_reset
  xml    "send: text without @ is posted" '<sent' send '#general' 'hello'
  unsent "send: text without @ reads no directory" 'users.list'
  unsent "send: text without @ reads no groups"    'usergroups.list'
  stub_reset
  xml    "send: an unknown @name is posted" '<sent' send '#general' 'thanks @octocat'
  sent   "send: an unknown @name is kept" 'markdown_text=thanks @octocat'
  stub_reset
  xml    "send: an email is posted" '<sent' send '#general' 'mail alice@example.com'
  unsent "send: an email reads no groups" 'usergroups.list'

  stub_reset
  out=$(cli send '#general' 'cc @platform' 2>/dev/null)
  want   "send: a group gets the group form" "$out" '&lt;!subteam^S01&gt; (group platform)'
  stub_reset
  out=$(cli send '#general' '@here lunch' 2>/dev/null)
  want   "send: @here gets the broadcast form" "$out" '&lt;!here&gt; (only if the user asked'
  stub_reset
  out=$(STUB_VARIANT=ambiguous-exact cli send '#general' 'hi @Sam' 2>/dev/null)
  want   "send: a shared name asks for the person" "$out" 'Sam (U1), Sam (U2): ask the user which one'

  # A failed lookup must not stop a message that was good before.
  stub_reset
  out=$(STUB_FAIL=users.list cli send '#general' 'hi @octocat' 2>/dev/null)
  want   "send: no directory, still posted" "$out" '<sent'
  stub_reset
  out=$(STUB_FAIL=usergroups.list cli send '#general' 'hi @octocat' 2>/dev/null)
  want   "send: no group list, still posted" "$out" '<sent'
  stub_reset
  out=$(STUB_VARIANT=nousers cli send '#general' 'hi @alice' 2>/dev/null)
  want   "send: no users:read scope, still posted" "$out" '<sent'
  stub_reset
  out=$(STUB_TOKEN='' cli send '#general' 'hi @octocat' 2>/dev/null)
  want   "send: no token still says no_token" "$out" 'code="no_token"'

  # The check runs before anything is visible.
  stub_reset
  capf="$STUB_ROOT/caption.txt"; echo data > "$capf"
  oerr   "send: a caption is checked" plain_mention cli send '#general' 'see @alice' --file "$capf"
  unsent "send: a refused caption uploads nothing" 'getUploadURLExternal'
  stub_reset
  oerr   "send: a threaded caption is checked" plain_mention \
         cli send '#general' 'see @alice' --file "$capf" --thread 1700000300.000100
  stub_reset
  xml    "send: a threaded caption is raw, so <@handle> passes" '<sent' \
         send '#general' 'see <@alice>' --file "$capf" --thread 1700000300.000100
  stub_reset
  oerr   "send: a group DM is checked" plain_mention cli send @alice --with U2 -- 'hi @Bob Tan'
  unsent "send: a refused group DM is not opened" 'conversations.open'
  stub_reset
  xml    "send: @name as the target still works" '<sent' send '@alice' 'ping'

  stub_reset
  oerr   "edit: a plain name is refused" plain_mention cli edit "$link" 'now @Bob Tan'
  unsent "edit: a refused edit changes nothing" 'chat.update'
  stub_reset
  xml    "edit: --plain-at edits" '<edited' edit "$link" 'now @Bob Tan' --plain-at
  stub_reset
  oerr   "schedule: a plain name is refused" plain_mention cli schedule '#general' 'hi @alice' --at +30m
  unsent "schedule: a refused message is not scheduled" 'chat.scheduleMessage'
  stub_reset
  xml    "schedule: --plain-at schedules" '<scheduled' schedule '#general' 'hi @alice' --at +30m --plain-at
}

mention_tests(){ mention_rule_tests; mention_action_tests; }

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  mention_tests; stub_cleanup; summary
fi

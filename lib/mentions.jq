# Finds "@Name" text that names a real person, group or broadcast but is not a
# mention. Slack posts that as plain text and answers ok, so nobody is notified.

# Drop every part of a message where an "@" is not a failed mention: code, real
# mentions, links and URLs. \u0001 stands in, so the text around it stays apart.
# With --mrkdwn ($raw) Slack also resolves <@handle>; Markdown keeps that as text.
def without_markup($raw):
    gsub("(?:(?<=\\n)|\\A)~~~[\\s\\S]*?\\n~~~"; "\u0001") |
    gsub("(?<!`)(?<t>`{3,})(?!`)[\\s\\S]*?(?<!`)\\k<t>(?!`)"; "\u0001")
  | gsub("(?<!`)(?<t>`{1,2})(?!`)(?:(?!\\n[ \\t]*\\n)[\\s\\S])*?(?<!`)\\k<t>(?!`)"; "\u0001")
  | gsub("<@[UW][A-Z0-9]+(?:\\|[^<>\\n]*)?>"; "\u0001")
  | (if $raw then gsub("<@[^<>\\s]+>"; "\u0001") else . end)
  | gsub("<(?:[#!]|https?:|mailto:|tel:)[^<>\\n]*>"; "\u0001")
  | gsub("!?\\[[^\\]\\n]*\\]\\([^)\\n]*\\)"; "\u0001")
  | gsub("https?://[^\\s<>\u0001]+"; "\u0001");

# The text after each "@" that can start a mention. Not one: an email or a handle
# at a host (a@b), a path (x/@types), an assignment (Owner=@me).
def after_ats:
    . as $s
  | [ match("(?<![A-Za-z0-9%+=@-])(?<![A-Za-z0-9]_)(?<![A-Za-z0-9_]/)@(?=[^\\s@])"; "g").offset ]
  | map($s[. + 1 : . + 101]);

# Does the word go on after the name? "@alice" is not in "@alice-bot",
# "@alice.dev", "@alice/pkg" or "@alice@host".
def word_goes_on: test("^(?:[A-Za-z0-9@]|[_./-][A-Za-z0-9])");

# The entries of $names ({key, …}, key in lower case) with the longest key that $rest
# starts with. Longest first, so "@Alice Lee" is not read as "@Alice".
def longest_match($rest; $names):
    ($rest | ascii_downcase) as $low
  | [ $names[] | .key as $k | select($low | startswith($k))
      | select($rest[($k | length):] | word_goes_on | not) ]
  | (map(.key | length) | max) as $len
  | map(select((.key | length) == $len));

# $users: the directory map, id to {n, r, h, d}. $groups: usergroups.list rows.
# Output: {found: [{text, kind, to: [{id, name}]}], unknown: <count>}
def plain_mentions($users; $groups; $raw):
    [ $users | to_entries[] | select(.value.d != true)
      | .key as $id | (.value.n // .value.r // $id) as $name
      | ([.value.n, .value.r, .value.h] | map(select(type == "string" and length > 1) | ascii_downcase) | unique[])
      | {key: ., id: $id, name: $name} ] as $people
  | [ $groups[] | select((.date_delete // 0) == 0) | .id as $id | (.handle // .name // $id) as $name
      | ([.handle, .name] | map(select(type == "string" and length > 1) | ascii_downcase) | unique[])
      | {key: ., id: $id, name: $name} ] as $teams
  | [ without_markup($raw) | after_ats[] | . as $rest
      | if test("^(?:here|channel|everyone)(?![A-Za-z0-9])") and (test("^[a-z]+[_./@-][A-Za-z0-9]") | not)
        then (capture("^(?<w>[a-z]+)").w) as $w | {text: $w, kind: "broadcast", to: [{id: $w, name: $w}]}
        else longest_match($rest; $people) as $p
           | if ($p | length) > 0
             then {text: $rest[:($p[0].key | length)], kind: "user", to: ($p | map({id, name}) | unique)}
             elif test("^[UW](?=[A-Z]*[0-9])[A-Z0-9]{8,}(?![A-Za-z0-9_-])")
             then (capture("^(?<i>[A-Z0-9]+)").i) as $i | {text: $i, kind: "user", to: [{id: $i, name: $i}]}
             else longest_match($rest; $teams) as $g
                | if ($g | length) > 0
                  then {text: $rest[:($g[0].key | length)], kind: "group", to: ($g | map({id, name}) | unique)}
                  else {kind: "unknown"} end
             end
        end ] as $all
  | {found: ([ $all[] | select(.kind != "unknown") ] | unique_by(.text | ascii_downcase)),
     unknown: ([ $all[] | select(.kind == "unknown") ] | length)};

# One instruction for each find, for the <next> of the error.
def mention_fix:
    if (.to | length) > 1
    then "@" + .text + " matches " + ([.to[] | .name + " (" + .id + ")"] | join(", ")) + ": ask the user which one"
    elif .kind == "broadcast"
    then "@" + .text + " -> <!" + .text + "> (only if the user asked to notify everyone)"
    elif .kind == "group"
    then "@" + .text + " -> <!subteam^" + .to[0].id + "> (group " + .to[0].name + ")"
    else "@" + .text + " -> <@" + .to[0].id + "> (" + .to[0].name + ")" end;

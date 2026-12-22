---
name: slacker-sh
description: >-
  Use when the user wants to read, search, or act on Slack from the terminal,
  even when they don't say the word "Slack." Triggers include a pasted Slack
  permalink (slack.com/archives/…); a #channel, thread, DM, or person referred to
  by name; or asks like "catch me up on #incidents", "what did Alice say in #eng",
  "search Slack for the deploy postmortem", "reply in that thread", "post this to
  #team", "react to her message", "DM Bob", or "who is @carol, is she online?". It
  covers reading channels, threads, and DMs, cross-channel search, people and
  channel lookups, reading files and canvases, editing Slack List rows, and posting, editing, reacting,
  pinning, scheduling messages, and starting group DMs when sending. Prefer it over raw Slack Web API calls or a
  Slack MCP: each command returns one fully-resolved result in a single call.
---

# slacker.sh

A CLI of agent-friendly Slack actions. Each action is one *intention* (e.g. "show
me what's happening in #channel") composed from several Slack Web API calls and
rendered as one resolved **XML** payload. You don't chase IDs: names, mentions,
links, reactions, files, and timestamps come back already decoded; thread sizes
are shown, and a full thread is one more call away.

## Running it

`install.sh` puts `slacker.sh` on your PATH, so call it by name:

```sh
slacker.sh whois @yourname     # smoke test (your own Slack handle) -> a <user> record
```

Call `slacker.sh` by name so the environment can select the installed
executable. If a managed environment refuses a call, report the refusal
and stop. Do not retry through another path or the raw Slack API.

The script does also live in this skill's directory, next to this SKILL.md (with
its `lib/` and `actions/`). That path is the recovery step for exactly one
symptom, `command not found`. See **Troubleshooting**.

Don't fall back to raw `curl`/the Slack API or a Slack MCP — the one-shot
resolved XML is the whole point. If a command fails, see **Troubleshooting**.

The active workspace comes from the environment (`SLACKER_SH_WORKSPACE`), never
a per-command flag. Workspaces are configured as `SLACKER_SH_TOKEN_<name>` in
`.env` (the plain `SLACKER_SH_TOKEN` is the default workspace); setting
`SLACKER_SH_WORKSPACE=<name>` selects that workspace's token, unset uses the
default. `workspaces` lists what is configured and which one is active.

## Actions

Quick reference — the common path from intent to command (prefix each with
`slacker.sh`):

| Task | Command |
|---|---|
| Catch up on a channel | `read-channel '#chan' --since 7d` |
| Export a whole channel or DM | `read-channel C123 --export --before <snapshot-ts>`, then resume the returned cursor; page each discovered thread with `read-message --export` |
| Read workspace users, groups or public channels | `directory users`, `directory groups`, `directory channels` |
| List every channel and DM, archived included | `list-conversations` |
| Read a thread from a link | `read-message <permalink>` |
| Search | `search "deploy postmortem" --in #chan --from @user` |
| Look up a person | `whois @name --channels` |
| Read an attachment / canvas / list | `read-file <permalink>` · `read-canvas '#chan'` · `read-list <permalink>` |
| Find a file by name | `find-files rate-sheet --in #chan --since 7d` |
| Put a table in a canvas | `create-canvas '#chan' --title T --markdown-file t.md` |
| Set cells in a list row | `edit-list <permalink> --where 'Name^=sit-cs-f:' --set 'Name=sit-cs-f: @me'` |
| Post, or DM a person | `send <#chan\|@user> "text"` |
| Reply in a thread | `send '#chan' "text" --thread <permalink>` |
| Mention a person in the text | `whois @name` for the id, then `send '#chan' 'Hi <@U03ABC>'`; a plain `@name` notifies nobody |
| React / pin / edit / delete | `react\|pin\|edit\|delete <permalink> …` |
| Set your own profile status | `status "heads down" --emoji dart` · `status --clear` |
| Schedule for later | `schedule '#chan' "text" --at +2h` |

Full flags below (or run any action bare to print its usage).

**Read (safe — no side effects, use freely):**

| Command | What it does |
|---|---|
| `read-channel <#ch\|@user\|id> [--since <date|7d>] [--before <ts|date>] [--limit N] [--threads] [--reply-cap N]` | channel/DM history; threads shown as `replies="N"`, `--threads` to inline them; `--before` reads only messages older than that ts; `--export` is the bounded collector mode described below |
| `list-conversations` | every channel, DM and group DM this token can see, archived included. Each row has `type` (`public_channel`, `private_channel`, `im` or `mpim`), a `name` (a DM has `user` instead) and `members`; `archived="true"` and `member="true"` appear only when true |
| `read-message <permalink\|--channel <ch> --ts <ts>> [--no-thread]` | one message with optional thread context; `--no-thread` returns just that message; buttons/context/inputs render as `<blocks>` |
| `search <query> [--in #ch] [--from @user] [--since <date|7d>] [--limit N] [--page N]` | enriched cross-channel search |
| `whois <@user\|name\|id\|email> [--channels]` | person dossier: name, presence, dnd, tz, and (with `--channels`) the channels the user belongs to |
| `channel-info <#ch\|id>` | topic, purpose, members, pins |
| `read-file <permalink\|Fid>` | Slack-hosted attachment: text inlined (first 64 KB, full text saved to cache past that), binary saved to cache, a Slack List routed to `read-list` |
| `read-canvas <Fid\|permalink\|--channel <ch>>` | canvas content as readable text |
| `read-list <Fid\|permalink> [--limit N]` | Slack List rows as a markdown table, ids resolved to names and option labels |
| `find-files [<name>] [--in <#ch>] [--from <@user>] [--type <t>] [--since <date\|7d>] [--limit N]` | find files by name, channel, owner, type or date; the name match is local (Slack has no file-name search), so an incomplete scan reports itself with `<more>` |
| `directory users\|channels [--cursor <cursor>]` | one page of users or active public channels, including stable IDs |
| `directory groups` | all user groups, including disabled groups, with member IDs |
| `usergroup [<@handle\|name\|S-id>]` | list user groups, or expand one to members |
| `workspaces` | list configured workspaces and the active one |

**Mutate (observable to other people — confirm first, see below):**

| Command | What it does |
|---|---|
| `send <#ch\|@user> [--] <text> [--thread <link>] [--broadcast] [--no-unfurl] [--mrkdwn] [--plain-at] [--file <path>]… [--with <@user>]…` | post a message; --with starts/resumes a group DM |
| `edit <permalink\|--channel/--ts> <text> [--mrkdwn] [--plain-at]` | edit your own message |
| `delete <permalink\|--channel/--ts>` | delete your own message |
| `react <permalink\|--channel/--ts> <emoji> [--remove]` | add/remove a reaction |
| `pin <permalink\|--channel/--ts> [--remove]` | pin/unpin a message |
| `status <text> [--emoji <name>] [--expires <when>]` \| `status --clear` | set or clear your own profile status (100 characters max) |
| `schedule <#ch\|@user> <text> --at <when> [--plain-at] \| --list \| --cancel <id> --channel <ch>` | scheduled messages (`when`: epoch, `YYYY-MM-DD HH:MM` in local time, the same with `Z` or `+08:00` at the end, or `+30m`) |
| `create-canvas <#ch\|id> --title <title> [--markdown-file <path>]` | create a channel canvas; the body goes in the same call, so there is no half-made canvas |
| `edit-canvas <canvas-id\|permalink> --markdown-file <path> [--append]` | replace a canvas's whole content, or append with `--append` |
| `delete-canvas <canvas-id\|permalink>` | delete a canvas permanently. There is no undo |
| `edit-list <Fid\|permalink> --where <Col=value\|Col^=prefix> [--expect <Col=value>]… --set <Col=value>…` | set cells in the one row `--where` matches, then print that row read back. Needs `lists:write` |

Message text is standard **Markdown** by default (`**bold**`, `[label](url)`,
`- lists`) — Slack renders it. `--mrkdwn` sends raw Slack mrkdwn instead; see
Gotchas for why Markdown is the better default.

Text that starts with a dash needs `--` first, or it parses as a flag:
`send '#chan' -- '- first item'`. That covers a message opening with a Markdown
bullet, which is the common case. `--` works in `send`, `edit`, `schedule` and
`status`, and everything after it is text.

## Mentioning people in a message

**`@Name` in message text never notifies anyone.** Slack posts it as plain text
and still answers `ok`. This holds for a full name, a handle and `@here`, with or
without `--mrkdwn`. `@name` works only as a command *target* (`send @alice …`),
where slacker.sh looks it up.

| To mention | Write in the text | Get the id from |
|---|---|---|
| a person | `<@U03ABC>` | `whois <name\|email>`, or `id=` on a message they wrote |
| a user group | `<!subteam^S012ABC>` | `usergroup` |
| everyone active, or everyone in the channel | `<!here>`, `<!channel>` | no id; only when the user asked for it |

```sh
slacker.sh whois 'Alice Lee'          # -> <user id="U03ABC" …>
slacker.sh send '#general' 'Hi <@U03ABC>, the build is green.'
```

Check the final text before every `send`, `edit` and `schedule`:

1. Find each `@` in it. If it is meant to notify someone, replace it with the
   form above. Leave emails, package names and handles of another site as they
   are. If `whois` does not find a name in text the user gave you, send it as it
   is and say so in your reply.
2. Take each id from a lookup in this session. Do not guess: Slack accepts an id
   that does not exist. If `whois` reports an ambiguous name, ask the user.
3. Keep the mention out of backticks and code fences, where it stays plain text.
   Keep the text in single quotes, so the shell does not read `<`, `>` or `!`.

Do this check before you send, because a read cannot do it afterwards: reads show
both `<@U03ABC>` and a plain `@Alice Lee` as `@Alice Lee`. For the same reason,
text copied from a read has lost its mentions. Put the ids back before you `send`
or `edit` it.

`send`, `edit` and `schedule` also refuse a plain `@Name` that is exactly the name
or handle of a person or a group, a bare `@U…` id, or `@here`
(`code="plain_mention"`). Nothing is posted. The `<next>` gives the form for each
one: check that it is the person meant, then run the command again. Add
`--plain-at` only when nobody should be notified, such as in text about a handle.
Do not add it only to get past the error. The check does not see a first name
alone (`@Bob` for Bob Tan), so your own check still counts.

If a message went out with a plain `@Name`, do not count on `edit` to notify the
person: that is not verified. Tell the user, and offer a new reply that carries
the real mention.

## Sending to group chats

```sh
slacker.sh send @alice --with @bob --no-unfurl -- 'Hello both'
slacker.sh send @alice --with @bob --with @carol -- 'Hello everyone'
```

`--with` adds a person to the first send target; repeat it for more people.
Targets can be handles, quoted names, user IDs or emails. The complete audience
is resolved before opening: ambiguous names and known deactivated accounts are
rejected, duplicate identities and the token owner are removed, and 1–8 other
people are required. The caller is included automatically. Slack resumes an
existing DM for the exact same people, regardless of order.

Only personal targets are accepted with `--with`; do not combine it with a
channel, conversation ID, message link, `--thread` or `--broadcast`. To send to
an existing group or thread, use its conversation ID normally without `--with`.
The command needs a message or `--file`; it does not expose an open-only action.
It verifies the exact member set before sending any message or file. It never
infers participants from message history; for external people absent from the
directory, use their exact user ID or an email Slack can look up.

A successful group-mode `<sent>` includes `type="im|mpim"`,
`members_verified="true"` and resolved `<member id="…" name="…"/>` children.
If the conversation opened but verification or sending failed, the command
fails with one structured `<error>` containing `<opened id="…"/>`. Nothing is
sent when membership cannot be verified. **Include the returned conversation ID
in your reply to the user**, even when the error is a permission blocker. State
separately that the conversation opened and what delivery was confirmed or
failed; for example, "Group DM G123 opened, but the message was not sent because
chat:write is missing." Do not claim delivery from an opened receipt. Inspect
the returned ID and any partial delivery before a later retry; do not reopen
the group or retry blindly. A failed send does not mean no group exists.
Existing sends without `--with` keep their behavior and receipt format.

Group opening needs `mpim:write` (individual DMs use `im:write`); membership
read-back needs `mpim:read` / `im:read`. Existing installs may need the new
`mpim:write` grant; see `reference/setup.md`. Permission and Slack Connect
restrictions never trigger a different destination or split individual DMs.
Group creation and sending are exercised with offline fixtures only.

## Reading the output

Everything is well-formed XML on stdout, already resolved. A read looks like:

```xml
<channel name="general" id="C0743D6UF">
  <message author="Alice Lee" id="U03ABC" time="2026-06-14 10:02" ts="1718359320.001" replies="2">
    <text>shipping today, thanks @Bob and #release-mgmt</text>
    <reactions><reaction emoji="rocket" count="2" by="Bob, Carol"/></reactions>
  </message>
</channel>
```

`workspaces` is config introspection, not a read — it lists every configured
workspace and the active one:

```xml
<workspaces active="work">
  <workspace name="default"/>
  <workspace name="work"/>
</workspaces>
```

`active` names the selected workspace (or `default` when no selector is set).
If the selector names a workspace that isn't configured, `active` is empty and
`broken="<name>"` names the misconfiguration.

Lean on these markers instead of guessing:

- `replies="N"` on a `<message>` — thread size. It is *not* inlined by default;
  drill in with `read-message <permalink>` or re-run `read-channel --threads`.
- `target="true"` — the specific message a permalink pointed at when thread
  context is rendered. Single-message output, including `--no-thread`, has no
  target marker. Always compare the returned message's `ts` with the requested
  timestamp; a successful command alone does not prove it returned that message.
- `bot="true"` / `deactivated="true"` — author is an app or a deactivated user.
- `<more …/>` — pagination or truncation; widen with `--limit` / `--since` /
  `--reply-cap`. On `read-channel` it carries `next_before=`, the ts to pass as
  `--before` for the next older page. On `read-file` it carries a `path=` to the
  full text instead.
- `<file … deleted="true"/>` — a tombstone for a removed attachment.

**Every run prints exactly one XML document to stdout** — the payload on success,
or an `<error>` on failure (the exit code is non-zero too). Parse stdout the same
way every time. An error looks like:

```xml
<error command="read-channel" code="channel_not_found" action="escalate">
  <message>channel '#proj-x' not found, so the name is not in the workspace directory. A Slack Connect channel hosted in another workspace may be absent from it.</message>
  <next>Ask the user for the channel id (Cxxxx) or a permalink, then retry.</next>
</error>
```

Act on the `action` attribute:

- `recover` — do what `<next>` says (reformat the date, split an over-long
  message, pass a permalink) and run the command again.
- `escalate` — stop and surface it to the user. It needs something only they can
  supply (a channel/user id, an email, an OAuth scope, a valid token, channel
  membership); don't retry the same call blindly.

`code="write_uncertain"` means that Slack gave no clear answer to a write, so the
change may already be there. Read the target first. Run the command again only if
the change is missing. `code="interrupted"` means the same for a write that a signal
stopped.

Progress notes and token warnings go to **stderr** and can be ignored; set
`SLACKER_SH_VERBOSE=1` if you want the cache-build chatter.

### Read the workspace directory

Use `slacker.sh directory users` for user IDs, names, titles, time zones,
bot, guest and deactivation flags, and email addresses when permitted.
Treat the result as private. `slacker.sh directory channels` lists active
public channels with their member counts and purposes. Both commands
request up to 200 records at a time. Continue with `--cursor` and the exact
`next_cursor` from the `<directory>` element until it is empty, even on an
empty page. Keep the same workspace and collection between calls.

`slacker.sh directory groups` returns a single collection. Join each
`<member id="…"/>` to a user by ID. A group's `deleted` attribute records
its deactivation timestamp, or zero for an active group. Stop on errors
or repeated cursors and keep the previous complete snapshot.

### Export a full history

For a durable collector, use **`--export`**. It changes the result to a versioned
page receipt and makes exactly one Slack API attempt per invocation, with no
retries, a 10-second connect timeout and 55-second transfer timeout. It does not
refresh caches, resolve unknown people through the network, fetch metadata, or
run the git update check. Existing cache maps supply names when available;
unresolved stable IDs remain visible. Ordinary reads keep their current behavior.

```sh
slacker.sh list-conversations --export --limit 200
slacker.sh read-channel C123 --export --before 1792680561.305979 --limit 200
slacker.sh read-message --export --channel C123 --ts 1700000300.000100 \
  --before 1792680561.305979 --limit 200
```

- Inventory includes public/private channels, DMs, group DMs and archived
  conversations. Each result is `<conversations inventory_page="true"
  page_complete="true" pages="1" api_requests="1" count="N" has_more="…">`.
  `page_complete` certifies this response, not the whole enumeration. A DM keeps
  its stable `user_id` beside the cached display name.
- History is `<channel schema_version="1" history_page="true" export="true"
  api_requests="1" before="…" after="…" limit="…" count="…" has_more="…"
  history_limited="true|false|unknown">`. Messages retain `thread_ts`, including
  broadcast replies. Optional `--after TS` is exclusive and exact.
- Thread pages are `<channel schema_version="1" reply_page="true" export="true"
  api_requests="1" root_ts="…" before="…" limit="…" count="…" has_more="…"
  history_limited="…">`. Pass the **known root**, never an arbitrary reply or a
  guessed timestamp. Every returned parent/reply is a top-level `<message>`
  retaining its author ID, edit flag, timestamp and thread association.

All three include `<paging cursor_in="…" next_cursor="…"/>`. Resume a nonempty
`next_cursor` with `--cursor`, preserving channel, root, cutoff, lower bound and
limit exactly; bind those arguments to the saved job. History also supplies an
exact `next_before` (the oldest returned message), for an explicit timestamp
restart if needed. Do not combine `next_before` with an old cursor. Reply pages
supply `observed_through`, `order="ascending"`, `parent_context="true"` and
`upper_bound_exclusive="true"`; they have no timestamp-resume substitute.

Use `has_more`, echoed by `<more>` when true, to determine whether a job is
complete. Persist the page and its source hash atomically **before** advancing
the checkpoint. A failed call emits only `<error>` and exits nonzero; it never
emits a success checkpoint. Rate-limit errors explicitly say no retries were
made. The caller owns shared rate pacing, request/record/time budgets, stop
decisions, cursor-cycle detection across pages, and deduplication after an
explicit restart. Inventory callers must follow every cursor and aggregate the
page receipts before claiming complete inventory.

Limits are 1..200 per API page. Slack can return a thread parent in addition to
up to `limit` replies, so reserve **limit + 1** records for a reply invocation.
An oversized, duplicate, out-of-window, wrong-thread, unordered reply, malformed,
or nonadvancing page is rejected. Missing `is_limited` is recorded as unknown;
it is not evidence of unlimited retention. These are rendered-message exports,
not byte-for-byte raw JSON or attachment downloads.

`--threads`, `--reply-cap`, relative dates, permalinks, and target names are not
accepted in export mode. The ordinary composite `read-channel --threads` is a
best-effort interactive read and can omit failed threads; it is not a replacement
for explicit reply-page completion and failure accounting.

### Recover a reply read with its known root

A reply permalink can omit `thread_ts`. Channel history may not contain the
reply, so a bare link can return `message_not_found` even when the thread is
readable. If the root timestamp is already known from the source thread or a
send receipt, recover as follows:

1. Keep the channel and `/p...` reply timestamp unchanged. Add the known root as
   `thread_ts` in the permalink's query string (`?` for the first parameter,
   `&` after existing parameters). Never guess a root timestamp.
2. Retry the same `read-message` command and flags once. If the original link
   already supplied `thread_ts`, or the qualified read still fails, stop and
   report the error. Do not search other roots to make it succeed.
3. Check the returned outer message's `ts` against the reply timestamp. With
   thread context, also check `target="true"` and the expected root in the
   thread. With `--no-thread`, check `ts`; no target marker is emitted.

For example, with an already-known root of `1700000300.000100`:

```sh
slacker.sh read-message 'https://x.slack.com/archives/C100/p1700000310000100?thread_ts=1700000300.000100' --no-thread
```

This recovery applies to missing context, not authorization failures. Stop on
permission, membership, scope, token, or allowlist denials. Do not switch tools,
identities, credentials, or workspaces to recover a denied read.

## Mutation discipline

The mutate actions are visible to other people, so treat them with care:

- **Confirm the target and text before sending** unless the user has clearly
  asked you to send right now. Echo back *what* you'll post and *where*.
- **Check every mention before sending.** `@Name` in the text notifies nobody;
  write `<@U…>`. See *Mentioning people in a message*.
- **Never post to a channel the user didn't name.** Resolve `#channel`/`@user`
  exactly; if a name is ambiguous, ask rather than guess.
- To test posting/reacting without bothering anyone, target your **own DM**
  (`send @your-handle …`, using your own Slack handle) — no audience but you.
- `edit`/`delete` only work on *your own* messages (it's a user token).
- **`delete-canvas` has no undo.** Slack is explicit that a deleted canvas cannot
  be recovered. Resolve the id and confirm the target first, and after a
  `canvas_not_found` stop rather than trying the next candidate: guessing at a
  destructive call is how the wrong canvas gets deleted.
- **`edit-list` writes over a cell, with no history to restore from.** It
  writes only when `--where` matches exactly one row; two or none is an
  `<error>` and nothing is written. When the cell holds something another
  person set, such as a lock or an owner, pass `--expect` with the value you
  read. If the cell changed since, the result is `list_cell_changed` and
  nothing is written. Report that to the user; do not retry without `--expect`.

## Gotchas

Environment facts that defy reasonable assumptions — read these before you act:

- **A bare `read-channel` returns the channel's *entire* history** (huge on an old
  channel). For a "catch me up" / "what's recent" ask, scope it with `--since` —
  a date (`--since 2026-06-01`) or a relative span (`--since 7d`, `2w`, `24h`).
- **Threads are not inlined by default** — a `<message>` only carries
  `replies="N"`. See the replies with `read-message <permalink>` or re-run
  `read-channel --threads` (one API call per thread; it honors `--since`). Only
  ask for `--threads` when the replies actually matter.
- **A canvas table renders only from contiguous rows.** Slack's canvas markdown
  ends the table at the first blank line, and the `|` then come out as ordinary
  text. The API still answers `ok`, so the canvas is created holding prose you did
  not intend, and `read-canvas` cannot tell you: it flattens a real table and a
  pipe paragraph to the same text. Keep the header, the separator and the data
  rows on consecutive lines, with a blank line before and after the table. Cell
  padding is irrelevant; Slack's own examples show both `|a|b|` and `| a | b |`.
  `create-canvas` and `edit-canvas` refuse a split table before the write
  (`code="table_not_contiguous"`), so a body built by joining rows with a blank
  line is caught rather than stored.
- **A channel may already have a canvas.** Slack can answer
  `channel_canvas_already_exists`, which is not transient, so retrying cannot
  succeed: read the existing id with `channel-info` and write to it with
  `edit-canvas`. A DM does not behave this way; a second `create-canvas` there
  simply makes another canvas.
- **`whois --channels` lists the public channels the target is *in*, not the ones
  you share** — Slack returns all their public channels even if you're not a
  member; private channels appear only where you both are. Don't call the list
  "channels in common."
- **`search` ranks by recency and matches loosely** — `total=` is a raw match
  count, not a relevance score, and tangential hits sneak in. Read the top
  results and judge relevance yourself; narrow with `--in` / `--from` / `--since`.
- **`search --since` is day-granular, unlike `read-channel --since`** — it maps to
  Slack's `after:`, which only understands calendar days. It takes the same inputs
  (`2026-06-01`, `7d`, an epoch) and is inclusive of the day you name, but a
  sub-day span like `24h` still widens to the whole day. For a precise cutoff,
  filter the returned `time=` values yourself.
- **Markdown-by-default is deliberate** — Slack renders `**bold**`, `[label](url)`,
  `- lists`, and it works even when the markup hugs CJK (`這是**粗體**字`).
  `--mrkdwn` sends raw Slack mrkdwn (`*bold*`), which needs spaces around the
  markers and breaks against CJK — don't reach for it just for emphasis.
  All three emphasis markers, `*b*`, `_i_` and `~s~`, need a boundary on both
  sides or Slack prints them literally. A boundary is whitespace, a line start or
  end, or half-width ASCII punctuation. Neither CJK characters nor full-width
  punctuation qualify, so `*粗體*。`, `_斜體_，` and `~刪除~：` all fail the same way
  `*粗體*字` does. U+3000 is the one full-width character that works, being
  whitespace. Code spans follow a looser rule: full-width punctuation *is* a
  boundary for a backtick, so `` `CLAUDE.md`。 `` renders, but a CJK character
  against the backtick still breaks it, so ``前面`target_date`後面`` does not.
  Nothing rewrites your text to fix this. The
  protection is which parser Slack runs: the default path hands it Markdown
  (`markdown_text`, or a `type:"markdown"` block when a signature is configured)
  and the conversion happens server-side, where the boundary rule never applies.
  `--mrkdwn` switches to the legacy mrkdwn parser, so on CJK it opts out.
  Write `**粗體**` and let the default path run. If you are pinned to `--mrkdwn`,
  add a half-width space on the affected side, which usually means dropping the
  full-width comma or period that follows the marker.
- **Never hand-build Block Kit for a post.** `send`'s default converts your
  Markdown server-side, so `**bold**` becomes a real bold style and a two-space
  indented `- item` becomes a real `rich_text_list` with `indent: 1`. A `rich_text`
  block you assemble yourself does not parse mrkdwn: the `*` stay literal and the
  nesting flattens, because a `•` you typed is just a character. Write Markdown and
  let `send` do it.
- **`.text` and blocks hold the same formatting in two notations.** `.text` is a
  fallback the sender writes, and an app that builds its own blocks often flattens
  it (every newline becomes a space). When that happens slacker.sh renders the
  `rich_text` blocks instead: line breaks, bullets, list indent, and emphasis
  markers re-emitted from the style flags (`code` becomes backticks; bold, italic
  and strike become `*…*`, `_…_`, `~…~`). A line starting with `•` is a common
  trigger, because Slack stores it as a list, but any flattened `.text` with
  blocks takes this path. A read-back still isn't proof of how Slack renders the
  message for a human, so don't verify your own formatting from one.
- **Message text is not a byte-exact transport.** Slack stores mentions, links
  and `& < >` as markup, and every read resolves them, inside code fences too.
  A payload that must round-trip exactly goes in `send --file` and comes back
  with `read-file`.
- **Name lookups are fuzzy** (`whois Alice`, `send @alice`): a unique exact name
  wins, else a unique substring; duplicate exact names and ambiguous substrings
  error with candidate IDs. Ask which person was intended before using an ID
  from that candidate list. Pre-resolving with `whois` does not justify guessing.
  Email lookup tries Slack's exact email endpoint first, then falls back to an
  exact message-history match on the email local-part for external users. `Uxxxx`
  ids resolve exactly.
- **`read-file` only works on Slack-hosted files.** A file that's actually an
  external link (Google Docs, Dropbox) can't be downloaded — it errors rather
  than returning content. Open its permalink instead.
- **`read-file` inlines only the first 64 KB of a text file.** Over that cap,
  the output has a `<more note="showing N of M bytes; full file saved"
  path="…"/>` line. The path holds the full text: the raw file, or the rendered
  text for HTML and email. Use `grep` or `head` on that path. Do not raise
  `SLACKER_FILE_TEXT_CAP` to inline a large log. The `size` attribute does not
  show the cut: it counts the raw bytes, and an HTML cap counts rendered text.
- **A Slack List reads whole, and needs no `lists:read` scope.** Slack's
  `slackLists.*` methods do need it, but a list's file download does not: it
  serves the column schema and every row under the same `files:read` scope the
  other reads use, in one call with no pagination. `read-list` renders that as a
  markdown table, resolving user ids to names, select ids to their option
  labels, and timestamps to dates. A cell's pipe is escaped and its newline
  folded, so one odd cell cannot break the row. Find a list with
  `find-files --type lists`: every list is *named* `list`, so the `name=`
  attribute shows its title instead. Editing a row with `edit-list` needs
  `lists:write` (not `lists:read`). `--where`, `--expect` and `--set` name
  columns as `read-list` shows them and compare against the text it shows, so
  a select takes its label, a person takes `@name`, and a date takes
  `YYYY-MM-DD`. It writes text, select, person and date columns. Adding or
  deleting a row is not supported.
- **You can read any channel you're a member of** (user token, no bot to invite),
  and a Slack permalink is the most reliable handle for `read-message`, `react`,
  `edit`, `delete`, `pin` — paste it straight in.
- **`send --file` reports the uploaded files, not the message that carries them.**
  Its `<sent>` has no `ts`, so there is nothing to pass to a follow-up `--thread`.
  To build a post with attachments plus thread replies, send the text first, keep
  that `ts`, then hang both the files and the replies off it. If the files are
  already up, recover the ts with `read-channel <ch> --limit 1`.
- **`status` caps at 100 characters, and unlike `edit` it counts characters, not
  bytes.** Slack rejects a longer `status_text` outright with `too_long` — it does
  not truncate — so 100 CJK characters (300 bytes) is a valid status. slacker.sh
  checks the length itself and answers `status_too_long` (`action="recover"`)
  without the round trip. The `<status>` result is rendered from the
  `users.profile.set` response, not from your argument, so anything Slack stores
  differently is visible. `--clear` empties the text and the emoji together; there
  is no way to clear only one. Text is plain: no Markdown, no mrkdwn, no mentions.
- **`edit` has two ceilings in two different units, and which one applies
  depends on the request.** By default `edit` sends `markdown_text` and caps at
  **12000 characters** (characters, not bytes, so 12000 CJK characters are fine).
  As soon as the request carries a `text` parameter it caps at **4000 bytes**
  instead, and both `--mrkdwn` and a configured `SLACKER_SH_SIGNATURE` add one
  (blocks need a text fallback). Bytes there, so CJK costs 3 per character and
  the ceiling lands near 1330 Chinese characters. All four numbers are measured
  against the live API, not read from a doc.
  **`send` is not an escape hatch**: `chat.postMessage` caps at the same 12000
  characters. Deleting a long message to repost it destroys the original and
  then fails. Over 12000 characters, attach it with `--file` instead.

## Troubleshooting

On failure the command prints an `<error>` to stdout (see *Reading the output*)
and exits non-zero — read its `<next>` and act per `action`. Two cases are worth
spelling out:

- **`command not found`**: the install is not on this PATH. This is the one
  case for naming the script's own path: it sits in this skill's directory,
  `<this-skill-dir>/slacker.sh` (or `$SLACKER_SH` if that is set). Nothing else
  warrants leaving the bare name.
- **`code="no_token"`** — no token configured yet (the CLI itself is fine).
  Create the Slack app and get an `xoxp-…` user token by following
  `reference/setup.md` (it uses `reference/slack-manifest.json`), then store it
  next to `slacker.sh` in this skill's directory:
  `echo 'SLACKER_SH_TOKEN=xoxp-…' > <this-skill-dir>/.env` (gitignored), or
  `export SLACKER_SH_TOKEN=xoxp-…`. Verify: `slacker.sh whois @yourname`.
  In a managed environment, ask the operator to check the configured
  workspace and credentials before creating a new token.
- **`code="unknown_workspace"`** — `SLACKER_SH_WORKSPACE` names a workspace
  whose token isn't defined (a typo, or the token was removed from `.env`).
  The `<next>` names the missing `SLACKER_SH_TOKEN_<name>` var: unset
  `SLACKER_SH_WORKSPACE` to fall back to the default token, or add the var to
  `.env`. `slacker.sh workspaces` still runs in this state and reports the
  broken selector as `broken="<name>"`.
- **`update available …`** — on stderr, not an `<error>`; the code is behind
  upstream. To update, re-run the installer, which reinstalls the latest:
  `curl -fsSL https://raw.githubusercontent.com/CJHwong/slacker.sh/main/install.sh | bash -s -- -y --update`.
  The installer also takes `--target agents|claude|codex` (or a path) and, when
  run from a terminal, detects existing installs and asks what to do.
  Silence the notice with `SLACKER_SH_NO_UPDATE_CHECK=1`.

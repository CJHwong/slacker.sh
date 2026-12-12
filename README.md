# slacker.sh

A portable, agent-friendly Slack CLI. It's plain `bash` and leans only on tools
you almost certainly already have (`jq` and `curl`), so there's no MCP server,
language runtime, or SDK to install; drop the scripts anywhere and run.

Each command is one *intention* that composes several Slack Web API calls into
one fully-resolved **XML** payload — IDs become names, mentions and links
decoded, reactions and files folded in, thread sizes shown, timestamps humanized
— so an agent gets the whole picture in one call, with no follow-up ID-chasing.

Interactive block-kit renders too: `read-message` and `read-channel` surface
buttons (with their `action_id`), context lines, inputs, images, headers, and
dividers as a `<blocks>` section under the text — so suggestion cards, approve
buttons, and their tapped state are visible without a second call.

```sh
$ slacker.sh read-channel '#general' --limit 3
<channel name="general" id="C0743D6UF">
  <message author="Alice Lee" time="2026-06-14 10:02" replies="2">
    <text>shipping the release today, thanks @Bob and #release-mgmt</text>
    <reactions><reaction emoji="rocket" count="2" by="Bob, Carol"/></reactions>
  </message>
</channel>
```

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/CJHwong/slacker.sh/main/install.sh | bash
```

The installer first warns that a piped script runs as you and asks `[Y/n]` on
the terminal. An agent or CI job has no terminal, so it passes `-y`:
`curl -fsSL https://raw.githubusercontent.com/CJHwong/slacker.sh/main/install.sh | bash -s -- -y`.

This installs the skill to `~/.claude/skills/slacker-sh` (it fetches the repo and
copies the payload). Or clone and run it yourself:
`git clone https://github.com/CJHwong/slacker.sh.git && ./slacker.sh/install.sh`.
Then add a Slack **user token** (`xoxp-…`) — follow the
[setup guide](https://github.com/CJHwong/slacker.sh/blob/main/reference/setup.md)
to create the app and get one:

```sh
echo 'SLACKER_SH_TOKEN=xoxp-…' > ~/.claude/skills/slacker-sh/.env
~/.claude/skills/slacker-sh/slacker.sh whois @yourname    # verify -> a <user> record
```

Requirements: `bash`, `jq`, `curl` (checked at startup). The installed copy is
self-contained, so you can delete the clone afterward.

The installer also links `slacker.sh` into `~/.local/bin`, so you can call it by
name. That matters under a sandboxed agent, which reaches a credentialed CLI
through a PATH shim and cannot run it by an absolute path. Pass `--no-link` to
skip the link, or `SLACKER_SH_BIN_DIR=<dir>` to put it somewhere else. A real
file already sitting at that path is left alone.

### Updating

Re-run the installer with `--update`, which refreshes the first detected install:

```sh
curl -fsSL https://raw.githubusercontent.com/CJHwong/slacker.sh/main/install.sh | bash -s -- --update
```

From a clone, `./install.sh --update` does the same. A bare `curl … | bash` on a
machine that already has the skill aborts instead, so pass `--update` or a
destination. The installer also takes `--target agents|claude|codex` (or a path).

## Docs

- **Commands, output markers, gotchas** — [SKILL.md](SKILL.md). The authoritative
  reference; it's also what the agent reads.
- **Create the Slack app** — [reference/setup.md](reference/setup.md): manifest,
  scopes, token.
- **Design rationale & limitations** — [.dev/PLAN.md](.dev/PLAN.md).

## Send to a group DM

```sh
slacker.sh send @alice --with @bob -- 'Hello both'
```

Repeat `--with` for more people. The same `send` action resolves the audience,
opens or resumes its DM, verifies the members, then sends the message or files.
There can be up to eight other people; the token owner is included automatically.
Group opening requires `mpim:write`, which existing installs must grant separately.
See [SKILL.md](SKILL.md#sending-to-group-chats).

## Workspace directory

```sh
slacker.sh directory users
slacker.sh directory groups
slacker.sh directory channels
```

Read a roster, join group memberships by ID, or inventory active public
channels. Users and channels return one page per call. Follow
[`next_cursor`](SKILL.md#read-the-workspace-directory) to collect the rest.
The roster can include email addresses and deactivated accounts.

## Resumable exports

Collectors can opt into one-request pages on the existing commands:

```sh
slacker.sh list-conversations --export --limit 200
slacker.sh read-channel C123 --export --before 1792680561.305979 --limit 200
slacker.sh read-message --export --channel C123 --ts 1700000300.000100 \
  --before 1792680561.305979 --limit 200
```

Save the XML page, then resume its `paging.next_cursor` with `--cursor`, keeping
the original bounds and limit. `has_more="false"` ends that job. Inventory is
paged too; a complete workspace dump must exhaust its cursor chain, every
conversation's history and every discovered thread.

Export calls make one API attempt with no automatic retries or directory
lookups. They retain author/thread IDs, edit flags and explicit retention status.
The caller controls pacing and durable checkpoints. Ordinary composite reads
keep their existing behavior. See [the export contract](SKILL.md#export-a-full-history)
for record caps, exact cutoffs, errors and restart rules.

## Configuration

| Env var | Effect |
|---|---|
| `SLACKER_SH_TOKEN` | the `xoxp-…` user token (required) |
| `SLACKER_SH_SIGNATURE` | sent-message footer (on by default), shown as a small-gray context line. Set empty / `0` / `off` to remove it, or a string to use your own footer text instead of the default `Sent using github.com/CJHwong/slacker.sh` |
| `SLACKER_CACHE_TTL` | users/channels cache TTL, seconds (default 3600). A channel or user name that does not resolve rebuilds that directory once regardless, at most once a minute, and an unknown id in a payload is resolved on its own via `conversations.info` / `users.info`, so raising this is safe |
| `SLACKER_CONCURRENCY` | parallel thread fetches for `--threads` (default 8) |
| `SLACKER_SH_NO_UPDATE_CHECK` | set `1` to silence the update notice |
| `SLACKER_SH` | path to `slacker.sh`, if not invoking it by full path |

## Development

The repo root *is* the skill (what `install.sh` ships); `.dev/` is dev-only.

```sh
./.dev/tests/run.sh                      # offline unit + live round-trips (self-DM, cleaned up)
SLACKER_SKIP_LIVE=1 ./.dev/tests/run.sh  # unit only (no token)
./.dev/tests/unit.sh                     # just the offline unit tests
shellcheck -x slacker.sh lib/*.sh actions/*.sh install.sh .dev/tests/*.sh
```

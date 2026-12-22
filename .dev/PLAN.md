# slacker.sh — design notes

Why slacker.sh is shaped the way it is. The README is the user-facing entry; the
SKILL.md is the agent-facing reference; this is the rationale behind both.

## Thesis

Raw Slack Web API methods are CRUD primitives full of opaque IDs (`<@U07ABC>`,
`<#C09XYZ>`), manual pagination, and fragmented context — an agent calling them
spends most of its turns chasing IDs and stitching responses together.

slacker.sh exposes *intentions* instead of methods. The rule for every action:

> resolve everything, denormalize, return one self-contained payload the caller
> never has to follow up on.

One command ("show me what's happening in #channel") fans out to several methods,
resolves every id to a name, decodes mentions/links, folds in reactions and
files, shows thread sizes, humanizes timestamps, and emits one XML document.

## Design decisions

- **Output: XML.** `jq` builds the structure; emit escapes `&<>"` exactly once.
  XML nests the resolved object graph cleanly and is unambiguous to parse.
- **Transport: curl + token, from scratch.** No CLI wrappers or SDKs.
- **Auth: one user token (`xoxp-`)** in `SLACKER_SH_TOKEN`. A user token reads
  every channel you're in with no invite, posts and reacts as you, and — unlike a
  bot token — can `search.messages`. Treat it like a password. The prefix is
  validated; a bot/malformed token warns clearly.
- **Workspaces: environment-bound selection, never a flag.** `SLACKER_SH_TOKEN`
  is the default workspace's token (the primary mode). Extra workspaces are
  opt-in: `SLACKER_SH_TOKEN_<name>` in `.env`, selected per session by
  `SLACKER_SH_WORKSPACE=<name>`, resolved in the dispatcher before `lib/` is
  sourced so the per-token cache namespace keys on the active token. The
  `workspaces` action lists configured workspaces + the active one and is
  exempt from resolution so it can debug a broken selector. The dispatcher
  snapshots the default token as `SLACKER_SH_DEFAULT_TOKEN` before resolution,
  so the listing can still show it as configured. A selector that names no
  configured token is a structured `<error code="unknown_workspace">` on
  stdout (http.sh is sourced before the resolution so slacker_error is
  available — a stderr line would violate the one-XML-document contract), and
  the `workspaces` action reports it as `active="" broken="<name>"` rather
  than naming a non-existent workspace as active. Portability trap: expanding
  `${!tok}` on an unset target aborts under `set -u` on bash 3.2 ("unbound
  variable") — probe with `${!tok+x}` first. `compgen -A variable
  'SLACKER_SH_TOKEN_'` lists exactly the per-workspace vars (the plain
  `SLACKER_SH_TOKEN` does not match the trailing underscore).
- **Cache is the engine.** `users.list` + `conversations.list` are dumped to disk
  (TTL + refresh-on-miss) so id→name resolution is one disk read, not N API
  calls. Namespaced per token so switching workspaces can't cross-resolve.
- **Message text is Markdown by default**, sent via Slack's `markdown_text` so
  Slack renders it server-side to rich_text (works even when markup hugs CJK).
  `--mrkdwn` opts into raw Slack mrkdwn. slacker never rewrites the user's text.
  It refuses a plain `@Name` that names a real person, group or `@here`
  (`plain_mention`, lib/mentions.jq), because Slack posts that without notifying
  anyone. Only an exact name counts, a failed lookup lets the text through, and
  `--plain-at` turns the check off for one call.
- **Naming:** everything is prefixed `slacker_sh` / `SLACKER_SH_`.
- **Bloat discipline:** each action fetches exactly what serves its one intention,
  and never truncates silently — it emits a `more` marker when a cap is hit.

## Architecture

The repo root *is* the skill. `lib/` does the real work; each action is thin glue.

```
SKILL.md            agent-facing reference (triggering, vocabulary, gotchas)
slacker.sh          dispatcher: resolve self (symlink-safe), load .env, route to action
lib/
  http.sh           curl + auth, ok:false surfacing, retries, error explainer,
                    pagination + reply fetch (JSONL temp files), update check
  cache.sh          users/channels dumps, TTL, external-user augment, update notice
  parse.sh          input resolution: channel, user (fuzzy), message, permalink, time
  render.jq         resolve + render: decode mentions/links/ts, escape, emit XML
actions/*.sh        one file per intention (thin glue over lib)
reference/          slack-manifest.json + setup.md (app creation guide)
install.sh          copy the skill payload into the agent's global skills path
.dev/               dev-only, not shipped: test.sh, spec/, this file
```

Resolve and render are a single jq module (`render.jq`), not separate shell
files: the logic is all jq (gsub-based mention/link decoding, strftime, escaping),
so shell wrappers would be empty bloat.

## Actions

All use the single user token. `search` is the only one impossible without it.

**Read (no side effects):**

- **read-channel** `<#ch|@user|id> [--since] [--limit] [--threads] [--reply-cap]`
  — `conversations.list` (cached) + `conversations.history` (paginated to
  limit/since) + `users.list` (cached) + embedded `files[]`/`attachments[]`.
  Threads are *not* inlined by default: each message carries `replies="N"`.
  `--threads` inlines them via `conversations.replies` (one call per thread, run
  in parallel). Output: `<channel>` with `<message>` children (author, time,
  resolved text, `<reactions>`, `<files>`, `<forward>`, optional `<thread>`).
- **read-message** `<permalink | --channel --ts> [--no-thread]` — one verb for
  message-or-thread. The linked message is always the outer `<message>`
  (foregrounded); the surrounding conversation nests as `<thread>` context with
  the linked one marked `target="true"`. A reply permalink carries the
  `thread_ts`; a bare `--ts` resolves top-level messages only.
- **search** `<query> [--in] [--from] [--since] [--limit] [--page]` — flags become
  Slack modifiers (`in:`/`from:`/`after:`); `search.messages` + per-hit enrichment
  (author, channel name, permalink, resolved snippet). Recency-ranked, loose
  match; output carries `page`/`pages`/`total` and a `more` marker.
- **whois** `<@user|name|id|email> [--channels]` — `users.info` +
  `users.getPresence` + `dnd.info`; `--channels` adds `users.conversations` (the
  public channels the user is in, plus shared private ones). Email resolves via
  `users.lookupByEmail`.
- **channel-info** `<#ch|id>` — `conversations.info` + members (resolved names) +
  `pins.list` + topic/purpose.
- **read-file** `<permalink|Fid>` — `files.info` + authed `url_private` download;
  text/html inlined (capped, HTML→text), binaries saved to cache with a path.
- **read-canvas** `<Fid|permalink|--channel>` — canvases are quip-mode files:
  resolve the canvas id → `files.info` → download HTML → `html_to_text`. Emits a
  `<note>` (not silent empty) when extraction yields nothing (native canvas).
- **find-files** `[<name>] [--in] [--from] [--type] [--since] [--limit]` —
  `files.list` scoped by channel/user/types/ts_from, then a local name match. Slack
  has no file-name search, so the match is client-side over the scanned window and
  the scan ceiling and the result cap each emit `<more>`: an incomplete window
  otherwise reads as "no such file". Channel ids and file owners resolve through
  the directory, with unknown owners augmented via `users.info`.
- **usergroup** `[<@handle|name|S-id>]` — `usergroups.list`, or expand one to
  resolved members.

**Write (observable; mutations are validated only against a self-DM):**

- **send** `<#ch|@user> <text> [--thread] [--broadcast] [--no-unfurl] [--mrkdwn]
  [--file …] [--with @user]…` — resolve target (opens a DM for `@user`/email); `chat.postMessage`
  with `markdown_text` + `chat.getPermalink`. `--file` uploads via
  `files.getUploadURLExternal` → PUT bytes → `files.completeUploadExternal`.
  Every path is checked first and the bytes go up before the caption is posted, so
  a bad file posts nothing. If only the final share fails, the error says that the
  caption is out.
  `--with` composes group opening into send: identify the caller with `auth.test`,
  resolve and deduplicate the entire audience, open/resume the exact member set,
  and verify members before posting. It accepts 1–8 other IDs after deduplication,
  uses strict identity resolution, and never infers participants from history.
  Errors after a confirmed open retain its ID in an `<opened>` child, including
  failed membership verification, so callers cannot mistake a failed send for an
  unperformed open. Needs `mpim:write` for groups; uses offline fixtures only.
  Caption nuance: Slack's upload treats `initial_comment` as raw mrkdwn, so a
  Markdown caption (no explicit `--thread`, not `--mrkdwn`) is posted as a
  `markdown_text` parent and the file nested as a reply, so the caption renders.
- **edit** `<permalink | --channel --ts> <text> [--mrkdwn]` — `chat.update`.
- **delete** `<permalink | --channel --ts>` — `chat.delete` (own messages only).
- **react** `<permalink | --channel --ts> <emoji> [--remove]` — `reactions.add/remove`.
- **pin** `<permalink | --channel --ts> [--remove]` — `pins.add/remove`.
- **schedule** `<#ch|@user> <text> --at <when> | --list | --cancel <id> --channel`
  — `chat.scheduleMessage` / `scheduledMessages.list` / `deleteScheduledMessage`.
  Delivery is verified end-to-end. Note: API-scheduled messages do not appear in
  the Slack client's "Scheduled" panel (that only shows client-scheduled ones) —
  they are real and will post; `schedule --list` is the canonical view.
- **create-canvas** `<#ch|id> --title <t> [--markdown-file <path>]` —
  `conversations.canvases.create` (channel_id, title, document_content), then
  `files.info` to resolve the permalink. The body travels in the same call, so
  there is no half-made canvas, and it goes as a curl `name@file` reference
  because a canvas holds up to 1 MiB and argv is the ARG_MAX defect class. Slack
  can answer `channel_canvas_already_exists` on a recurring channel; a DM is not
  restricted this way and a second create there makes another canvas.
- **edit-canvas** `<canvas-id|permalink> --markdown-file <path> [--append]` —
  `canvases.edit` with `replace` (the whole document, no `section_id`, so
  `canvases:read` is not needed) or `insert_at_end` for `--append`. The API takes
  one operation per call, so `--append` is a separate call and not a second array
  entry. Both actions refuse a body whose markdown table carries blank lines
  between rows (`table_not_contiguous`): Slack answers `ok` and renders prose,
  and `read-canvas` cannot tell a real table from a pipe paragraph afterwards.
- **delete-canvas** `<canvas-id|permalink>` — `canvases.delete`. Deletion is
  permanent, so this never guesses: a `canvas_not_found` maps to `recover` with a
  stop, not to a suggestion to try another id.

Forwarded/shared messages are not a separate action — every read action parses
`attachments[]` shares into `<forward from channel time>…</forward>`.

## Resolution & caching

- Users cache entry: `id → {n: display, r: real_name, h: handle, d: deleted}`.
- **Fuzzy lookup** (whois, `search --from`, DM targets): case-insensitive exact
  match on display/real/handle wins only when unique; else unique substring
  (preferring active accounts). Duplicate exact matches and ambiguous substrings
  error with the candidate list + ids. Email
  and `Uxxxx` ids resolve exactly.
- **Deactivated users** still resolve to names and get `deactivated="true"`.
- **External / Slack Connect users** are absent from `users.list`, so no directory
  rebuild can find them and `users.info` by id is how they resolve. Their username
  on a message they posted is the only handle-to-id route, so `slacker_resolve_user`
  falls back to a message search on a directory miss, exact match only. Once
  resolved, an unknown id is augmented via `users.info` and persisted to
  `users_extra.json`, so each costs one API call ever.

Denormalization correctness (each a real failure mode, guarded):

- `users.list` on a large workspace must stream pages to a JSONL temp file —
  accumulating the growing array via `jq --argjson` on argv blows ARG_MAX and
  silently yields a 0-byte cache (everything renders as raw ids).
- Bot/system messages have a null `.user`; jq throws on `$map[null]` *before* `//`
  can catch, so every map-by-field lookup guards the key with `// ""`.
- Slack pre-encodes `& < >` in message text; `resolve_text` decodes Slack entities
  before the single `xml_escape`, so output isn't double-encoded (`&amp;gt;`).
- `xml_escape` strips XML-1.0-illegal control bytes.
- Block Kit / attachment-only messages have empty `.text`; `blocks_to_text`
  derives a readable fallback from rich_text and attachment fields.

## Pagination

### Collector pages

`--export` on `read-channel`, `read-message`, and `list-conversations` is an
explicit exception to composite reads. A durable collector needs control over
each API attempt, its record reservation and checkpoint. The export path shares
argument validation/rendering in `lib/export.sh` and `lib/render.jq`, makes one
bounded no-retry call, and uses existing cache maps without refresh/enrichment.
Reply messages render at top level so IDs and edit flags are preserved. Source
thread association and retention evidence are emitted before the collector can
mark a page complete. Errors never produce a success receipt. This avoids
turning the best-effort interactive thread workers into a background exporter.

The caller paces requests and binds opaque cursors to the immutable job
arguments. History may explicitly restart from the durable oldest timestamp;
reply restarts must begin at the root and deduplicate. Inventory also returns one
page, so page receipts do not imply complete workspace enumeration. Output stays
rendered XML; no new runtime dependency, legacy action names, or raw API escape
hatch is introduced.

Everything is bounded and announces when more remains:

- **history**: cursor-paginated to `--limit`; `<more>` when Slack `has_more` and
  the cap is hit.
- **thread replies**: cursor-paginated to `--reply-cap` (default 200); a `<more>`
  sentinel inside `<thread>` when truncated.
- **search**: page-based via `--page` (Slack max 100/page); `<more>` when pages
  remain.
- **file discovery**: `files.list` pages with `paging.page`/`paging.pages`, not a
  cursor, so `find-files` runs its own page loop instead of
  `slacker_fetch_paginated`. It scans to the end of the pages or to
  `SLACKER_FILES_MAX_PAGES` (10), whichever comes first, and says which.

## Error handling

`slacker_explain_error` maps Slack error codes to an actionable mitigation hint
so the agent can self-correct or tell the user. Covered: `missing_scope` (names
the scope), `not_allowed_token_type`, the auth-failure family,
`channel_not_found` (name absent from the directory; pass an id),
`not_in_channel`/`is_archived`,
`user_not_found`, `cant_delete/update_message`, the not-found family,
`msg_too_long`, `already_reacted`, `rate_limited`, and network failure.
`resolve_channel`/`resolve_user` add their own hints (use id; rebuild cache).

**A write is never repeated on a guess.** Slack can accept a POST and still answer
502, or answer after the client gave up. `curl --retry` repeats both, so one send
became two messages. `slacker_method_is_read` lists the methods that are safe to
repeat, and those keep `curl --retry`. Every other method is a write and goes
through `slacker_post_write`. That repeats only when Slack cannot have acted: HTTP
429 (after `Retry-After`, up to three times and 120 seconds each) or a refused
connection. An unclear outcome is `write_uncertain`, which tells the caller to read
the target first. The list names reads, not writes, so a forgotten method fails
safe. All API calls stop after 60 seconds and file transfers after 300.

Scope-gated actions degrade with a clear `missing_scope` message rather than a
hard failure: `pin` (`pins:write`), `whois` dnd (`dnd:read`). With the app
installed from `slack-manifest.json`, all scopes are granted.

## Performance

- **read-channel `--threads` was O(threads) serial calls.** A busy channel (~200
  messages, ~94 threaded parents) took ~69s because each thread's
  `conversations.replies` ran serially. The per-thread fetches now run in parallel
  via `xargs -P "${SLACKER_CONCURRENCY:-8}"` (workers reuse exported lib functions;
  `SLACKER_API_BASE` is exported so child shells reach the API): ~69s → ~10s,
  identical output.
- **Threads off by default.** `replies="N"` (from `reply_count`, zero extra API
  cost) lets the agent see thread sizes and drill in with `read-message` only
  where needed — the common path is fast and context-light.

## Distribution & updates

- **The repo is the skill.** `install.sh` copies the payload (`SKILL.md`,
  `slacker.sh`, `lib/`, `actions/`, `reference/`) into the agent's global skills
  path, leaving `.dev/` and local files behind, so the installed copy is
  self-contained.
- **Symlink-safe dispatcher.** `slacker.sh` resolves its own path through symlinks
  before computing `SLACKER_ROOT`, so a `ln -s …/slacker.sh /usr/local/bin/` PATH
  install still finds `lib/`/`actions/`.
- **Notify-only update check.** On startup (throttled to at most once a day via a
  marker file), and only when running from a git checkout with an upstream,
  slacker.sh fetches and prints one stderr line if the checkout is behind. It
  never mutates the repo or runs remote code; `SLACKER_SH_NO_UPDATE_CHECK=1`
  silences it. Copied installs aren't git checkouts, so they simply don't notify.

## Production hardening

- **ARG_MAX-safe everywhere**: no unbounded data via `jq --argjson` on argv.
  Pagination/threads stream to JSONL temp files (`--slurpfile`); large file/canvas
  text uses `--rawfile`.
- **No SIGPIPE aborts**: content is downloaded to a file then capped with
  `head -c`, never `curl | head` (which SIGPIPEs curl past the cap under pipefail).
- **shellcheck -x clean** across the dispatcher, lib, actions, install.sh, and the
  test suite (sourced files carry `# shellcheck shell=bash`).
- **Cross-platform**: portable stat (`slacker_mtime`/`slacker_fsize`) and date
  (`slacker_parse_when`) try BSD then GNU — macOS and Linux.
- **Dependency check** (jq/curl) at startup; **temp cleanup** via a run-scoped
  `TMPDIR` removed on exit.
- **A signal stops the command at once.** Bash runs a trap only after its foreground
  child ends, so a stuck request used to outlive a `kill`, and the action then went
  on to its next step. The dispatcher runs the action as a child and waits for it.
  On INT or TERM it stops that process tree, prints `<error code="interrupted">` and
  exits 130 or 143. It uses `pgrep` when there is one; it is not a requirement.
- **CI**: shellcheck + offline test suite on Linux.

## API coverage & scope

Covered methods: `auth.test`, `conversations.{list,history,replies,info,members,open}`,
`chat.{postMessage,update,delete,getPermalink,scheduleMessage,
scheduledMessages.list,deleteScheduledMessage}`, `reactions.{add,remove}`,
`pins.{list,add,remove}`, `files.{info,getUploadURLExternal,
completeUploadExternal}`, `users.{info,list,getPresence,lookupByEmail,
conversations}`, `usergroups.{list,users.list}`, `dnd.info`, `search.messages`,
`conversations.canvases.create`, `canvases.edit`, `canvases.delete`, `files.list`.

Deliberately out of scope: `admin.*` (enterprise); app development
(apps/views/dialog/workflows/oauth/bots/functions); realtime (rtm); `calls.*`;
`files.remote.*`; infra (auth.revoke, team logs, api.test); profile/presence
setters.

Retired by Slack — do not build: `reminders.*` and `stars.*`. `reminders.add`
returns ok but the reminder isn't listed/deletable and does not fire (verified:
no Slackbot delivery); the only replacement is Workflow Builder.

Candidates if ever needed: channel management
(`conversations.create/join/invite/setTopic/rename/archive`), `files.delete`,
`chat.postEphemeral`, usergroups write, `users.profile.*`, canvas *delete and
access* (`canvases.delete`, `canvases.access.set`, `canvases.sections.lookup`),
`bookmarks.*`.

`canvases.sections.lookup` is the only canvas method needing `canvases:read`, and
section-targeted edits need the section ids it returns. Whole-canvas `replace` and
`insert_at_end` avoid it, which is why the manifest carries `canvases:write` alone.

## Known limitations

- **ext-shared (Slack Connect) channels** ARE returned by `conversations.list`.
  Measured on a live workspace: 9 of 255 channels carried `is_ext_shared=true`,
  7 of them joined, so the directory holds them and resolve-by-name works. The
  earlier claim here that they are absent was wrong. Untested: a channel hosted
  in another workspace that this user guests into. `conversations.info` works by
  id either way.
- **fuzzy substring** over a large directory can be ambiguous; the error lists
  candidates so the caller can pick the id.
- **`read-message` bare `--ts`** resolves top-level messages only; a reply needs
  its permalink (only the permalink carries the `thread_ts`).
- **`channel-info`** lists all members uncapped — fine for small channels, may want
  a cap/summary for very large ones.
- deleted files render as `<file id="…" deleted="true"/>` (Slack tombstone).

## Testing

The suite lives in `.dev/tests/` as a zero-dependency reporter
(`ok`/`eq`/`has`/`want`/`grace`/`errs`), split into focused, individually
runnable files: `helpers.sh` (the harness), `unit.sh` (offline), `live.sh`
(integration), and `run.sh` (the entry point).

- **Unit (offline, in CI):** drives `render.jq` directly (escaping, entity decode,
  Block Kit fallback, marker attributes) and covers the pure `parse.sh` logic
  (fuzzy user resolution, permalink parsing, and the BSD/GNU date branches
  compared at minute precision), the `http.sh` error-code mapping, and the
  update-check gating. Deterministic, no token.
- **Live (integration):** auto-discovers a channel from whatever workspace the
  token points at and exercises the read actions read-only, plus a self-DM
  round-trip for the write actions (send/react/edit/delete/schedule) that it
  cleans up. No hardcoded workspace ids.

`SLACKER_SKIP_LIVE=1 ./.dev/tests/run.sh` runs the unit layer only.

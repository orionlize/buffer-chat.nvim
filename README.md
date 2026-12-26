# huddle.nvim

Multi-agent channels and direct CLI chats inside Neovim buffers: run `agy`, `claude`, and `codex` side by side with your code, and let them work with you and with each other.

Built for Neovim `0.13+`. Talks directly to each agent CLI over stdio — no external npm adapters, proxies, or wrapper servers required.

## Demo

https://github.com/user-attachments/assets/0c939dcd-07ef-4946-833a-db2ba24439ae

*2m49s walkthrough (no audio, English subtitles) recorded in real Neovim with scripted agent replies: single-agent chat (`@` completion, diff approval, live buffer reload, `za` tool fold, mid-turn follow-up, `<localleader>v` read-only review) followed by a multi-agent channel (`/add claude:dev`, `after:dev` relay, `#r2` reference, full agent logs via `<CR>`/`<C-o>`, `/add all`, `/handoff release`, and the `:Huddle` channel picker).*

## Capabilities at a Glance

### Multi-Agent Channels (`:Huddle [channel]`)
- **Multiple agents in one buffer**: Add any mix of `agy`, `claude`, and `codex` topics to a shared channel, with custom role names (`/add claude:dev`, `/add codex:reviewer`) or numbered topics (`claude#01`, `claude#02`).
- **Parallel fan-out**: Run several agents at once with `/add claude,codex`, `/add all`, or `@all` — each topic keeps its own isolated CLI session and context while working in the same directory.
- **Task chaining (`after:`)**: Relay work from one agent to the next in a single message or across turns (`/add codex after:dev review the fix`, `after:claude,agy`, `after:all`).
- **Answer references (`#r12`)**: Every answer gets an id; cite it with `#r12` (with `blink.cmp` preview), jump to it with `gf`, or press `@` / `#` directly on any task header to reply or collect references.
- **Clean channel view + full agent logs**: Each task updates a single live status line in place, then renders its final output with duration, file count, and timestamp. Press `<CR>` or `gf` on any task header to inspect the full session log (thoughts, tool calls, diffs) in its own buffer, and `<C-o>` to return.
- **Full task & context control**: Edit queued/waiting/blocked messages in place (`<localleader>e`), cancel individual tasks or everything (`/cancel`, `<C-c>`), withdraw mistakes from agent context (`/recall`, `<localleader>u`), remove agents (`/remove`), or archive and reset a channel (`/clear`).
- **Multiple project channels & handoffs**: Separate work across channels (`main`, `review`, `release`) with `:Huddle`, `/channel <name>`, and `/handoff <channel> <goal>`. Work keeps running in background channels with winbar status, notifications, and `:Huddle next`.
- **Persistent across restarts**: Channel history, topic numbers, answer ids, and CLI sessions survive Neovim restarts — including reopening logs of finished tasks.

### Single-Agent Chats (`:Huddle chat [provider]`)
- **One buffer = one isolated CLI subprocess**: Lives in a standard `filetype=markdown` buffer, so your splits, tabs, `gf`, copy/paste, and file previews work as usual.
- **Live diff approvals & interactive questions**: File edit permission requests show a diff against the file on disk before you allow or reject (including **Reject with reason...**). Agent questions open directly via Neovim's UI.
- **Mid-turn steering**: Send follow-up instructions while `claude` or `agy` is still working without aborting the turn.
- **Cross-provider read-only review (`<localleader>v`)**: Have another provider review the last answer and uncommitted git changes in a restricted new session.
- **Handoff without compaction (`/handoff`, `<localleader>h`)**: Ask the current agent to draft a clean prompt for a fresh chat, optionally switching providers.
- **Edited-file summaries & buffer sync**: Turns end with a list of edited files, auto-reload clean Neovim buffers (`autoread`), and open in quickfix with `<localleader>f`.
- **Collapsible blocks, full tool output & quoting**: Fold/expand thoughts and tool calls (`<CR>` / `za`), inspect full tool output (`<localleader>o`), visually quote transcript lines with a comment (`<localleader>q`), and jump across prompts (`]]`/`[[`), file changes (`]c`/`[c`), and errors (`]e`/`[e`).
- **Session resume & live config**: Resume saved CLI sessions with `:Huddle resume [provider] [session_id]` and switch model, effort, or permission mode live (`/model`, `/effort`, `/mode`, or `<localleader>c`).

### Buffer-Native Workflow & Direct CLI Protocols
- **Native `blink.cmp` completion**: Auto-registers in Huddle prompt areas (never regular Markdown) for `/commands`, Codex `$skills`, `@files` & `@topics`, `#r12` answers, `after:` dependencies, and channel commands.
- **File & range references**: Insert `@path` or `@path:L1-L2` from any code buffer into the active chat prompt via `:[range]Huddle ref`.
- **File I/O and terminal stay on the CLI side**: Neovim focuses on presentation, diffs, permissions, and orchestration.

## Workflow Examples

### Single-agent chat with steering and cross-provider review

```text
1. :Huddle chat claude              Open a chat alongside your code split
2. Fix the bug in @parser.lua       @ completes workspace files; <C-s> sends
3. Inspect the inline diff          Approve or reject (optionally with a reason)
4. Also add a test for 1h30m        Send mid-turn while claude is still running
5. za / <localleader>o              Expand tool calls or view full output
6. <localleader>v                   Ask codex (read-only) to review the fix
```

### Multi-agent channel with relay, references, fan-out, and handoff

```text
:Huddle main
```

```markdown
/add claude:dev fix the 1h30m duration bug in @parser.lua
/add codex after:dev review the fix for edge cases
```

- `dev` runs first; when it finishes, `codex#01` starts automatically with `dev`'s output and replies as `#r2`.
- Press `<CR>` on either task header to open its full log buffer (`<C-o>` returns to the channel).
- Follow up using the answer id:

```markdown
@dev address #r2 and add regression tests
```

- Ask every configured provider for an independent opinion in parallel:

```markdown
/add all is the public API ready for release?
```

- Hand off the conclusions to a new channel:

```markdown
/handoff release prepare the changelog and release checklist
```

## Providers & CLI Integration

| Provider | CLI command | Real CLI tests | Protocol & capabilities |
| --- | --- | --- | --- |
| `agy` | `agy acp --stdio` | Passed | Built-in Agent Client Protocol (ACP) server: streaming, interactive permissions, mid-turn messages, session resume, live config changes. |
| `claude` | `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --replay-user-messages --permission-prompt-tool stdio` | Passed | Persistent NDJSON + control protocol (`can_use_tool`, `interrupt`, `set_permission_mode`, `set_model`, `apply_flag_settings`), mid-turn messages, session listing from `~/.claude/projects/`. |
| `codex` | `codex app-server --stdio` | Passed | Built-in Codex CLI JSON-RPC v2 stdio server (no `codex-acp`): streaming deltas, diffs, plans, approval prompts, `turn/interrupt`, `model/list`, `thread/list`, `thread/resume`, native `$skill` discovery & attachment. |

Authentication:
- `agy`: `agy login`
- `claude`: sign in via `claude` or export `ANTHROPIC_API_KEY`
- `codex`: `codex login` or export `CODEX_API_KEY` / `OPENAI_API_KEY`

## Setup (`lazy.nvim` / LazyVim)

```lua
{
  dir = "/path/to/huddle.nvim", -- or repo URL
  name = "huddle",
  lazy = false,
  opts = {
    default_provider = "agy",
    review_provider = "claude", -- reviews with <localleader>v; false asks each time
    -- log_file = vim.fn.stdpath("state") .. "/huddle.log",
  },
  keys = {
    { "<leader>aa", "<cmd>Huddle<cr>", desc = "Huddle: channels" },
    { "<leader>ac", "<cmd>Huddle chat<cr>", desc = "Huddle: new chat" },
    { "<leader>an", "<cmd>Huddle next<cr>", desc = "Huddle: next waiting chat" },
    { "<leader>af", ":Huddle ref<cr>", mode = { "n", "x" }, desc = "Huddle: insert reference" },
  },
}
```

### Customizing providers

Override defaults or define alias providers via `opts.providers`:

```lua
opts = {
  providers = {
    agy = {
      mode = "accept-edits",
      effort = "high",
    },
    claude = {
      permission_mode = "acceptEdits",
      model = "sonnet",
    },
    codex_ro = {
      adapter = "codex",
      initial_mode = "read-only",
    },
  },
}
```

`claude` starts in `auto` permission mode by default; set `permission_mode` (e.g. `"manual"`) to override it. With a custom `cmd`, pass `--permission-mode` yourself.

### Coming from `buffer-chat.nvim`

- The Lua module is `huddle` (`require("huddle").setup()`), and the plugin has one command, `:Huddle` (see [Commands](#commands)).
- Highlight groups start with `Huddle` instead of `BufferChat`, and the `blink.cmp` source is `huddle` instead of `buffer_chat`.
- Saved channels are kept: as long as there is no `stdpath("state")/huddle`, the old `stdpath("state")/buffer-chat` is used. To move them, close Neovim and run `mv ~/.local/state/nvim/buffer-chat ~/.local/state/nvim/huddle`.

## Commands

| Command | Description |
| --- | --- |
| `:Huddle [channel]` | Open a channel of the current directory; without a name, pick or create one |
| `:Huddle chat [provider]` | Open a new single-provider chat in the current window |
| `:Huddle resume [provider] [session_id]` | Resume a saved session (interactive picker for `agy`, `claude`, and `codex`, or pass `session_id` directly) |
| `:Huddle next` | Jump to another chat or channel that needs an answer, or finished while not visible |
| `:[range]Huddle ref` | From a file buffer, insert `@path` or `@path:L1-L2` into the prompt of the last chat |
| `:Huddle log` | Open the CLI debug trace log (when `opts.log_file` is configured) |
| `:checkhealth huddle` | Check Neovim version, installed provider CLIs, file finder, and `blink.cmp` integration |

A channel named like a subcommand (such as `next`) opens via the `:Huddle` picker or `/channel next`.

### In-Buffer Slash Commands

| Scope | Commands |
| --- | --- |
| Single chat & agent log | `/model`, `/effort`, `/mode`, `/handoff [provider] <goal>`, plus each CLI's own slash commands and skills |
| Channel | `/add`, `/bots`, `/cancel`, `/channel`, `/handoff`, `/recall`, `/remove`, `/clear` |

## Single-Agent Chats

### Sending while a turn is running

With `claude` and `agy`, sending a prompt during a turn passes it to the running agent. The agent sees it at its next step (for example after the current tool call); it does not interrupt text being written or a running command. To stop immediately, cancel first (`<C-c>`). Cancelling also withdraws messages the agent has not picked up; they stay in the transcript, marked `not applied`.

While `agy` waits for a permission answer, your message is held and sent once you have answered.

`codex` does not support mid-turn messages yet. Slash commands cannot be sent during a turn. With a custom `cmd` for `claude`, include `--replay-user-messages` to enable it.

### Reviewing file changes & permissions

Permission requests for file edits show a diff against the file on disk. If an edit cannot be matched to the file, only the changed snippets are shown.

Press `<localleader>p` to reopen a dismissed permission picker or open it when `auto_prompt_permissions = false`. To bind individual actions directly, set `allow_once`, `allow_always`, `reject`, or `reject_reason` in `opts.keymaps`.

Choose **Reject with reason...** to explain a rejection. `claude` gets it with the rejection and `agy` as a message during the turn; `codex` gets it as the next prompt when the turn ends. If you cancel the turn first, the reason is not sent.

Interactive questions from agents open automatically when `auto_prompt_questions = true` (default), including single-select, multi-select, and custom text answers.

### After a turn

If the agent edited files, the turn ends with a list of them. It covers the agent's edit tools only, not files changed by shell commands. Neovim buffers of these files are reloaded automatically (when `autoread` is on); files with unsaved changes are left alone and marked in the list. Press `<localleader>f` to open the turn's edited files in the quickfix window.

When a turn ends in a chat that is not visible, you get a notification. Set `notify_turn_end = false` to turn it off.

### Handoff & cross-provider review

- **Handoff (`/handoff [provider] <goal>` or `<localleader>h`)**: Continues in a new chat without compaction. The current agent drafts a prompt for the goal, which lands in the new chat's prompt area for you to edit and send. Without a provider, the current one is used.
- **Review (`<localleader>v`)**: Has another provider check the last answer and any uncommitted changes in a new chat that starts right away. It uses `opts.review_provider` (default `"claude"`), even when the current chat uses the same provider; the review always runs in a new session. Set `review_provider = false` to pick among available providers each time.
  - Reviewers are told not to change files and start in a restricted mode: `codex` in `read-only`, `claude` in `manual`, and `agy` in `default`.
  - `claude` asks before editing unless your own permission settings already allow it. `agy` edits most files without asking even in `default` mode; to be asked, add `"ask": ["write_file(*)"]` under `permissions` in `~/.gemini/antigravity-cli/settings.json` (applies to all your `agy` sessions).

## Multi-Agent Channels

A channel is a chat shared with all configured providers. `:Huddle` lists the channels of the current working directory to choose from, and `:Huddle main` opens `main`. Each directory has its own channels.

### Adding and messaging agents

- **Add a numbered topic**: `/add claude fix the test` opens a new topic (`claude#01`) with a fresh session and gives it the task. The next `/add claude` opens `claude#02`. `/add claude` alone opens the topic without a task; its CLI starts on the first message. This also works from a provider's log.
- **Add a named agent**: `/add claude:reviewer check the parser` gives the topic a custom name. Use it everywhere like any other topic (`@reviewer`, `after:reviewer`, `/cancel reviewer`). It has no number, and `after:claude` still includes it. Names can use letters (including Unicode such as `评审`), digits, `-`, and `_`, are case-sensitive, and are unique within a channel; provider names, `all`, and `user` are reserved.
- **Add several agents at once**: `/add claude,codex compare the parsers` starts multiple agents concurrently in the same directory. A message can also contain multiple lines starting with `/add`; every agent in the message receives the full message.
- **Ask every provider**: `/add all is this design sound?` adds one agent per configured provider. They answer independently without waiting for or looking up each other's answers. Providers whose CLI is not installed are skipped.
- **Continue an existing topic**: `@claude#01 and the docs?` continues that topic in the same session (`@claude#1` is equivalent). If it is busy, the message is queued. `@` only calls agents already in the channel (except a provider added in the same message); an unknown topic or bare `@claude` is refused and kept in the prompt.
- **Ask all existing topics**: `@all what do you think of #r3?` asks every topic in the channel, resuming older ones as needed. They answer independently as with `/add all`. A topic also mentioned by name in the same message gets one task using its own `after:` list. Because all topics share the working directory, `@all` fits questions and reviews better than edits.
- **List agents**: `/bots` lists all agents in the channel (also works in a provider's log) with their current state or last answer (`idle, last answer #r12`) and first message. Selecting one inserts its `@mention` into the channel prompt.
- **Notes**: A message with no valid mention is saved as a note without starting any provider. Only your mentions count — agents cannot call each other. Mentions inside quotes (`> `), code spans, code blocks, file paths (`@claude/file.lua`), or out-of-range numbers (`@claude#0`; valid range is `1`–`9999`) do not trigger agents.

### Chaining tasks (`after:`)

- **Wait for another agent**: `/add codex after:claude review the fix` starts `codex` once `claude` finishes, passing its output in the prompt. In a single message, put each task on its own line:
  ```markdown
  /add claude fix the bug
  /add codex after:claude review the fix
  ```
- **Targeting**: `after:` belongs to the mention or `/add` before it (or to all mentions if it comes first) and accepts multiple names (`after:claude,agy`). A provider name covers all unfinished tasks across all topics of that provider; `after:claude#02` covers one topic. If there are no unfinished tasks, the waiting task starts immediately with the last answer of that provider or topic.
- **`after:all`**: Covers every provider. `/add claude after:all sum up` after `/add all` waits for those still working and includes the last answers of the others. Combining `/add all review this` and `/add claude after:all sum up` in one message starts `claude` last. `/add all after:all comment on these answers` runs a second round.
- **Validation**: Names in `after:` never start an agent. A list mixing valid and unknown names is refused; an `after:` with no valid names is treated as ordinary text.
- **Same provider, new vs. same topic**: `/add claude after:claude now add tests` waits for other `claude` topics and opens a new one; `@claude#01 now add tests` queues directly on the same topic.
- **Self-deferral**: When a provider starts, it is told what other agents are currently working on and may choose to wait for them; it is then given its task again with their output. Already-running providers are not told about tasks added later.
- **Failure & cancellation**: If an upstream task fails, tasks waiting for it are not run. If an upstream task is cancelled, waiting tasks become **blocked**; send a new message to the cancelled topic (e.g. `@claude#01 go on, but keep the API`) to unblock them with the new task's output, or cancel the blocked tasks too. Queued and blocked tasks are not persisted when Neovim exits.

### Referencing answers (`#r12`) & quick actions

- **Answer references**: Every answer has an id (`#r12`) in its title. Writing `@codex#01 check #r12` includes that answer in `codex#01`'s prompt. Type `#` to complete answers with previews, or press `gf` on any `#r12` (in messages, answers, prompts, or logs) to jump to it (`<C-o>` returns).
- **Quick reply (`@`)**: On the title or status line of a task, press `@` to open a small reply popup for that topic (`<CR>` sends, `<C-j>` inserts a newline, `<Esc><Esc>` / `<C-c>` / leaving closes while keeping unsent text). Your main channel prompt is untouched.
- **Quick reference (`#`)**: On the same lines, press `#` to append `#r12` to your prompt and continue typing there. Repeat `#` on several titles to collect multiple references (`<C-o>` in Normal mode jumps back). Anywhere else in the buffer, `@` and `#` keep their normal Vim behavior.
- **Action hints**: Placing the cursor on one of your messages or on a task title/status line displays the available keys right in the title.

### Agent logs & persistence

- **Live status + full log**: Each task displays one live status line (step, tool, or wait) beneath its title, plus any open permission requests or questions. When finished, the provider's final output (after its last tool call) replaces the status line, and the right side of the title shows the answer id, duration, edited file count, and time. (Failed, cancelled, or empty tasks keep their status line.)
- **Inspecting logs**: Press `<CR>` or `gf` on a task title (`## claude#01 · #r12 · [log](...)`, rendered as `claude#01 … #r12 · log ↗`) to open the agent's full session log buffer, and `<C-o>` to return. The `huddle://...` link is the buffer name, so `:edit` works too. A prompt sent from an active log posts to the channel for that topic (queued if busy), and `<C-c>` cancels only that session. Options like model and mode can be changed in a log with `<localleader>c` (`<localleader>v` is not available in channels/logs).
- **Reopening after restart**: Channel history is saved under `stdpath("state")/huddle/groups/` and restored when reopened (older chats upgrade `claude` to `claude#01` with sequential answer ids). Topics keep their numbers and resume saved CLI sessions (falling back to replaying topic messages if the CLI no longer has the session). Logs of finished tasks can still be opened via `<CR>` or `gf` after restarting Neovim; they resume as separate chats whose prompts do not post back to the channel.

### Editing, cancelling, recalling, removing & clearing

- **Edit waiting messages (`<localleader>e`)**: On a message (or its task title/status line) while at least one of its agents has not started (queued, waiting, or blocked), press `<localleader>e` to pull it back into the prompt and pause its waiting tasks. If only one message is waiting, the cursor can be anywhere. `<C-c>` in Normal mode restores the message unchanged; your unsent draft is preserved in both cases.
  - You can modify mentions, `after:`, and `#r12` (adding agents starts tasks, removing agents cancels waiting tasks, removing a cancelled `after:` unblocks a task). Agents that already started keep their original text and mentions.
- **Cancel (`/cancel` or `<C-c>`)**: `/cancel @claude#01` cancels the running task of that topic, or its next waiting task if idle. Supports multiple names (`/cancel @claude#01 @codex#02`), `/cancel all`, bare provider names when unambiguous, and bare `/cancel` inside a provider's log. In Normal mode, `<C-c>` on a task title/status line cancels only that task; anywhere else in the channel it cancels all running turns and drops queued/blocked tasks.
- **Recall (`/recall` or `<localleader>u`)**: `/recall #r12` withdraws an answer so wrong information does not remain in agents' context. `/recall` alone opens a picker of all messages and answers, and `<localleader>u` recalls the item at the cursor. Recalling one of your messages cancels its tasks and recalls its answers too.
  - Because CLI sessions cannot forget a single message, every agent that wrote or read the recalled item automatically starts a fresh session on its next task with the remaining messages of its topic (losing unread in-session context and `<localleader>c` overrides). Running tasks finish unless stopped with `/cancel`.
  - Recalled items show as `recalled` without text and can no longer be referenced by `#r12`. Their text is stripped from the channel log and moved to `archive/<channel>-recalled.jsonl` (delete it there if it contained a secret). File edits are not undone.
- **Remove agents (`/remove`)**: `/remove @claude#01` (or multiple names, `/remove all`, or bare `/remove` in a log) ends the agent's session and cancels its tasks. Existing answers stay referenceable by `#r12`. Topic numbers are not reused until `/clear`, though a custom name like `claude:reviewer` can be added again with a fresh history.
- **Clear & archive (`/clear`)**: Empties the channel and ends provider sessions while keeping agent names/numbers (resetting `<localleader>c` overrides). Messages are archived — never deleted — to `archive/<channel>-<date>-<time>.jsonl` under `stdpath("state")/huddle/groups/`.

### Multiple channels & channel handoffs

- **Switch or create channels**: `/channel review` opens or creates `review` in the current window. `/channel` alone or `:Huddle` lists all channels with live status (running/waiting tasks, open questions, new answers). `main` holds messages from earlier group chats.
- **Isolation**: Each channel has its own messages, notes, topics, and answer ids (`claude#01` in `review` is separate from `claude#01` in `main`). Channel commands and `<C-c>` act only within the current channel. All channels edit the same working directory, and starting agents are informed about active tasks in other open channels.
- **Background work**: Channels keep running when not visible, preserve unsent prompts, notify on completion, and are reachable via `:Huddle next`.
- **Channel handoff (`/handoff` or `<localleader>h`)**: `/handoff review check the new parser` opens `review` and asks an agent in the current channel to draft its first message (decisions, state, relevant files), landing in `review`'s prompt for you to review and send (or appending to an existing unsent prompt).
  - By default, the last-answering topic writes the draft; mention another topic to choose it (`/handoff review @claude#02 ...`), or run from a log to use that topic.
  - The draft defaults to `/add <same-provider>`; name target providers without numbers (`/handoff review @codex ...` or `@all`) to change who receives it. Include `#r12` in the goal to pass that answer to the drafter.
  - `<localleader>h` prompts for the channel name and goal (using the topic at the cursor if on a task title).
- **Naming & cleanup**: Channel names are case-insensitive and allow letters (including Unicode such as `需求`), digits, `-`, `_`, and `.`. An empty channel disappears when closed (`/remove all`, `/clear`, then close the buffer; archives remain).

### Context isolation & process lifecycle

- Each topic sees its own messages, your notes (older notes are trimmed if too long), referenced `#r12` answers, and outputs it waited for via `after:`. It does not see other topics directly, but is informed of what others are currently doing and where the full channel JSONL log is stored if needed.
- Each topic runs as its own CLI subprocess. Up to **4 idle processes** are kept warm per channel; older idle ones are stopped and automatically resumed on the next message. Topics whose options were changed with `<localleader>c` are not stopped while idle.

## Completion (`blink.cmp`)

`huddle` registers a native `blink.cmp` source (`huddle.completion.blink`) automatically when `blink.cmp` is loaded (including lazy-loading via `lazy.nvim`). It activates **only inside the prompt area** of a `huddle` buffer, never in regular Markdown files or the transcript area.

| Trigger | Scope / Providers | Source |
| --- | --- | --- |
| `/` | `claude`, `agy`, `codex`, channels | Dynamic CLI commands & skills (`claude` `initialize` + `system.init` + `.claude/commands` & `.claude/skills`; `agy` `available_commands_update` + `.agents/skills`, `~/.gemini/config/skills`, `~/.agents/skills`, builtin skills; `codex` `~/.codex/prompts`); channel slash commands in channels |
| `$` | `codex` | Native Codex skills from `skills/list` (auto-refreshed on `skills/changed`, with disk fallback); referencing `$skill` attaches structured `{ type = "skill", name, path }` entries to `turn/start` |
| `@` | all | Workspace files & directories relative to session `cwd` (`fd` / `rg` / `git` / Lua fallback, open buffers prioritized), plus channel topics and `@all` in channels |
| `#` | channels & their logs | Answer references (`#r1`, `#r2`, ...) with Markdown preview documentation |
| `after:` | channels & their logs | `all`, agents with unfinished tasks (with current status), and agents mentioned in the same message; also after a comma (`after:claude,`) |
| `/add ` | channels & their logs | Configured providers and `all`; also after a comma (`/add claude,`) |
| `/channel ` | channels & their logs | Channels of the current directory with live status |
| `/cancel ` | channels & their logs | Topics with unfinished tasks and `@all` |
| `/remove ` | channels & their logs | Channel agents and `@all` |

Optional explicit `blink.cmp` configuration (not required when auto-registration is enabled):

```lua
{
  "saghen/blink.cmp",
  opts = {
    sources = {
      per_filetype = {
        markdown = { inherit_defaults = true, "huddle" },
      },
      providers = {
        huddle = {
          name = "Huddle",
          module = "huddle.completion.blink",
          min_keyword_length = 0,
          score_offset = 100,
        },
      },
    },
  },
}
```

Configuration defaults in `require("huddle").setup({ completion = ... })`:

```lua
completion = {
  enabled = true,
  blink = true,
  max_files = 5000,
  file_cache_ttl_ms = 10000,
  include_hidden = false,
  ignore_dirs = { ".git", "node_modules", ".venv", "__pycache__", "target", "dist", "build" },
}
```

## Buffer Keymaps (all configurable via `opts.keymaps`)

| Mode | Key | Option | Action |
| --- | --- | --- | --- |
| `i` | `<C-s>` | `send_insert` | Send prompt |
| `n` | `<CR>` | `send` | Send prompt (in prompt area) / open agent log (channel task header) / toggle Thought or Tool block |
| `n` | `i` | `focus_prompt` | Jump to prompt and enter Insert mode (when in transcript) |
| `n` | `za` | `toggle_block` | Toggle Thought/Tool block at cursor |
| `n` | `<C-c>` | `cancel` | Cancel active turn (channel: task at cursor, or all tasks) |
| `n` | `<localleader>p` | `approve_select` | Pick permission response (direct bindings `allow_once`, `allow_always`, `reject`, `reject_reason` default to `false`) |
| `n` | `<localleader>c` | `select_config` | Chat or agent log: switch config option (mode, model, effort, etc.) |
| `n` | `<localleader>s` | `stop` | Stop session subprocess |
| `n` | `<localleader>h` | `handoff` | Hand off to a new chat or channel |
| `n` | `<localleader>v` | `review` | Single chat only: review the last answer and uncommitted changes with another provider |
| `x` | `<localleader>q` | `quote` | Quote the selected transcript text in the prompt with a comment; repeat to collect several |
| `n` | `<localleader>f` | `changed_files` | Open files edited in the turn at cursor (or the last turn) in the quickfix window |
| `n` | `<localleader>o` | `tool_output` | Show the full output of the tool block at cursor (`q` closes) |
| `n` | `<localleader>e` | `edit_message` | Channel: edit a waiting/queued/blocked message at cursor |
| `n` | `<localleader>u` | `recall` | Channel: recall the message or answer at cursor |
| `n` | `@` | `mention_topic` | Channel: on a task title or status line, quick-reply to its topic in a popup |
| `n` | `#` | `refer_answer` | Channel: on a task title or status line, append its `#r12` reference to the prompt |
| `n` | `gf` | *(built-in)* | Channel & log: open task log on a title/status line, jump to `#r12`, or fall back to standard `gf` |
| `n` | `]]` / `[[` | `next_prompt` / `prev_prompt` | Next / previous message of yours |
| `n` | `]c` / `[c` | `next_change` / `prev_change` | Next / previous file change |
| `n` | `]e` / `[e` | `next_error` / `prev_error` | Next / previous error |

## Visuals & Highlights

- **Rails & token highlights**: Each message has a color-coded bar at the left by author, and your messages get a subtle background tint. In channels and their logs, `@mentions`, `#r12`, `after:`, and slash commands are highlighted both in messages and live as you type.
- **Live winbar**: Channel winbars show up to four agents (busy ones first) with status icons: spinner (working), `▲` (needs your answer), `◷` (waiting), `⊘` (blocked), `●` (idle), or `○` (not running). Single chats show provider, active options, and status. Disable with `winbar = false`.
- **Avatars**: Every title displays an avatar over the `##` heading (`##` stays in the underlying Markdown buffer): a person icon for you and a provider icon for agents (`✦` agy, `✻` claude, `⬢` codex). Named agents display their provider alongside (`dev (claude)`). Agents in a channel cycle through six distinct accent colors in order of appearance.

The default user icon requires a [Nerd Font](https://www.nerdfonts.com). Any 1- or 2-cell icon or emoji works instead:

```lua
opts = {
  avatars = { user = "🧑", claude = "✻", agent = "🤖" }, -- `agent` is the fallback icon
}
```

Colors derive automatically from your colorscheme. To customize them, override `HuddleUser` and `HuddleAgent1`–`HuddleAgent6` (titles), or append `Line` (backgrounds), `Avatar`, or `Mention`. Token and chrome groups include `HuddleMention`, `HuddleMentionAll`, `HuddleRef`, `HuddleDep`, `HuddleCmd`, `HuddleMeta` (right side of titles), and `HuddleActionHint` (inline key hints).

## Testing

The automated test suite uses mock CLI servers (`tests/mock_cli_servers.py`). Real CLI verification is tracked in the [Providers & CLI Integration](#providers--cli-integration) table above.

```bash
nvim --headless -u NONE -l tests/run_tests.lua                            # full suite
nvim --headless -u NONE -l tests/run_tests.lua channel_edit permission    # specific specs
TEST_SHARD=1/4 nvim --headless -u NONE -l tests/run_tests.lua             # shard for parallel runs
```

Specs live in `tests/spec/*_spec.lua` with shared utilities in `tests/helpers.lua`. New spec files are discovered automatically.

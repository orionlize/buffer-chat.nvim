# huddle.nvim

Agent channels in Neovim: put `agy`, `claude`, and `codex` in one buffer, and let them work with you and each other.

Minimal, buffer-native **direct CLI** chat client for Neovim `0.13+`. No external npm adapters required.

- Lives directly in a standard Neovim buffer (`filetype=markdown`) — keep your own splits, tabs, LazyVim layout, `gf`, copy/paste, and file preview workflow.
- **File I/O and terminal stay on the agent CLI side** — Neovim focuses purely on chat presentation and permission prompts.
- **One buffer = one isolated CLI subprocess**.
- Directly speaks the native stdio protocol of **`agy`**, **`claude`**, and **`codex`**.

## CLI integration tests

| Provider | Status with the real CLI |
| --- | --- |
| `agy` | Passed |
| Claude Code (`claude`) | Passed |
| Codex (`codex`) | Passed |

## Setup (lazy.nvim / LazyVim)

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

### Coming from buffer-chat.nvim

- The module is `huddle` (`require("huddle").setup()`), and the plugin has one command, `:Huddle` (see [Commands](#commands)).
- Highlight groups start with `Huddle` instead of `BufferChat`, and the `blink.cmp` source is `huddle` instead of `buffer_chat`.
- Saved channels are kept: as long as there is no `stdpath("state")/huddle`, the old `stdpath("state")/buffer-chat` is used. To move them, close Neovim and run `mv ~/.local/state/nvim/buffer-chat ~/.local/state/nvim/huddle`.

### Default providers

| Provider | CLI command | Notes |
| --- | --- | --- |
| `agy` | `agy acp --stdio` | Uses the built-in Agent Client Protocol (ACP) server for streaming, interactive permissions, session resume, and configuration changes. |
| `claude` | `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --replay-user-messages --permission-prompt-tool stdio` | Persistent NDJSON + control protocol (`can_use_tool`, `interrupt`, `set_permission_mode`, `set_model`, `apply_flag_settings`); session listing reads `~/.claude/projects/`. |
| `codex` | `codex app-server --stdio` | Built-in Codex CLI JSON-RPC v2 stdio server (no `codex-acp`); supports streaming deltas, diffs, plans, approval prompts, `turn/interrupt`, `model/list`, `thread/list`, and `thread/resume`. |

Authentication:
- `agy`: `agy login`
- `claude`: sign in via `claude` or export `ANTHROPIC_API_KEY`
- `codex`: `codex login` or export `CODEX_API_KEY` / `OPENAI_API_KEY`

> Use `:Huddle resume agy` to pick a saved session or `:Huddle resume agy <session_id>` to load one directly.

Override, customize, or add alias providers via `opts.providers`:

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

## Commands

- `:Huddle [channel]` — Open a channel of the current directory; without a name, choose or create one (see [Channels](#channels))
- `:Huddle chat [provider]` — Open a new chat with one provider in the current window
- `:Huddle resume [provider] [session_id]` — Resume a saved session (interactive picker for `agy`, `claude`, and `codex`, or pass `session_id` directly for any provider)
- `:Huddle next` — Go to another chat that needs an answer, or that finished while it was not visible
- `:[range]Huddle ref` — In a file: insert `@path` or `@path:L1-L2` into the prompt of the last chat
- `:Huddle log` — Open the CLI debug trace log (when `log_file` is configured)
- `:checkhealth huddle`

A channel named like a subcommand, such as `next`, opens with the picker or `/channel next`.

Everything else is done in the chat buffer, with [keymaps](#buffer-keymaps-all-configurable-via-optskeymaps) and slash commands. `/model`, `/effort`, and `/mode` switch options, and those of the CLI itself work too. In a chat with one provider, `/handoff [provider] <goal>` continues in a new chat without compaction: the current agent drafts a prompt for the goal, which lands in the new chat's prompt area for you to edit and send. Without a provider, the current one is used. In a channel, `/handoff` opens another channel (see below).

### Channels

A channel is a chat that you share with all configured providers. `:Huddle` lists the channels of the working directory to choose from, and `:Huddle main` opens the channel `main`. Each directory has its own channels, and you can add more.

- `/add claude fix the test` opens a new topic, `claude#01`, with a new agent session and its own context, and gives it that task. The next `/add claude` opens `claude#02`. `/add claude` alone opens the topic without a task; its CLI starts with the first message. This also works in a provider's log.
- `/add claude:reviewer check the parser` gives the new agent a name of its own. Use it like any other: `@reviewer`, `after:reviewer`, `/cancel reviewer`. It has no number, and `after:claude` includes it. Names can have letters (also `评审`), digits, `-`, and `_`, and are case-sensitive. Each is used once in a channel; names of providers, `all`, and `user` are not possible.
- `/add claude,codex compare the parsers` adds several, which work at the same time in the same directory. A message can have several lines that start with `/add`; every agent in it gets the whole message.
- `/add all is this design sound?` adds one agent of every provider. They answer independently: each is told not to wait for the others or look up their answers. Providers that cannot be started (CLI not installed) are left out.
- `/bots` lists all agents of the channel, also in a provider's log: what each is doing now, or its last answer (`idle, last answer #r12`), and its first message. Choose one to put its mention (`@claude#01`) in the channel's prompt.
- `@` only calls agents that are in the channel already. `@claude` alone is refused, and the message stays in the prompt. The exception is a provider that the same message adds.
- `@all what do you think of #r3?` asks every topic of the channel, including old ones, which are resumed. They answer independently, as with `/add all`. A topic that the message also mentions by name gets one task, with the `after:` of its own mention. All of them edit the same directory, so this suits questions and reviews better than changes.
- `@claude#01 and the docs?` continues that topic in the same session (`@claude#1` is the same). If it is busy, the message is queued. A number that does not exist is refused; the message stays in the prompt.
- `#r12` refers to one answer, of any topic: `@codex#01 check #r12` puts that answer in the prompt. The id is in the title of each answer. Type `#` to choose from the answers, or `@` to choose a topic. Press `gf` on a `#r12` in a message, an answer, your prompt, or a provider's log to go to that answer, `<C-o>` to go back.
- On the title or status line of a task, press `@` for a quick reply: a small window opens, and `<CR>` sends the text to that topic (`@claude#01`). `<C-j>` starts a new line. `<Esc>` twice, `<C-c>`, or leaving the window closes it; unsent text is there again the next time. Your prompt is not touched.
- In the same places, `#` adds a reference to the answer (`#r12`) at the end of your prompt, and you go on typing there. Your draft is kept, so `#` on several titles collects several answers; `<C-o>` in Normal mode goes back to the title. Everywhere else, `@` and `#` are the usual Vim commands.
- A message without a mention is kept as a note. No provider is started.
- Each task has one status line below its title that is updated in place: current step, tool or wait. When the task is done, the provider's final output (what it wrote after its last tool call) takes its place, and the right side of the title shows the id, the duration, the number of edited files, and the time. The status line stays if the task failed, was cancelled, or has no output. Open permission requests and questions are also shown until you answer them.
- With the cursor on one of your messages, or on the title or status line of a task, the title shows the keys that work there.
- Everything else is in the provider's log, a separate buffer with the full session. Press `<CR>` or `gf` on the provider's title (`## claude#01 · #r12 · [log](...)` in the buffer, shown as `claude#01 … #r12 · log ↗`) to open it, `<C-o>` to go back. The cursor stays on the title while the status line below it is updated. The `huddle://...` link is the name of that buffer, so `:edit` works too. A prompt sent from a log is posted to the channel for that session, and queued if it is busy; `<C-c>` there cancels only that session.
- The logs of finished tasks can still be opened after a restart of Neovim. The provider's saved session is then resumed as a separate chat: prompts you send there do not go to the channel. The buffer exists once you have opened it with `<CR>` or `gf`; `:edit` does not work before that. Answers saved by versions without this feature have no link.
- A topic sees its own messages, your notes, the answers you refer to, and the outputs it waited for with `after:`. It does not see other topics, but is told what the others are working on right now and where the full chat is saved, in case the task needs it. If the notes are too long, older ones are left out.
- Topics keep their numbers and sessions after a restart of Neovim: `@claude#01` resumes the saved CLI session. If the CLI no longer has it, a new session gets the messages of the topic instead.
- Each topic is a separate CLI process, and all of them edit the same directory. Up to four idle processes are kept in each channel; older ones are stopped and resumed when you continue the topic. A topic whose options you changed with `<localleader>c` is not stopped.
- Only your mentions count. Providers cannot call each other.
- Mentions in quoted lines (`> `), code spans, code blocks, and paths such as `@claude/file.lua` do not count. Neither do numbers that are not topics, such as `@claude#0` (topics are 1 to 9999); a message with no other mention is then kept as a note.
- `/cancel @claude#01` cancels the task that topic is working on, or its next one if it only has waiting tasks. Later tasks of the topic stay queued, and tasks waiting for the cancelled one are blocked (see below). It takes several names (`/cancel @claude#01 @codex#02`) and `/cancel all`. The number can be left out if only one topic of the provider has tasks. In a provider's log, `/cancel` alone cancels that provider's running task. If a name is wrong, nothing is cancelled and the command stays in the prompt.
- `<localleader>e` on a message, or on the title or status line of its task, edits it as long as one of its agents has not started (queued, waiting, or blocked). If only one message is waiting, the cursor can be anywhere else, such as in the prompt. The text goes to the prompt area, and the message's waiting tasks are on hold until you send it. `<C-c>` in the prompt area (Normal mode) leaves the message as it was. Your unsent draft comes back in both cases.
  - Mentions, `after:`, and `#r12` can be changed too. An agent you add gets a task, and the waiting task of one you remove is cancelled. Remove the `after:` of a blocked task to run it without the cancelled one. An `after:` you leave as it is still means the same tasks as before.
  - Agents that already started keep the text they got, and their mentions have to stay in the message. Messages you sent to a running turn outside the channel cannot be edited.
- `/recall #r12` withdraws an answer, so that wrong content does not stay in the agents' context. `/recall` alone lists all messages and answers to choose from, and `<localleader>u` recalls the one at the cursor. Recalling a message of yours cancels its tasks and also recalls the answers to it. Tasks waiting for the cancelled ones are not run.
  - A CLI session cannot forget a single message. So every agent that wrote or read a recalled one starts a new session with its next task, which gets the remaining messages of its topic. It loses what else it had in its context, such as files it has read, and options changed with `<localleader>c`. The channel shows which agents this affects. One that is in the middle of another task finishes it first; `/cancel` stops it.
  - Recalled messages are shown as `recalled` without their text, and `#r12` can no longer refer to them. The text is also taken out of the channel's saved messages, but kept in `archive/<channel>-recalled.jsonl` (see `/clear`); delete it there if it is a secret.
  - File changes are not undone. Other answers that repeat the wrong content stay until you recall them too. Answers saved by versions without `/recall` are not recalled with your message, only on their own.
- `/remove @claude#01` takes an agent out of the channel: its session ends and its tasks are cancelled. Tasks waiting for them are not run. It takes several names and `/remove all`; in a provider's log, `/remove` alone removes that agent. Its answers stay, and `#r12` still refers to them. A number is not used again until the channel is cleared, but `/add claude:reviewer` can use the name of a removed `reviewer`; the new agent does not get the old one's messages.
- `/clear` empties the channel and ends the providers' sessions. The agents stay, with their names and numbers, but each starts a new session that knows nothing of the earlier chat; options changed with `<localleader>c` are the default ones again. Their logs are closed. To take agents out, use `/remove`. The messages are not deleted: they are moved to `archive/<channel>-<date>-<time>.jsonl` in the directory's folder below `stdpath("state")/huddle/groups/`, and the path is shown. Archives are never removed automatically.

Several channels keep different kinds of work in one project apart, for example requirements, development, and review:

- `/channel review` opens the channel `review` in the current window, and creates it if there is none. `/channel` alone or `:Huddle` without a name lists the channels with what is going on in them: running and waiting tasks, open questions, and new answers. `main` has the messages of the earlier group chat.
- Each channel is a chat of its own, with its own messages, notes, topics, and answer ids: `claude#01` in `review` is not the `claude#01` in `main`. `@`, `after:`, `#r12`, `/cancel`, `/recall`, `/remove`, `<C-c>`, and `/clear` work only within a channel. To take work to another channel, use `/handoff`.
- `/handoff review check the new parser` starts the channel `review` from this one. An agent of this channel drafts the first message for that goal, with the decisions, state, and files that matter; `review` opens right away, and the draft lands in its prompt for you to edit and send. Nothing is sent there before that. If the channel exists already, the draft is added to your unsent prompt there.
  - The topic that answered last writes the draft. Mention another one to choose it: `/handoff review @claude#02 check the new parser`. In a provider's log, it is that provider's topic. If the topic is busy, the request is queued.
  - The draft starts with `/add` and the same provider. Name others without a number to add them instead: `/handoff review @codex check the new parser`, or `@all` for every provider. `#r12` in the goal gives the writer that answer.
  - The request and the draft are also in the channel you came from, like any other task. `<localleader>h` does the same: it asks for the name and the goal; on the title of a task, that topic writes the draft.
- Work goes on in channels you are not looking at, and your unsent prompt stays there. You are notified when a task there is done, and `:Huddle next` goes to it.
- All channels edit the same directory. An agent that starts is told what is running in the other open channels.
- Names are not case-sensitive and can have letters (also `需求`), digits, `-`, `_`, and `.`. A channel without messages is gone when you close it, so `/remove all`, `/clear`, and closing the buffer removes one from the list; its archived messages stay.

Tasks can wait for each other:

- `/add codex after:claude review the fix` starts `codex` when `claude` is done, with its output in the prompt. In one message, use a line for each: `/add claude fix the bug`, then `/add codex after:claude review the fix`. `after:` belongs to the mention or `/add` before it (or to all mentions, if it comes first) and takes several names: `after:claude,agy`. It covers all unfinished tasks those providers have at that moment, in all their topics; `after:claude#02` covers one topic. If there are none, the task starts right away with the last answer of that provider or topic.
- `after:all` stands for every provider: `/add claude after:all sum up` after an `/add all` waits for those still working and gets the last answer of the others. The lines `/add all review this` and `/add claude after:all sum up` do it in one message; `claude` then starts last. `/add all after:all comment on these answers` starts a second round.
- Names in an `after:` list never start an agent. If a list has both valid and unknown names, the message is not sent. An `after:` without any valid name is ordinary text, so check the spelling.
- `/add claude after:claude now add tests` waits for the other `claude` topics and then opens a new one. To go on in the same one, use `@claude#01 now add tests`; it is queued until the topic is free.
- When a provider starts, it is told what the others are working on. It can decide to wait for them; it is then given its task again with their output. Providers that are already running are not told about tasks added later.
- If a task fails, tasks waiting for it are not run.
- If a task is cancelled, tasks waiting for it are blocked. Send a message to its topic, such as `@claude#01 go on, but keep the API`, to continue: the blocked tasks then wait for this new task and get its output. To give up a blocked task, cancel it too. Blocked and queued tasks are not kept when Neovim exits.

Messages are saved in `stdpath("state")/huddle/groups/` and come back when you reopen the channel. In chats saved by older versions, `claude` becomes `claude#01`, and answers get ids in order. `<C-c>` on the title or status line of a task cancels only that task, running or queued. Anywhere else in the channel it cancels all running turns and drops all queued and blocked tasks. Options such as model and mode come from `opts.providers`, and can be changed with `<localleader>c` in a provider's log; reviews with `<localleader>v` are not available here.

### Sending while a turn is running

With `claude` and `agy`, sending a prompt during a turn passes it to the running agent. The agent sees it at its next step, for example after the current tool call; it does not interrupt text being written or a running command. To stop immediately, cancel first. Cancelling also withdraws messages the agent has not picked up; they stay in the transcript, marked `not applied`.

While `agy` waits for a permission answer, your message is held and sent once you have answered.

`codex` does not support this yet. Slash commands cannot be sent during a turn. With a custom `cmd` for `claude`, include `--replay-user-messages` to enable it.

### Reviewing file changes

Permission requests for file edits show a diff against the file on disk. If an edit cannot be matched to the file, only the changed snippets are shown.

Press `<localleader>p` to reopen a dismissed permission picker or open it when `auto_prompt_permissions = false`. To bind individual actions, set `allow_once`, `allow_always`, `reject` or `reject_reason` in `opts.keymaps`.

Choose **Reject with reason...** to explain a rejection. `claude` gets it with the rejection and `agy` as a message during the turn; `codex` gets it as the next prompt when the turn ends. If you cancel the turn first, the reason is not sent.

### After a turn

If the agent edited files, the turn ends with a list of them. It covers the agent's edit tools only, not files changed by shell commands. Neovim buffers of these files are reloaded (when `autoread` is on); files with unsaved changes are left alone and marked in the list.

When a turn ends in a chat that is not visible, you get a notification. Set `notify_turn_end = false` to turn it off.

### Review permissions

`<localleader>v` has another provider check the last answer and any uncommitted changes, in a new chat that starts right away. It uses `opts.review_provider` (default `"claude"`), even when the current chat uses the same provider; the review always runs in a new session. Set it to `false` to choose among the other available providers each time. Reviewers are told not to change files, and start in a restricted mode: `codex` in `read-only`, `claude` in `manual`, and `agy` in `default`. `claude` asks before editing unless your own permission settings already allow it. `agy` edits most files without asking even in `default` mode; to be asked, add `"ask": ["write_file(*)"]` under `permissions` in `~/.gemini/antigravity-cli/settings.json`. This applies to all your `agy` sessions.

## Completion (`blink.cmp`)

`huddle` registers a native `blink.cmp` source (`huddle.completion.blink`) automatically when `blink.cmp` is loaded (including lazy-loading via `lazy.nvim`). It activates **only inside the prompt area** of a `huddle` buffer, never in regular Markdown files or the transcript area.

| Trigger | Providers | Source |
| --- | --- | --- |
| `/` | `claude`, `agy`, `codex` | Dynamic CLI commands & skills (`claude` `initialize` `commands` + `system.init` `slash_commands`/`skills`; `agy` `available_commands_update` + `.agents/skills`, `~/.gemini/config/skills`, `~/.agents/skills`, builtin skills; `claude` `.claude/commands` & `.claude/skills` fallback; `codex` `~/.codex/prompts` if present) |
| `$` | `codex` | Native Codex skills from `skills/list` (auto-refreshed on `skills/changed`, with disk fallback). Referencing `$skill` on submit also attaches structured `{ type = "skill", name, path }` entries to `turn/start`. |
| `after:` | channels and their logs | `all` (if there are several); agents that have unfinished tasks, with what they are doing now (those with a name of their own by that name), and agents mentioned in the same message (the agent that waits only if it was mentioned before too). Also after a comma: `after:claude,` |
| `/channel ` | channels and their logs | Channels of the directory, with what is going on in them |
| `/cancel ` | channels and their logs | Topics that have unfinished tasks, with what they are doing now, and `all` |
| `/add ` | channels and their logs | Providers, and `all`. Also after a comma: `/add claude,` |
| `@` | all | Topics and `@all` (channels only); workspace files & directories relative to session `cwd` (via `fd` / `rg` / `git` / Lua fallback), with currently open buffers prioritized |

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

| Mode | Key | Action |
| --- | --- | --- |
| `i` | `<C-s>` | Send prompt |
| `n` | `<CR>` | Send prompt (in prompt area) / toggle Thought or Tool block |
| `n` | `i` | Jump to prompt and enter Insert mode (when in transcript) |
| `n` | `za` | Toggle Thought/Tool block at cursor |
| `n` | `<C-c>` | Cancel active turn (channel: the task at the cursor, or all) |
| `n` | `<localleader>p` | Pick permission response |
| `n` | `<localleader>c` | Chat or agent log: switch config option (mode, model, effort, etc.) |
| `n` | `<localleader>s` | Stop session subprocess |
| `n` | `<localleader>h` | Hand off to a new chat (asks for the goal; `/handoff <provider> <goal>` changes the provider), or from a channel to a new channel (asks for its name too) |
| `n` | `<localleader>v` | Single chat only: review the last answer with another provider |
| `x` | `<localleader>q` | Quote the selected transcript text in the prompt with a comment; repeat to collect several |
| `n` | `<localleader>f` | List the files edited in the turn at the cursor, or in the last one, in the quickfix window |
| `n` | `<localleader>o` | Show the full output of the tool block at the cursor (`tool_output`); `q` closes it |
| `n` | `<localleader>e` | Channel: edit the message at the cursor while an agent has not started on it |
| `n` | `<localleader>u` | Channel: recall the message or answer at the cursor (`recall`) |
| `n` | `@` | Channel: on the title or status line of a task, reply to its topic in a small window (`mention_topic`) |
| `n` | `#` | Channel: on the title or status line of a task, refer to its answer (`refer_answer`) |
| `n` | `gf` | Channel: on a `#r12`, go to that answer; on the title or status line of a task, open the log |
| `n` | `]]` / `[[` | Next / previous message of yours |
| `n` | `]c` / `[c` | Next / previous file change |
| `n` | `]e` / `[e` | Next / previous error |

## Highlights

Each message has a bar in the color of its author at the left, and yours also have a light background. In channels and their logs, mentions, `#r12`, `after:`, and commands are highlighted in messages and while you type. The winbar of a channel shows up to four agents, busy ones first: a spinner (working), `▲` (needs your answer), `◷` (waiting), `⊘` (blocked), `●` (idle), or `○` (not running).

Every title has an avatar: a person for you, and an icon of the provider for agents (`✦` agy, `✻` claude, `⬢` codex). If an agent has a name of its own, the provider is shown after it: `developer (claude)`. Each agent of the channel has a color, by order of appearance; the colors repeat after six agents. Avatars are only drawn over the `##`, which stays in the buffer.

The person needs a [Nerd Font](https://www.nerdfonts.com). Any icon or emoji of one or two cells works instead:

```lua
opts = {
  avatars = { user = "🧑", claude = "✻", agent = "🤖" }, -- `agent` is for providers without an icon
}
```

The colors come from the color scheme. To change them, define `HuddleUser` and `HuddleAgent1` to `HuddleAgent6` (titles), or the same names with `Line` (backgrounds), `Avatar`, or `Mention` at the end. Others are `HuddleMention`, `HuddleMentionAll`, `HuddleRef`, `HuddleDep`, `HuddleCmd`, `HuddleMeta` (right side of titles), and `HuddleActionHint` (keys in titles).

## Testing

The automated suite uses mock CLI servers. The table above tracks testing with the real CLIs separately.

```bash
nvim --headless -u NONE -l tests/run_tests.lua                            # everything
nvim --headless -u NONE -l tests/run_tests.lua channel_edit permission    # single specs
TEST_SHARD=1/4 nvim --headless -u NONE -l tests/run_tests.lua             # every fourth test, to run parts in parallel
```

The tests are in `tests/spec/*_spec.lua`, by area; what they share is in `tests/helpers.lua`. New spec files are found by themselves.

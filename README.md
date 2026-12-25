# buffer-chat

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
  dir = "~/Projects/buffer-chat", -- or repo URL
  name = "buffer-chat",
  opts = {
    default_provider = "agy",
    review_provider = "claude", -- used by :BufferChatReview; false asks each time
    -- log_file = vim.fn.stdpath("state") .. "/buffer-chat.log",
  },
}
```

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

> Use `:BufferChatResume agy` to pick a saved session or `:BufferChatResume agy <session_id>` to load one directly.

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

- `:BufferChat [provider]` — Open a new chat buffer in the current window
- `:BufferChatResume [provider] [session_id]` — Resume a saved session (interactive picker for `agy`, `claude`, and `codex`, or pass `session_id` directly for any provider)
- `:BufferChatSend` — Send the prompt in the current chat buffer
- `:BufferChatStop` — Stop the CLI subprocess
- `:BufferChatConfig` — Switch CLI config options (mode, model, effort, etc.)
- `:BufferChatHandoff [provider] <goal>` — Continue in a new chat without compaction. The current agent drafts a prompt for the goal; the draft lands in the new chat's prompt area for you to edit and send. Without a provider, the current one is used.
- `:BufferChatReview [provider] [focus]` — Have another provider check the last answer and any uncommitted changes. The review starts immediately in a new chat (see below).
- `:BufferChatGroup` — Open the group chat of the current directory (see below)
- `:BufferChatNext` — Go to another chat that needs an answer, or that finished while it was not visible
- `:BufferChatFiles` — List the files edited in a turn in the quickfix window
- `:[range]BufferChatQuote` — Quote transcript lines in the prompt with a comment
- `:[range]BufferChatRef` — Insert `@path` or `@path:L1-L2` into the active chat prompt
- `:BufferChatLog` — Open the CLI debug trace log (when `log_file` is configured)
- `:checkhealth buffer-chat`

### Group chat

`:BufferChatGroup` opens one chat that you share with all configured providers. There is one per working directory.

- `@claude fix the test` gives that provider a task. Mention several to have them work at the same time, in the same directory.
- A message without a mention is kept as a note. No provider is started.
- Each task has one status line that is updated in place: current step, tool or wait, then the result. When the task is over, the provider's final output (what it wrote after its last tool call) appears below it. Open permission requests and questions are also shown until you answer them.
- Everything else is in the provider's log, a separate buffer with the full session. Press `<CR>` or `gf` on the status line to open it, `<C-o>` to go back. The `[log](buffer-chat://...)` link is the name of that buffer, so `:edit` works too. A prompt sent from a log is posted to the group for that session, and queued if it is busy; `<C-c>` there cancels only that session.
- A provider gets every group message it has not read yet: your notes, your messages to others, and the other providers' final outputs. If that is too long, older messages are left out and it is given the path of the full log.
- Mentioning a provider that is still working starts another session of it, which takes the task right away. It is named `claude#2` (then `claude#3`, ...), has its own log and context, and reads the group messages like any other provider. Idle sessions are reused, lowest number first.
- `@claude#2` gives the task to that session, for example to follow up on its work; `@claude#1` is the first one. If the session is busy, the task is queued. You can also use numbers to start several at once: `@claude#1 write the docs, @claude#2 write the tests`. Each session is a separate CLI process, and all of them edit the same directory.
- Only your mentions count. Providers cannot call each other.
- Mentions in quoted lines (`> `) and paths such as `@claude/file.lua` do not count.
- `/clear` deletes all messages and ends the providers' sessions, so they forget the chat too. This cannot be undone.

Tasks can wait for each other:

- `@claude fix the bug, @codex after:claude review the fix` starts `codex` when `claude` is done, with its output in the prompt. `after:` belongs to the mention before it (or to all mentions, if it comes first) and takes several names: `after:claude,agy`. It covers all tasks those providers have at that moment, in all their sessions; `after:claude#2` covers one session.
- `@claude after:claude now add tests` waits for `claude`'s own earlier tasks and continues in the same session, instead of starting another one.
- When a provider starts, it is told what the others are working on. It can decide to wait for them; it is then given its task again with their output. Providers that are already running are not told about tasks added later.
- If a task fails or is cancelled, tasks waiting for it are not run.

Messages are saved in `stdpath("state")/buffer-chat/groups/` and come back when you reopen the group. The logs do not; the providers start new sessions and read the saved messages. `<C-c>` in the group cancels all running turns and drops queued tasks. Options such as model and mode come from `opts.providers`, and can be changed with `:BufferChatConfig` in a provider's log; handoff and review are not available here.

### Sending while a turn is running

With `claude` and `agy`, sending a prompt during a turn passes it to the running agent. The agent sees it at its next step, for example after the current tool call; it does not interrupt text being written or a running command. To stop immediately, cancel first. Cancelling also withdraws messages the agent has not picked up; they stay in the transcript, marked `not applied`.

While `agy` waits for a permission answer, your message is held and sent once you have answered.

`codex` does not support this yet. Slash commands cannot be sent during a turn. With a custom `cmd` for `claude`, include `--replay-user-messages` to enable it.

### Reviewing file changes

Permission requests for file edits show a diff against the file on disk. If an edit cannot be matched to the file, only the changed snippets are shown.

`<localleader>R` rejects with a reason. `claude` gets it with the rejection and `agy` as a message during the turn; `codex` gets it as the next prompt when the turn ends. If you cancel the turn first, the reason is not sent.

### After a turn

If the agent edited files, the turn ends with a list of them. It covers the agent's edit tools only, not files changed by shell commands. Neovim buffers of these files are reloaded (when `autoread` is on); files with unsaved changes are left alone and marked in the list.

When a turn ends in a chat that is not visible, you get a notification. Set `notify_turn_end = false` to turn it off.

### Review permissions

Without a provider argument, `:BufferChatReview` uses `opts.review_provider` (default `"claude"`), even when the current chat uses the same provider; the review always runs in a new session. Set it to `false` to choose among the other available providers each time. Reviewers are told not to change files, and start in a restricted mode: `codex` in `read-only`, `claude` in `manual`, and `agy` in `default`. `claude` asks before editing unless your own permission settings already allow it. `agy` edits most files without asking even in `default` mode; to be asked, add `"ask": ["write_file(*)"]` under `permissions` in `~/.gemini/antigravity-cli/settings.json`. This applies to all your `agy` sessions.

## Completion (`blink.cmp`)

`buffer-chat` registers a native `blink.cmp` source (`buffer-chat.completion.blink`) automatically when `blink.cmp` is loaded (including lazy-loading via `lazy.nvim`). It activates **only inside the prompt area** of a `buffer-chat` buffer, never in regular Markdown files or the transcript area.

| Trigger | Providers | Source |
| --- | --- | --- |
| `/` | `claude`, `agy`, `codex` | Dynamic CLI commands & skills (`claude` `initialize` `commands` + `system.init` `slash_commands`/`skills`; `agy` `available_commands_update` + `.agents/skills`, `~/.gemini/config/skills`, `~/.agents/skills`, builtin skills; `claude` `.claude/commands` & `.claude/skills` fallback; `codex` `~/.codex/prompts` if present) |
| `$` | `codex` | Native Codex skills from `skills/list` (auto-refreshed on `skills/changed`, with disk fallback). Referencing `$skill` on submit also attaches structured `{ type = "skill", name, path }` entries to `turn/start`. |
| `@` | all | Providers (group chat only); workspace files & directories relative to session `cwd` (via `fd` / `rg` / `git` / Lua fallback), with currently open buffers prioritized |

Optional explicit `blink.cmp` configuration (not required when auto-registration is enabled):

```lua
{
  "saghen/blink.cmp",
  opts = {
    sources = {
      per_filetype = {
        markdown = { inherit_defaults = true, "buffer_chat" },
      },
      providers = {
        buffer_chat = {
          name = "BufferChat",
          module = "buffer-chat.completion.blink",
          min_keyword_length = 0,
          score_offset = 100,
        },
      },
    },
  },
}
```

Configuration defaults in `require("buffer-chat").setup({ completion = ... })`:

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
| `n` | `<C-c>` | Cancel active turn |
| `n` | `<localleader>a` | Allow permission once |
| `n` | `<localleader>A` | Allow permission always |
| `n` | `<localleader>r` | Reject permission |
| `n` | `<localleader>R` | Reject permission and tell the agent why |
| `n` | `<localleader>p` | Pick permission response |
| `n` | `<localleader>c` | Switch config option (mode, model, effort, etc.) |
| `n` | `<localleader>s` | Stop session subprocess |
| `n` | `<localleader>h` | Hand off to a new chat (asks for the goal) |
| `n` | `<localleader>v` | Review the last answer with another provider |
| `x` | `<localleader>q` | Quote the selected transcript text in the prompt with a comment; repeat to collect several |
| `n` | `<localleader>f` | List the files edited in the turn at the cursor, or in the last one, in the quickfix window |
| `n` | `]]` / `[[` | Next / previous message of yours |
| `n` | `]c` / `[c` | Next / previous file change |
| `n` | `]e` / `[e` | Next / previous error |

## Testing

The automated suite uses mock CLI servers. The table above tracks testing with the real CLIs separately.

```bash
nvim --headless -u NONE -l tests/run_tests.lua
```

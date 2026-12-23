# buffer-chat

Minimal, buffer-native **direct CLI** chat client for Neovim `0.13+`. No ACP layer, no external npm adapters.

- Lives directly in a standard Neovim buffer (`filetype=markdown`) — keep your own splits, tabs, LazyVim layout, `gf`, copy/paste, and file preview workflow.
- **File I/O and terminal stay on the agent CLI side** — Neovim focuses purely on chat presentation and permission prompts.
- **One buffer = one isolated CLI subprocess**.
- Directly speaks the native stdio protocol of **`agy`**, **`claude`**, and **`codex`**.

## Setup (lazy.nvim / LazyVim)

```lua
{
  dir = "~/Projects/buffer-chat", -- or repo URL
  name = "buffer-chat",
  opts = {
    default_provider = "agy",
    -- log_file = vim.fn.stdpath("state") .. "/buffer-chat.log",
  },
}
```

### Default providers

| Provider | CLI command | Notes |
| --- | --- | --- |
| `agy` | `agy --input-format stream-json --output-format stream-json` | Persistent NDJSON stream; supports `sandbox`, `dangerously_skip_permissions`, `agent`, `mode`, `model`, `effort`, `add_dirs`, `args`, `env`, `cwd`. Changing `mode`/`model`/`effort` restarts with `--conversation <id>`. |
| `claude` | `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-prompt-tool stdio` | Persistent NDJSON + control protocol (`can_use_tool`, `interrupt`, `set_permission_mode`, `set_model`, `set_effort`); session listing reads `~/.claude/projects/`. |
| `codex` | `codex app-server --stdio` | Built-in Codex CLI JSON-RPC v2 stdio server (no `codex-acp`); supports streaming deltas, diffs, plans, approval prompts, `turn/interrupt`, `model/list`, `thread/list`, and `thread/resume`. |

Authentication:
- `agy`: `agy login`
- `claude`: sign in via `claude` or export `ANTHROPIC_API_KEY`
- `codex`: `codex login` or export `CODEX_API_KEY` / `OPENAI_API_KEY`

> Note on `agy`: `agy`'s `stream-json` mode does not currently expose interactive permission prompts over stdio. Use `mode` (`auto`, `accept-edits`, `plan`) / `sandbox` / `dangerously_skip_permissions` to control permissions and cancel via `SIGINT`. `:BufferChatResume agy` lists saved conversations via `agy conversations list --sort age --limit 0` (sorted newest first; the subcommand does not filter by `cwd`), or you can pass a conversation ID directly with `:BufferChatResume agy <conversation_id>`. History replay reads `~/.gemini/antigravity-cli/brain/<conversation_id>/.system_generated/logs/transcript_full.jsonl` (falling back to `transcript.jsonl`) when present.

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

## Commands

- `:BufferChat [provider]` — Open a new chat buffer in the current window
- `:BufferChatResume [provider] [session_id]` — Resume a saved session (interactive picker for `agy`, `claude`, and `codex`, or pass `session_id` directly for any provider)
- `:BufferChatSend` — Send the prompt in the current chat buffer
- `:BufferChatCancel` — Cancel the active turn
- `:BufferChatStop` — Stop the CLI subprocess
- `:BufferChatConfig` — Switch CLI config options (mode, model, effort, etc.)
- `:BufferChatApprove` — Pick response for a pending permission request
- `:[range]BufferChatRef` — Insert `@path` or `@path:L1-L2` into the active chat prompt
- `:BufferChatLog` — Open the CLI debug trace log (when `log_file` is configured)
- `:checkhealth buffer-chat`

## Completion (`blink.cmp`)

`buffer-chat` registers a native `blink.cmp` source (`buffer-chat.completion.blink`) automatically when `blink.cmp` is loaded (including lazy-loading via `lazy.nvim`). It activates **only inside the prompt area** of a `buffer-chat` buffer, never in regular Markdown files or the transcript area.

| Trigger | Providers | Source |
| --- | --- | --- |
| `/` | `claude`, `agy`, `codex` | Dynamic CLI commands & skills (`claude` `initialize` `commands` + `system.init` `slash_commands`/`skills`; `agy` `init` + `.agents/skills`, `~/.gemini/config/skills`, `~/.agents/skills`, builtin skills; `claude` `.claude/commands` & `.claude/skills` fallback; `codex` `~/.codex/prompts` if present) |
| `$` | `codex` | Native Codex skills from `skills/list` (auto-refreshed on `skills/changed`, with disk fallback). Referencing `$skill` on submit also attaches structured `{ type = "skill", name, path }` entries to `turn/start`. |
| `@` | all | Workspace files & directories relative to session `cwd` (via `fd` / `rg` / `git` / Lua fallback), with currently open buffers prioritized |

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
| `n` | `<localleader>p` | Pick permission response |
| `n` | `<localleader>c` | Switch config option (mode, model, effort, etc.) |
| `n` | `<localleader>s` | Stop session subprocess |

## Testing

```bash
nvim --headless -u NONE -l tests/run_tests.lua
```

# agentfile.nvim

A chat with a coding agent in one Neovim buffer. The chat is a plain `.agentfile`
file: you type under `[me]`, save with `:w`, and the model's reply, tool calls and
tool results are written back into the same file.

Requires Neovim 0.10+ and [nui.nvim](https://github.com/MunifTanjim/nui.nvim)
(used for the command progress popup).

## Install

```lua
{
  "minhnhat97kg/agentfile.nvim",
  dependencies = { "MunifTanjim/nui.nvim" },
  config = function()
    require("agentfile").setup()
  end,
}
```

## Use

1. Run `:Agentfile` to open `chat.agentfile` (or `:Agentfile path/to/chat.agentfile`).
   A new chat is only an empty `[me]` block:
   ```markdown
   [me]
   ```
2. Type your request under `[me]` and press `<CR>` (or save with `:w`). The model replies in an
   `[agent]` block and may call tools; the next `[me]` block is ready when it is done.
3. Run `:Agentfile` again to hide the panel. Your text is kept.

Add context before asking: `:Agentfile add` (current file), `:Agentfile add lua/x.lua docs/*.md`,
`:Agentfile add diff` or `:Agentfile add diff staged`, `:Agentfile add diag`, or select lines
in visual mode and run `:Agentfile add`.

## Commands and keymaps

Everything is one command, `:Agentfile`, with a subcommand. Any other word gives a warning and sends nothing.

| Command | Keymap | Does |
|---|---|---|
| `:Agentfile` | `<leader>at` | Toggle the chat side panel |
| `:Agentfile open [file]` | | Show a chat file, or pick one below the working directory (newest first) when no file is given. It never hides the chat |
| `:Agentfile add [diff [staged] \| diag \| files...]` | `<leader>aa` (normal: current file, visual: selection) | Add context to the chat |
| `:[range]Agentfile ask [question]` | none | Ask a question about the code; the reply is plain text and never changes files |
| `:[range]Agentfile do [task]` | none | Send the lines to the chat as a turn; a reply that is one code block replaces them (no save) |
| `:Agentfile search [question]` | none | Let the model search the project; its hits go to the quickfix list |
| `:Agentfile stop` | `<leader>ax` | Cancel the running request or command |
| `:Agentfile undo` | | Restore the files the agent wrote or edited since your last message (a file you changed since is left alone) |

`:Agentfile do` works on the selected lines (or the current line) of a regular file, up to 200 lines.
Without a task it asks for one. The selection is sent to the last chat as one turn, with the task, the
file name and the line numbers, so the chat's normal agent loop runs it: its history, tools, approval
and trust prompt. The lines stay in the file as a highlighted placeholder until that turn ends. Only a
reply that is exactly one code block replaces them, in one undoable change (`u` undoes it), and the file
is not saved. Any other reply (prose, text around the fence, a cut-off answer) leaves the lines unchanged
and the reply stays in the chat. A failed request or a `:Agentfile stop` changes nothing either. If the
lines changed while waiting, the answer goes to the unnamed register instead. The chat keeps the
exchange, so later turns still have that context.

`:Agentfile ask` sends a question to the chat. With a range, the selected lines go with it as context,
as for `do`; the buffer may be read-only. The turn is answer-only: write, edit and command tools are
refused in it whatever `auto_run_tools` says, and a question that starts with such a call is refused
too. Nothing waits in the file.

`:Agentfile search` runs without a chat buffer and only reads: the model may call `read_file`
and `search`, and only for paths inside the working directory (symlinks resolved, `.env`
files excluded). Other tools are refused. It stops after 8 requests. Its final lines
(`path:line: note`) that point at real lines become the quickfix list; otherwise the list is kept.

In a chat buffer `<CR>` sends the message you are in (or folds the block under the cursor), `<C-s>` sends from
insert mode, `<C-c>` stops the request, `]]` and `[[` jump between blocks, and `g?` lists all keys.

Type `@` in a message to complete a project file name. `@path/to/file` attaches that file's text
(first 8000 characters, up to 5 files per message) to the request; the chat buffer keeps only the
name. Only existing files inside the working directory; `.env` files are never attached.

Tool approval uses the Neovim prompt, not commands. Choose Allow, Deny, or Reject with a reason.

## Chat file

```markdown
[system]          (optional: replaces the default system prompt)
[me]              your request
[think]           model reasoning (folded, not sent back to the model)
[agent]           model reply, with @tool(...) calls
[result id=1 status=ok]   tool output
[error]           request failed; the next save retries it
[reset]           history before this line is not sent
[context]         your task notes; you write it, the plugin never does
```

The latest `[me]` line shows a context estimate, for example `[me](context 1234/32768 · step 2/4)`.
This suffix is UI only.

The file text is never changed for display. Blocks are drawn over it with extmarks:
headers show as `● You`, `● Agent`, `○ Thinking`, tool calls show the complete command,
and `[think]` and finished results are folded (`<Tab>` on the header toggles the fold).
The line under the cursor is shown raw. The colours link to your theme groups
(`AgentfileDot*`, `AgentfileToolName`, `AgentfileMuted`).

If you use render-markdown.nvim, keep it off chat files, since both plugins would draw
over the same lines. Add this to its `setup()`:

```lua
ignore = function(buf)
  return vim.b[buf].agentfile_chat == true or vim.api.nvim_buf_get_name(buf):match("%.agentfile$") ~= nil
end,
```

Model and server text can never start a block: a line such as `[me]` in a reply is
shown as `\[me]`.

### Task context

A `[context]` block holds requirements that must survive `[reset]`. Its last non-empty
content (up to 4000 characters) is added to the end of every request, is never part of
the history, and does not trigger a send on its own:

```markdown
[context]
goal: rename the config key to `timeout_ms`
requirements: keep the old key working for one release
files:
- lua/config.lua (+3 -1, #2)
```

After a successful `write_file` or `edit_file`, the plugin keeps one `- path (+added -removed, #id)`
line per file under `files:` in the last context block. Nothing in a context block is run as a tool call.

### Configuration header (optional)

Settings go in an optional header at the top of the file. Without a header the
built-in defaults apply. The header only needs the values you change:

```yaml
---
model: qwen3-coder:30b
auto_run_tools: false
agent:
  max_steps: 8
---
```

Precedence: built-in defaults, then `setup({ defaults = ... })`, then the file header.
A nested table merges key by key. A list (such as `skills`) in a later layer replaces the earlier one.

Built-in defaults:

```yaml
host: http://localhost:9931/v1
model: ggml-org/gemma-4-E2B-it-GGUF:Q8_0
context_window: 32768
max_tokens: 2048
auto_run_tools: false
agent:
  enabled: true
  max_steps: 4            # model calls per request
  max_format_errors: 3    # stop after N malformed replies (0 = no limit)
```

Other keys: `project_rules` (default true: the working directory's `AGENTS.md`, else `CLAUDE.md`, first 4000 characters, is added to the system prompt; `false` turns it off), `token` (API key, e.g. `env:OPENAI_API_KEY`), `skills` (list of allowed tools),
`temperature`, `top_p`, `max_tokens`, `retries`, `retry_delay_ms`, `include_usage`,
`thinking` (`enabled`, `concise`, `budget_tokens`, `keep_on_error`), and
`agent.wall_time_limit`, `agent.stream_idle_limit` (kill a model stream silent for N
seconds, default 90, 0 disables), `agent.command_timeout`.

Setup:

```lua
require("agentfile").setup({
  defaults = { host = "http://localhost:11434/v1", model = "qwen3-coder:30b" },
  ui = { winbar = false },   -- turn off the built-in winbar
  markers = { me = "USER:" }, -- optional, see below
})
```

### Custom system prompt

Without a `[system]` block, the built-in coding-agent prompt is sent. Any `[system]`
block with text replaces it. The tool list and working-directory info are still appended.

```markdown
[system]
You are a Go reviewer. Be brief.

[me]
```

## Tools

| Tool | Approval | Purpose |
|---|---|---|
| `read_file` | no | Read a file, optionally a line range |
| `search` | no | With `pattern`: search file contents (regex, `glob` filter). Without: list files matching `glob` |
| `edit_file` | yes | Replace a unique `target` with `replacement` |
| `write_file` | yes | Write a whole file |
| `run_command` | yes | Run a shell command; returns exit code, stderr and stdout |

Dangerous tools (`edit_file`, `write_file`, `run_command`) are limited to one per turn.
Multi-line content goes in a heredoc body:

```markdown
@write_file({"path": "src/main.go"}) <<'EOF'
package main
func main() { println("hi") }
EOF
```

File tools work through Neovim when the file is open: `read_file` and `edit_file`
read the buffer's content (unsaved changes are visible to the model), and
`write_file`/`edit_file` save through the buffer, so the open editor is never
left stale. Files without a loaded buffer go straight to disk.

Register your own tool from Lua:

```lua
require("agentfile").register_tool("git_status", {
  description = "Show git status",
  parameters = {},
  is_dangerous = false,
  run = function(args, cb)
    cb(true, vim.fn.system("git status --short"))
  end,
})
```

Hover a tool name with `K` to see its parameters.

## Approval, trust and retries

- **Approval**: with `auto_run_tools: false`, dangerous tools open a prompt showing the full command. Only an explicit Allow runs the tool. Deny and dismissing the prompt both reject it. For `edit_file` and `write_file`, a side-by-side diff (current file | proposed text) opens in a new tab while the prompt is up and closes after your choice. Edits inside the project can also be allowed until your next message; hidden paths, chat files and commands always ask.
- **Host check**: a header `host:` that differs from your `setup()` host asks before anything is sent. Choosing Yes trusts that host for the session.
- **auto_run_tools**: a file that sets `auto_run_tools: true` asks once per file for the session. A value set in `setup()` does not ask.
- **skills**: tools not in the `skills` list are refused by the model's calls.
- **Retries**: after a failed or cancelled request, the next save sends it again, once. Other stops (step limit, rejected tool, declined host) need a new edit.

## Development

Tests run in headless Neovim: `tests/test_*.lua` with `tests/minimal_init.lua` (needs nui.nvim).

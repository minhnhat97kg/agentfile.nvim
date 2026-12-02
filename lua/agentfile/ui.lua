-- lua/agentfile/ui.lua
local state = require("agentfile.state")
local Popup = require("nui.popup")

local M = {}

local info_cache = {}

local DEFAULT_CONFIG = {
  -- Set to false to keep your own winbar (e.g. from a winbar plugin).
  winbar = true,
}

local config = vim.tbl_deep_extend("force", {}, DEFAULT_CONFIG)

local WINBAR_EXPR = "%{%v:lua.require'agentfile.ui'.winbar()%}"

local STATUS = {
  idle = { text = "ready", icon = "●", hl = "AgentfileWinbarIdle" },
  parsing = { text = "thinking", icon = "◌", hl = "AgentfileWinbarBusy" },
  streaming = { text = "generating", icon = "◐", hl = "AgentfileWinbarBusy" },
  tools_running = { text = "running tool", icon = "⚙", hl = "AgentfileWinbarBusy" },
  awaiting_approval = { text = "approval needed", icon = "!", hl = "AgentfileWinbarApproval" },
}

local function define_highlights()
  local groups = {
    AgentfileWinbarFile = { link = "Title" },
    AgentfileWinbarIdle = { link = "Comment" },
    AgentfileWinbarBusy = { link = "DiagnosticInfo" },
    AgentfileWinbarApproval = { link = "DiagnosticWarn" },
    AgentfileWinbarDone = { link = "DiagnosticOk" },
    AgentfileWinbarError = { link = "DiagnosticError" },
    AgentfileWinbarMuted = { link = "Comment" },
    AgentfileContext = { link = "DiagnosticInfo" },
    AgentfileContextWarn = { link = "DiagnosticWarn" },
    AgentfileContextError = { link = "DiagnosticError" },
  }

  for name, spec in pairs(groups) do
    spec.default = true
    pcall(vim.api.nvim_set_hl, 0, name, spec)
  end
end

define_highlights()

--- Apply UI options from setup().
---@param opts? table|boolean
function M.setup(opts)
  if opts == false then
    config.winbar = false
  elseif type(opts) == "table" then
    config = vim.tbl_deep_extend("force", {}, DEFAULT_CONFIG, opts)
  end

  define_highlights()
  require("agentfile.render").define_highlights()
  M.refresh_winbars()
end

local function truncate_text(s, max)
  s = tostring(s or "")
  if max <= 0 then
    return ""
  end
  if vim.fn.strchars(s) <= max then
    return s
  end
  return vim.fn.strcharpart(s, 0, max - 1) .. "…"
end

local function format_tokens(n)
  n = tonumber(n) or 0
  if n >= 1000000 then
    return string.format("%.1fm", n / 1000000)
  end
  if n >= 1000 then
    return string.format("%.1fk", n / 1000)
  end
  return tostring(math.floor(n))
end

--- Read cheap, buffer-local UI data (model, context limit, step budget).
--- Cached by changedtick because it is called from an expression winbar.
---@param bufnr number
---@return table
local function buffer_info(bufnr)
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local cached = info_cache[bufnr]
  if cached and cached.tick == tick then
    return cached
  end

  local info = { tick = tick, model = nil, limit = nil, max_steps = nil }
  pcall(function()
    local cfg = require("agentfile.config").for_buffer(bufnr)
    info.model = cfg.model
    info.limit = tonumber(cfg.context_window)
    local agent = select(1, require("agentfile.agent_config").resolve(cfg))
    if agent then
      info.max_steps = agent.max_steps
    end
  end)

  info_cache[bufnr] = info
  return info
end

--- Structured pieces of the agent status, used by the winbar and by
--- external statuslines. Each part is { text = string, hl = highlight_group }.
---@param bufnr? number
---@return table[]
function M.status_parts(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end

  local buf_state = state.get(bufnr)
  local info = buffer_info(bufnr)

  local status = buf_state.status or "idle"
  local spec = STATUS[status] or { text = status, icon = "●", hl = "AgentfileWinbarIdle" }

  -- A finished turn keeps a meaningful status instead of immediately
  -- collapsing back to the less informative "ready".
  if status == "idle" then
    if buf_state.exit_status == "completed" then
      spec = { text = "done", icon = "✓", hl = "AgentfileWinbarDone" }
    elseif buf_state.exit_status == "cancelled" then
      spec = { text = "cancelled", icon = "⊘", hl = "AgentfileWinbarMuted" }
    elseif buf_state.exit_status == "format_error"
      or buf_state.exit_status == "limits_exceeded"
      or buf_state.exit_status == "time_exceeded" then
      spec = { text = "stopped", icon = "!", hl = "AgentfileWinbarError" }
    end
  end

  local parts = {
    { text = "agentfile", hl = "AgentfileWinbarFile" },
    { text = spec.icon .. " " .. spec.text, hl = spec.hl },
  }

  if (buf_state.agent_steps or 0) > 0 and info.max_steps then
    parts[#parts + 1] = {
      text = string.format("step %d/%d", buf_state.agent_steps, info.max_steps),
      hl = "AgentfileWinbarMuted",
    }
  end

  local used = tonumber(buf_state.context_used)
  local limit = tonumber(buf_state.context_limit) or info.limit
  if used and limit and limit > 0 then
    local pct = math.floor((used / limit) * 100 + 0.5)
    local hl = pct >= 90 and "AgentfileContextError"
      or pct >= 70 and "AgentfileContextWarn"
      or "AgentfileContext"
    parts[#parts + 1] = {
      text = string.format("%s/%s (%d%%)", format_tokens(used), format_tokens(limit), pct),
      hl = hl,
    }
  end

  if info.model and info.model ~= "" then
    parts[#parts + 1] = {
      text = truncate_text(info.model, 28),
      hl = "AgentfileWinbarMuted",
    }
  end

  return parts
end

--- Plain-text status, suitable for lualine/statusline integrations.
---@param bufnr? number
---@return string
function M.statusline(bufnr)
  local texts = {}
  for _, part in ipairs(M.status_parts(bufnr)) do
    texts[#texts + 1] = part.text
  end
  return table.concat(texts, " · ")
end

--- Winbar expression. Must never throw: it is evaluated on every redraw.
---@return string
function M.winbar()
  local ok, result = pcall(function()
    local parts = M.status_parts()
    local out = {}
    for _, part in ipairs(parts) do
      local text = tostring(part.text or ""):gsub("[\r\n]+", " "):gsub("%%", "%%%%")
      out[#out + 1] = string.format("%%#%s# %s %%*", part.hl, text)
    end
    return " " .. table.concat(out, "  ") .. " "
  end)
  return ok and result or ""
end

--- Attach the winbar to a window unless it already has a custom one.
---@param win? number
function M.apply_winbar(win)
  win = win or vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) then
    return
  end

  local ok, current = pcall(function()
    return vim.wo[win].winbar
  end)
  if not ok then
    return
  end

  if not config.winbar then
    -- Only clear our own expression; never clobber a user winbar.
    if current == WINBAR_EXPR then
      pcall(function()
        vim.wo[win].winbar = ""
      end)
    end
    return
  end

  if current == "" or current == WINBAR_EXPR then
    pcall(function()
      vim.wo[win].winbar = WINBAR_EXPR
    end)
  end
end

--- Re-apply the winbar after setup() changes (e.g. toggling winbar off).
function M.refresh_winbars()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local bufnr = vim.api.nvim_win_get_buf(win)
      if vim.b[bufnr].agentfile_chat then
        M.apply_winbar(win)
      end
    end
  end
end

--- Show floating hover doc for @tool_name under cursor
function M.hover_tool(bufnr)
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1

  -- Look for @tool_name pattern on current line
  local tool_name = nil
  for match in line:gmatch("@([a-zA-Z0-9_]+)") do
    local s, e = line:find("@" .. match, 1, true)
    if s and e and col >= s and col <= e + 1 then
      tool_name = match
      break
    end
  end

  if not tool_name then
    -- Fallback: check if line contains any tool call
    tool_name = line:match("@([a-zA-Z0-9_]+)")
  end

  if not tool_name then
    vim.notify("[agentfile] No tool under cursor (e.g. @read_file)", vim.log.levels.INFO)
    return
  end

  local tools = require("agentfile.tools")
  local spec = tools.get(tool_name)
  if not spec then
    vim.notify("[agentfile] Tool @" .. tool_name .. " not found in registry", vim.log.levels.WARN)
    return
  end

  local docs = {
    "# @" .. tool_name,
    "",
    spec.description or "No description provided.",
    "",
    "### Parameters:",
  }

  local params = {}
  for k, v in pairs(spec.parameters or {}) do
    params[#params + 1] = string.format("- `%s`: %s", k, tostring(v))
  end
  table.sort(params)
  vim.list_extend(docs, params)

  if spec.example then
    table.insert(docs, "")
    table.insert(docs, "### Example:")
    table.insert(docs, "```text")
    table.insert(docs, spec.example)
    table.insert(docs, "```")
  end

  if spec.is_dangerous then
    table.insert(docs, "")
    table.insert(docs, "> ⚠️ **Dangerous tool**: Requires user confirmation when auto_run_tools=false.")
  end

  vim.lsp.util.open_floating_preview(docs, "markdown", {
    border = "rounded",
    focus = false,
    wrap = true,
    max_width = 72,
    title = "@" .. tool_name,
    title_pos = "center",
  })
end

function M.setup_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()

  -- Buffer numbers are reused after deletion; drop cached data for a fresh
  -- buffer before reading its frontmatter.
  info_cache[bufnr] = nil

  -- Set buffer local keymaps
  local opts = { buffer = bufnr, silent = true, noremap = true }
  vim.keymap.set("n", "K", function() M.hover_tool(bufnr) end, vim.tbl_extend("force", opts, { desc = "Show tool hover doc" }))

  -- ]] and [[ jump to the next / previous block marker.
  local function jump(dir)
    local markers = require("agentfile.markers")
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local cur = vim.api.nvim_win_get_cursor(0)[1]
    for i = cur + dir, dir > 0 and #lines or 1, dir do
      if markers.kind_of(lines[i]) then
        return vim.api.nvim_win_set_cursor(0, { i, 0 })
      end
    end
  end
  vim.keymap.set("n", "]]", function() jump(1) end, vim.tbl_extend("force", opts, { desc = "Next chat block" }))
  vim.keymap.set("n", "[[", function() jump(-1) end, vim.tbl_extend("force", opts, { desc = "Previous chat block" }))

  -- Blocks, folds and window options (conceal, folds) live in agentfile.render.
  require("agentfile.render").attach(bufnr)
end

--- Toggle a side panel vertical split for the chat buffer.
--- Hiding the chat when it is the only window switches that window to an
--- empty buffer, since closing the last window is an error (E444). The chat
--- buffer stays loaded, so unsaved changes are kept.
---@param path? string
---@param width_ratio? number
function M.toggle_chat(path, width_ratio)
  path = path or require("agentfile").last_chat_path or "chat.agentfile"
  local target_full = vim.fn.fnamemodify(path, ":p")

  -- Check if a window is already displaying this chat buffer
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local b = vim.api.nvim_win_get_buf(win)
      if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) == target_full then
        if #vim.api.nvim_list_wins() > 1 then
          vim.api.nvim_win_close(win, true)
        else
          vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(true, false))
        end
        return
      end
    end
  end

  -- Not visible: open in a vertical split on the right
  local width = math.floor(vim.o.columns * (width_ratio or 0.38))
  if width < 30 then width = 30 end

  vim.cmd("botright " .. tostring(width) .. "vsplit")
  require("agentfile").open(path)
end

--- Stream long-running command output into a small nui popup that never takes
--- focus. The popup appears only after 250ms so quick commands do not flicker.
---@param title? string
---@return table # { append(text), close() }
function M.command_progress(title)
  title = tostring(title or "Agentfile command"):gsub("[\r\n]+", " "):sub(1, 60)

  local progress = {
    lines = {},
    popup = nil,
    timer = nil,
    closed = false,
    render_pending = false,
  }

  local function render()
    local popup = progress.popup
    if progress.closed or not popup or not popup.winid or not vim.api.nvim_win_is_valid(popup.winid) then
      return
    end
    pcall(vim.api.nvim_buf_set_lines, popup.bufnr, 0, -1, false, progress.lines)
    pcall(vim.api.nvim_win_set_cursor, popup.winid, { math.max(1, #progress.lines), 0 })
  end

  local function open()
    if progress.closed or progress.popup then
      return
    end

    local width = math.min(90, math.max(24, math.floor(vim.o.columns * 0.55)))
    width = math.max(10, math.min(width, vim.o.columns - 2))
    local height = math.min(12, math.max(4, math.floor(vim.o.lines * 0.25)))
    height = math.max(3, math.min(height, vim.o.lines - 2))

    local popup = Popup({
      enter = false,
      focusable = false,
      relative = "editor",
      position = { row = vim.o.lines - 2, col = vim.o.columns - 2 },
      size = { width = width, height = height },
      anchor = "SE",
      border = {
        style = "rounded",
        text = { top = " " .. title .. " ", top_align = "center" },
      },
      buf_options = { filetype = "log", buftype = "nofile", bufhidden = "wipe", swapfile = false },
      win_options = {
        wrap = false,
        number = false,
        relativenumber = false,
        signcolumn = "no",
        foldenable = false,
        winhighlight = "NormalFloat:NormalFloat",
      },
    })
    popup:mount()
    progress.popup = popup
    render()
  end

  function progress:append(text)
    if self.closed then
      return
    end
    text = tostring(text or ""):gsub("\r\n", "\n")
    for line in (text .. "\n"):gmatch("(.-)\n") do
      self.lines[#self.lines + 1] = line
    end
    while #self.lines > 200 do
      table.remove(self.lines, 1)
    end

    if not self.timer and not self.popup then
      self.timer = vim.defer_fn(function()
        self.timer = nil
        open()
      end, 250)
      return
    end
    if not self.popup then
      return
    end

    if not self.render_pending then
      self.render_pending = true
      vim.schedule(function()
        self.render_pending = false
        render()
      end)
    end
  end

  function progress:close()
    if self.closed then
      return
    end
    self.closed = true

    if self.timer then
      pcall(function()
        self.timer:stop()
        self.timer:close()
      end)
      self.timer = nil
    end
    if self.popup then
      pcall(function() self.popup:unmount() end)
      self.popup = nil
    end
  end

  return progress
end

--- Single-line text for the approval prompt. Newlines become " ⏎ " so a
--- multi-line command is shown in full.
local function prompt_text(s)
  return (tostring(s or ""):gsub("\r", ""):gsub("\n", " ⏎ "))
end

local function shorten_tail(s, max)
  s = tostring(s or "")
  if #s <= max then
    return s
  end
  return "..." .. s:sub(-(max - 3))
end

--- One-line summary of a tool call for the approval prompt.
---@param call table
---@return string
local function ask_summary(call)
  local name = call.name or "tool"
  local args = call.args or {}

  if name == "run_command" then
    local text = string.format("Run `%s`", prompt_text(args.command))
    local extra = {}
    if args.cwd ~= nil and args.cwd ~= "" then
      extra[#extra + 1] = "cwd: " .. prompt_text(args.cwd)
    end
    if type(args.env) == "table" and next(args.env) ~= nil then
      local keys = vim.tbl_keys(args.env)
      table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
      local env = {}
      for _, k in ipairs(keys) do
        env[#env + 1] = prompt_text(k) .. "=" .. prompt_text(args.env[k])
      end
      extra[#extra + 1] = "env: " .. table.concat(env, " ")
    end
    if args.stdin ~= nil and args.stdin ~= "" then
      extra[#extra + 1] = "stdin: " .. prompt_text(args.stdin)
    end
    if #extra > 0 then
      text = text .. " (" .. table.concat(extra, "; ") .. ")"
    end
    return text .. "?"
  elseif args.path ~= nil then
    -- Keep the file name visible even for long absolute paths.
    return string.format("Allow @%s on `%s`?", name, shorten_tail(args.path, 70))
  end
  return string.format("Allow @%s?", name)
end

--- Side-by-side diff (current file | proposed text) in a new tab for a
--- write_file/edit_file call. Returns a function that closes it again; a call
--- with nothing to compare returns a no-op.
---@param call table
---@return fun()
function M.open_diff(call)
  local old, new = require("agentfile.tools.fs").preview(call.name, call.args)
  if old == nil or new == nil or old == new then return function() end end
  local origin = vim.api.nvim_get_current_tabpage()
  local ft = vim.filetype.match({ filename = call.args.path }) or ""
  local ok = pcall(function()
    vim.cmd("tabnew")
    local function scratch(text, name)
      local buf = vim.api.nvim_get_current_buf()
      vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
      vim.bo[buf].filetype = ft
      pcall(vim.api.nvim_buf_set_name, buf, name)
      vim.bo[buf].modifiable = false
      vim.cmd("diffthis")
    end
    scratch(old, "agentfile://current/" .. call.args.path)
    vim.cmd("vertical rightbelow new")
    scratch(new, "agentfile://proposed/" .. call.args.path)
  end)
  local tab = vim.api.nvim_get_current_tabpage()
  return function()
    if ok and tab ~= origin and vim.api.nvim_tabpage_is_valid(tab) then
      pcall(function()
        vim.api.nvim_set_current_tabpage(tab)
        vim.cmd("tabclose")
      end)
    end
  end
end

--- Ask before a model tool call runs. Choices: "allow", "deny" (also dismissing
--- the prompt), or "reject" with an optional reason. Exactly one choice is
--- passed to on_choice; the caller owns the stale checks.
---@param call table
---@param on_choice fun(choice: string, reason?: string)
function M.confirm_tool(call, on_choice)
  local items = { "Deny", "Allow", "Reject with reason" }
  local close_diff = M.open_diff(call)
  vim.ui.select(items, { prompt = "Agentfile: " .. ask_summary(call) }, function(choice)
    close_diff()
    if choice == "Allow" then
      on_choice("allow")
    elseif choice == "Reject with reason" then
      vim.ui.input({ prompt = "Rejection reason (empty to reject): " }, function(reason)
        on_choice("reject", (reason and reason ~= "") and reason or nil)
      end)
    else
      on_choice("deny")
    end
  end)
end

return M

-- lua/agentfile/prompt.lua
-- What the user sees around a tool call: the approval prompt with its diff, and
-- the output popup of a running command.
local Popup = require("nui.popup")

local M = {}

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

local ALLOW_EDITS = "Allow all project edits until my next message"

--- Side-by-side diff (current file | proposed text) in a new tab for a
--- write_file/edit_file call. Returns a function that closes it again; a call
--- with nothing to compare returns a no-op.
---@param call table
---@return fun()
function M.open_diff(call)
  -- Model arguments can be anything; a bad call must still reach the prompt.
  local planned, old, new = pcall(require("agentfile.tools.fs").preview, call.name, call.args)
  if not planned or old == nil or new == nil or old == new then return function() end end
  local origin = vim.api.nvim_get_current_tabpage()
  local ft = vim.filetype.match({ filename = call.args.path }) or ""
  pcall(function()
    vim.cmd("tabnew")
    local function scratch(text, name, label)
      local buf = vim.api.nvim_get_current_buf()
      vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
      vim.bo[buf].filetype = ft
      pcall(vim.api.nvim_buf_set_name, buf, name)
      vim.bo[buf].modifiable = false
      vim.cmd("diffthis")
      vim.wo.winbar = " " .. label .. "  " .. vim.fn.fnamemodify(call.args.path, ":~:."):gsub("%%", "%%%%")
    end
    scratch(old, "agentfile://current/" .. call.args.path, "%#DiagnosticError#− current%*")
    vim.cmd("vertical rightbelow new")
    scratch(new, "agentfile://proposed/" .. call.args.path, "%#DiagnosticOk#+ proposed%*")
  end)
  local tab = vim.api.nvim_get_current_tabpage()
  return function()
    if tab ~= origin and vim.api.nvim_tabpage_is_valid(tab) then
      pcall(function()
        vim.api.nvim_set_current_tabpage(tab)
        vim.cmd("tabclose")
        if vim.api.nvim_tabpage_is_valid(origin) then vim.api.nvim_set_current_tabpage(origin) end
      end)
    end
  end
end

--- Ask before a model tool call runs. Choices: "allow", "deny" (also dismissing
--- the prompt), or "reject" with an optional reason. Exactly one choice is
--- passed to on_choice; the caller owns the stale checks.
---@param call table
---@param on_choice fun(choice: string, reason?: string)
---@param can_allow_edits? boolean # offer "allow_edits" for this call
function M.confirm_tool(call, on_choice, can_allow_edits)
  local items = { "Deny", "Allow", "Reject with reason" }
  if can_allow_edits then
    items[#items + 1] = ALLOW_EDITS
  end
  local close_diff = M.open_diff(call)
  vim.cmd("redraw") -- the built-in select prompt blocks before the diff is drawn
  vim.ui.select(items, { prompt = "Agentfile: " .. ask_summary(call) }, function(choice)
    close_diff()
    if choice == "Allow" then
      on_choice("allow")
    elseif choice == ALLOW_EDITS then
      on_choice("allow_edits")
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

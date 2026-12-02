-- lua/agentfile/ui.lua
-- Chat status (winbar, statusline) and the side panel.
local state = require("agentfile.state")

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

  if buf_state.allow_edits and status ~= "idle" then
    spec = { text = spec.text .. " (edits allowed)", icon = spec.icon, hl = spec.hl }
  end

  local parts = {
    { id = "name", text = "agentfile", hl = "AgentfileWinbarFile" },
    { id = "status", text = spec.icon .. " " .. spec.text, hl = spec.hl },
  }

  if (buf_state.agent_steps or 0) > 0 and info.max_steps then
    parts[#parts + 1] = {
      id = "step",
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
      id = "context",
      pct = pct,
      text = string.format("%s/%s (%d%%)", format_tokens(used), format_tokens(limit), pct),
      hl = hl,
    }
  end

  if info.model and info.model ~= "" then
    parts[#parts + 1] = {
      id = "model",
      -- The last path part names the model: ggml-org/gemma-4 -> gemma-4.
      text = truncate_text(info.model:match("([^/]+)$") or info.model, 28),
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
    local width = vim.api.nvim_win_get_width(0)
    local by_id = {}
    for _, part in ipairs(M.status_parts()) do by_id[part.id] = part end

    -- Keep what fits, most important first; status on the left, the rest right.
    local ctx = by_id.context
    if ctx then
      local full = math.min(6, math.max(0, math.floor(ctx.pct / 100 * 6 + 0.5)))
      ctx.text = string.rep("▰", full) .. string.rep("▱", 6 - full) .. " " .. ctx.text
    end
    local left, right, used, keep = {}, {}, 2, {}
    for _, id in ipairs({ "status", "context", "step", "model", "name" }) do
      local part = by_id[id]
      local w = part and vim.fn.strdisplaywidth(part.text) + 2
      if part and (id == "status" or used + w <= width) then
        used = used + w
        keep[id] = true
      end
    end
    local function chunk(part)
      local text = tostring(part.text or ""):gsub("[\r\n]+", " "):gsub("%%", "%%%%")
      return string.format("%%#%s# %s %%*", part.hl, text)
    end
    for _, id in ipairs({ "name", "status", "step" }) do
      if keep[id] then left[#left + 1] = chunk(by_id[id]) end
    end
    for _, id in ipairs({ "context", "model" }) do
      if keep[id] then right[#right + 1] = chunk(by_id[id]) end
    end
    return table.concat(left) .. "%=" .. table.concat(right)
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

--- Whether a window showing this buffer has our winbar.
---@param bufnr number
---@return boolean
function M.has_winbar(bufnr)
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.wo[win].winbar == WINBAR_EXPR then return true end
  end
  return false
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

function M.setup_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  -- Buffer numbers are reused after deletion; drop cached data for a fresh
  -- buffer before reading its frontmatter.
  info_cache[bufnr] = nil
  require("agentfile.chat_keys").attach(bufnr)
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

return M

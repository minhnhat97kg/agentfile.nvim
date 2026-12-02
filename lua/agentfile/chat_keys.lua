-- lua/agentfile/chat_keys.lua
-- Keys of a chat buffer and their floating help.
local markers = require("agentfile.markers")
local render = require("agentfile.render")
local state = require("agentfile.state")
local tools = require("agentfile.tools")

local M = {}

local KEYS = {
  { "<CR>", "send the message you are in, or fold a block" },
  { "<C-s>", "send (insert mode)" },
  { "<C-c>", "stop the running request" },
  { "<Tab>", "fold or unfold a block" },
  { "]]  [[", "next / previous block" },
  { "@", "attach a project file" },
  { "K", "help for the tool under the cursor" },
  { "/compact", "replace the chat with a summary" },
  { ":AgentfileUndo", "undo the agent's file changes" },
  { ":AgentfileHistory", "open another chat" },
}

--- Floating list of the chat keys.
local function show_keys()
  local lines = {}
  for _, k in ipairs(KEYS) do
    lines[#lines + 1] = string.format(" %-18s %s ", k[1], k[2])
  end
  vim.lsp.util.open_floating_preview(lines, "", {
    relative = "editor", border = "rounded", title = " Agentfile keys ", title_pos = "center", wrap = false,
  })
end

--- Save the chat, which sends the last message.
local function save_chat(bufnr)
  if vim.api.nvim_buf_get_name(bufnr) == "" then return end
  local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function() vim.cmd("silent write") end)
  if not ok then vim.notify("[agentfile] " .. tostring(err), vim.log.levels.ERROR) end
end

--- Whether the cursor is inside the chat's last block and it is a message.
local function in_last_message(bufnr)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i = #lines, 1, -1 do
    local kind = markers.kind_of(lines[i])
    if kind then return kind == "me" and row >= i end
  end
  return false
end

--- Show floating hover doc for @tool_name under cursor
local function hover_tool()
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

---@param bufnr number
function M.attach(bufnr)
  local function map(mode, lhs, rhs, desc)
    vim.keymap.set(mode, lhs, rhs, { buffer = bufnr, silent = true, desc = desc })
  end

  -- ]] and [[ jump to the next / previous block marker.
  local function jump(dir)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local cur = vim.api.nvim_win_get_cursor(0)[1]
    for i = cur + dir, dir > 0 and #lines or 1, dir do
      if markers.kind_of(lines[i]) then
        return vim.api.nvim_win_set_cursor(0, { i, 0 })
      end
    end
  end
  map("n", "]]", function() jump(1) end, "Next chat block")
  map("n", "[[", function() jump(-1) end, "Previous chat block")
  map("n", "K", hover_tool, "Show tool help")
  map("n", "<CR>", function()
    if render.toggle_fold(bufnr) then return end
    if in_last_message(bufnr) then
      save_chat(bufnr)
    else
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "n", false)
    end
  end, "Send the message, or toggle a block fold")
  map("i", "<C-s>", function()
    vim.cmd("stopinsert")
    vim.schedule(function() save_chat(bufnr) end)
  end, "Send the message")
  map("n", "<C-c>", function()
    if state.get(bufnr).status ~= "idle" then require("agentfile").cancel(bufnr) end
  end, "Stop the running request")
  map("n", "g?", show_keys, "Show the chat keys")
end

return M

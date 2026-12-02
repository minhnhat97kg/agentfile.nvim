-- lua/agentfile/context_block.lua
-- [context] blocks: task notes the user writes by hand (the plugin never creates
-- one). The last non-empty block is appended to the payload, and a "files:"
-- list in the last block records the chat's successful file writes.
local parser = require("agentfile.parser")
local truncate = require("agentfile.tools.truncate")

local M = {}

M.MAX_CHARS = 4000
M.HEADING = "TASK CONTEXT (requirements the user set for this task):"

local FILES_LINE = "files:"

--- Text of the last non-empty context block, capped; nil when there is none.
---@param blocks table[]
---@return string|nil
function M.task_text(blocks)
  for i = #blocks, 1, -1 do
    local block = blocks[i]
    if block.role == "context" and block.content and block.content ~= "" then
      return (truncate.text(block.content, { max_chars = M.MAX_CHARS }))
    end
  end
  return nil
end

--- Remember a file before a write or edit runs. nil when the path is unusable.
---@param path any # the tool's path argument, relative to Neovim's cwd
---@return table|nil # { path, rel, before }
function M.snapshot(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  local before = ""
  local file = io.open(abs, "r")
  local existed = (vim.uv or vim.loop).fs_stat(abs) ~= nil
  if file then
    before = file:read("*all") or ""
    file:close()
  end
  return { path = abs, rel = vim.fn.fnamemodify(abs, ":."), before = before, existed = existed,
    text = require("agentfile.tools.fs").read_content(abs) or before }
end

--- Added and removed line counts between the snapshot and the file on disk.
---@param snap table
---@return number|nil added, number|nil removed
function M.finish_change(snap)
  local file = io.open(snap.path, "r")
  if not file then
    return nil, nil
  end
  local after = file:read("*all") or ""
  file:close()
  local added, removed = 0, 0
  for _, hunk in ipairs(vim.diff(snap.before, after, { result_type = "indices" })) do
    removed = removed + hunk[2]
    added = added + hunk[4]
  end
  return added, removed
end

--- Upsert "- <path> (+A -B, #id)" under "files:" in the last context block.
--- The save hook is suppressed for the edit. Returns false when the chat has
--- no context block.
---@param bufnr number
---@param rel string # path relative to cwd
---@param added number
---@param removed number
---@param tool_id? number
---@return boolean
function M.record_file_change(bufnr, rel, added, removed, tool_id)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local _, end_fm = parser.parse_frontmatter(lines)
  local target = nil
  for _, block in ipairs(parser.parse_blocks(lines, end_fm + 1)) do
    if block.role == "context" then
      target = block
    end
  end
  if not target then
    return false
  end

  rel = tostring(rel):gsub("[\r\n]+", " ")
  local entry = string.format("- %s (+%d -%d, #%s)", rel, added, removed, tostring(tool_id or 0))
  local prefix = "- " .. rel .. " (+"

  -- Body lines of the block: start_line is its header.
  local files_at, entry_at, last_text = nil, nil, target.start_line
  for i = target.start_line + 1, target.end_line do
    local line = lines[i]
    if line:match("%S") then
      last_text = i
    end
    if not files_at and line:match("^files:%s*$") then
      files_at = i
    end
    if not entry_at and line:sub(1, #prefix) == prefix and line:match("%(%+%d+ %-%d+, #%d+%)%s*$") then
      entry_at = i
    end
  end

  -- Replace: lines [first, last) are swapped for `replacement` (1-based, inclusive).
  local first, last, replacement
  if entry_at then
    first, last, replacement = entry_at, entry_at, { entry }
  elseif files_at then
    local after = files_at
    for i = files_at + 1, target.end_line do
      if lines[i]:match("^%- ") then after = i else break end
    end
    first, last, replacement = after + 1, after, { entry }
  else
    first, last, replacement = last_text + 1, last_text, { FILES_LINE, entry }
  end

  local state = require("agentfile.state").get(bufnr)
  local was_suppressed = state.suppress_save_hook
  state.suppress_save_hook = true
  local ok = pcall(vim.api.nvim_buf_set_lines, bufnr, first - 1, last, false, replacement)
  state.suppress_save_hook = was_suppressed
  return ok
end

return M

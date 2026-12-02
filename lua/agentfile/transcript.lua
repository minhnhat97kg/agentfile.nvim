-- lua/agentfile/transcript.lua
-- Writes to the chat buffer: appended blocks, the streaming writer and error blocks.
local parser = require("agentfile.parser")
local state = require("agentfile.state")
local markers = require("agentfile.markers")
local tool_result = require("agentfile.tool_result")
local budget = require("agentfile.budget")
local M = {}

--- Append text lines to the chat buffer, creating a [me] block when needed.
---@param chat_buf number
---@param text_lines string[]
local function append_chat_lines(chat_buf, text_lines)
  local chat_lines = vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false)
  local _, end_fm = parser.parse_frontmatter(chat_lines)
  local blocks = parser.without_context(parser.parse_blocks(chat_lines, end_fm + 1))

  local to_add = {}
  if #chat_lines > 0 and chat_lines[#chat_lines] ~= "" then
    table.insert(to_add, "")
  end
  local last = blocks[#blocks]
  if not last or last.role ~= "user" then
    table.insert(to_add, markers.format("me"))
    table.insert(to_add, "")
  end

  vim.list_extend(to_add, text_lines)
  table.insert(to_add, "")

  vim.api.nvim_buf_set_lines(chat_buf, -1, -1, false, to_add)

  local new_count = vim.api.nvim_buf_line_count(chat_buf)
  pcall(vim.api.nvim_win_set_cursor, 0, { new_count, 0 })

  budget.update_context_marker(chat_buf)
end

--- Scroll all windows displaying bufnr to the bottom
local function scroll_to_bottom(bufnr)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
      local line_count = vim.api.nvim_buf_line_count(bufnr)
      local last_line = vim.api.nvim_buf_get_lines(bufnr, line_count - 1, line_count, false)[1] or ""
      pcall(vim.api.nvim_win_set_cursor, win, { line_count, #last_line })
    end
  end
end

--- Windows whose cursor is at the end of the buffer. Only these follow new
--- text, so reading further up is not interrupted. Call before the edit.
local function followers(bufnr)
  local out, count = {}, vim.api.nvim_buf_line_count(bufnr)
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.api.nvim_win_get_cursor(win)[1] >= count - 1 then out[#out + 1] = win end
  end
  return out
end

local function follow(bufnr, wins)
  local count = vim.api.nvim_buf_line_count(bufnr)
  local last = vim.api.nvim_buf_get_lines(bufnr, count - 1, count, false)[1] or ""
  for _, win in ipairs(wins) do
    pcall(vim.api.nvim_win_set_cursor, win, { count, #last })
  end
end

--- Append text to buffer with 30ms flush buffer support
local function create_buffer_writer(bufnr)
  local queue = ""
  local timer = vim.uv.new_timer()

  local function flush()
    if #queue == 0 or not vim.api.nvim_buf_is_valid(bufnr) then return end
    local text = queue
    queue = ""

    local lines = vim.split(text, "\n")
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    local last_line = vim.api.nvim_buf_get_lines(bufnr, line_count - 1, line_count, false)[1] or ""

    -- Model text: escape every line once it is complete. The first line is
    -- checked joined with the buffer's partial last line, so a marker split
    -- across two chunks is caught too.
    lines[1] = markers.escape_line(last_line .. lines[1])
    for i = 2, #lines do
      lines[i] = markers.escape_line(lines[i])
    end
    local wins = followers(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, line_count - 1, line_count, false, lines)
    follow(bufnr, wins)
  end

  timer:start(30, 30, vim.schedule_wrap(flush))

  return {
    write = function(chunk)
      queue = queue .. chunk
    end,
    close = function()
      flush()
      timer:stop()
      timer:close()
    end
  }
end

--- Append a new block header to buffer (e.g. [think], [agent], [me])
local function append_block_header(bufnr, header)
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, line_count - 1, line_count, false)
  local last_line = lines[1] or ""

  local to_add = {}
  if last_line ~= "" then
    table.insert(to_add, "")
  end

  table.insert(to_add, header)
  table.insert(to_add, "")

  local wins = followers(bufnr)
  vim.api.nvim_buf_set_lines(bufnr, line_count, line_count, false, to_add)
  follow(bufnr, wins)
end

--- Append a block header followed by text content.
local function append_text_block(bufnr, header, text)
  local wins = followers(bufnr)
  append_block_header(bufnr, header)
  if text and text ~= "" then
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, line_count - 1, line_count, false, vim.split(text, "\n"))
  end
  follow(bufnr, wins)
end

--- Append the [result] block of a finished tool call.
local function append_result(bufnr, id, ok, result)
  local buf_state = state.get(bufnr)
  buf_state.suppress_save_hook = true
  append_text_block(bufnr, markers.format("result", { id = id, status = ok and "ok" or "error" }),
    table.concat(tool_result.lines(result), "\n"))
  buf_state.suppress_save_hook = false
end

--- Ensure the buffer ends with an empty [me] block so the user can retry.
local function ensure_me_block(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local _, end_fm = parser.parse_frontmatter(lines)
  local blocks = parser.without_context(parser.parse_blocks(lines, end_fm + 1))
  local last = blocks[#blocks]
  if last and last.role == "user" and last.content == "" then
    return
  end
  append_block_header(bufnr, markers.format("me"))
end

--- Model or server text as literal lines: no line may start a block.
---@param text string
---@return string
local function literal_text(text)
  local out = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    out[#out + 1] = markers.escape_line(line)
  end
  return table.concat(out, "\n")
end

--- Show a request/connection error directly in the buffer using the error marker.
---@param bufnr number
---@param err string|table
function M.show_error(bufnr, err)
  local message = tostring(err or "Unknown error")
  local buf_state = state.get(bufnr)

  -- A cancelled request is not an error the user needs to see.
  if buf_state.cancelled then
    return
  end

  if not vim.api.nvim_buf_is_valid(bufnr) then
    vim.notify("[agentfile] " .. message, vim.log.levels.ERROR)
    return
  end

  local was_suppressed = buf_state.suppress_save_hook
  buf_state.suppress_save_hook = true
  append_text_block(bufnr, markers.format("error"), literal_text(message))
  ensure_me_block(bufnr)
  buf_state.suppress_save_hook = was_suppressed

  budget.update_context_marker(bufnr)

  vim.notify("[agentfile] " .. message, vim.log.levels.ERROR)
end

--- Find a result block by id (and optionally status).
---@param lines string[]
---@param id number
---@param status? string
---@return table|nil
local function find_result_block(lines, id, status)
  local _, end_fm = parser.parse_frontmatter(lines)
  local blocks = parser.parse_blocks(lines, end_fm + 1)
  for _, block in ipairs(blocks) do
    if block.role == "result" and block.id == id then
      if not status or block.status == status then
        return block
      end
    end
  end
  return nil
end

M.append_result = append_result
M.literal_text = literal_text
M.append_chat_lines = append_chat_lines
M.scroll_to_bottom = scroll_to_bottom
M.create_buffer_writer = create_buffer_writer
M.append_block_header = append_block_header
M.append_text_block = append_text_block
M.ensure_me_block = ensure_me_block
M.find_result_block = find_result_block

return M

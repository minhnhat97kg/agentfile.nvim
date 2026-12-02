-- lua/agentfile/do.lua
-- :AgentfileDo: sends the selected lines to the chat as one [me] block and leaves
-- them in the file as a highlighted placeholder. The chat runs its normal agent
-- loop (history, tools, approval, trust gate). When that turn ends with a plain
-- final answer, the answer replaces the placeholder lines. Nothing is applied on
-- error, cancel, a cut-off answer or a turn that ends without an answer. The file
-- is never saved.
local tool_result = require("agentfile.tool_result")
local markers = require("agentfile.markers")
local transcript = require("agentfile.transcript")
local chat = require("agentfile.chat")
local state = require("agentfile.state")

local M = {}

local ns = vim.api.nvim_create_namespace("agentfile_do")
local MAX_LINES = 200
local PENDING_HL = "AgentfileDoPending"
local FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local CHAT_FILETYPES = {
  agentfile = true, ["agentfile.md"] = true, ["agentfile.markdown"] = true, ["markdown.agentfile"] = true,
}
local INSTRUCTION = "For this request only: reply with just the new text for these lines (no explanation, "
  .. "no code fence, no line numbers). You may read files with tools first. "
  .. "Later messages are normal chat; answer them in plain text."

vim.api.nvim_set_hl(0, PENDING_HL, { default = true, link = "DiffChange" })

local notify = require("agentfile.oneshot").notify

-- chat buffer -> pending record. One Do per chat at a time.
local pending = {}

local function is_chat(buf)
  return vim.api.nvim_buf_get_name(buf):match("%.agentfile$") ~= nil
    or CHAT_FILETYPES[vim.bo[buf].filetype] == true
end

--- Why a buffer cannot be edited this way, or nil when it can.
---@param buf number
---@return string|nil
local function refusal(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return "the buffer is not valid" end
  if is_chat(buf) then return "does not work in a chat buffer; use the chat to send requests" end
  if vim.bo[buf].buftype ~= "" then return "only works in regular file buffers" end
  if vim.api.nvim_buf_get_name(buf) == "" then return "needs a buffer with a file name" end
  if not vim.bo[buf].modifiable then return "needs a modifiable buffer" end
  return nil
end

---@param buf number # source buffer
---@return table|nil
local function pending_for_source(buf)
  for _, rec in pairs(pending) do
    if rec.src_buf == buf then return rec end
  end
  return nil
end

--- The loaded chat buffer for a chat path, or nil when it is not loaded.
--- Both names are resolved: a buffer's name holds the real path (macOS /var is
--- /private/var).
---@param path string
---@return number|nil
local function loaded_chat(path)
  local full = vim.fn.resolve(vim.fn.fnamemodify(path, ":p"))
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.fn.resolve(vim.api.nvim_buf_get_name(b)) == full then return b end
  end
  return nil
end

--- Why a range cannot be sent now, or nil when it can.
---@param buf number
---@param line1 number
---@param line2 number
---@return string|nil
local function block_reason(buf, line1, line2)
  local why = refusal(buf)
  if why then return ":AgentfileDo " .. why end
  if pending_for_source(buf) then
    return "A :AgentfileDo request is already running in this buffer. :AgentfileStop cancels it."
  end
  if line1 < 1 or line2 < line1 or line2 > vim.api.nvim_buf_line_count(buf) then
    return "Invalid line range."
  end
  if line2 - line1 + 1 > MAX_LINES then
    return string.format(":AgentfileDo sends at most %d lines; this range has %d. Select fewer.",
      MAX_LINES, line2 - line1 + 1)
  end
  local known = loaded_chat(require("agentfile").last_chat_path or "chat.agentfile")
  if known and pending[known] then
    return "Another :AgentfileDo is already waiting for this chat. :AgentfileStop cancels it."
  end
  if known then
    local status = state.get(known).status
    if status ~= "idle" then
      return "The chat is busy (" .. status .. "); wait for it to finish, then try again."
    end
  end
  return nil
end

local function stop_timer(rec)
  local timer = rec.timer
  rec.timer = nil
  if timer then
    pcall(function()
      timer:stop()
      if not timer:is_closing() then timer:close() end
    end)
  end
end

--- Every outcome ends here: stop the spinner, drop the marks and the wipe
--- autocmds, and free the chat's slot.
---@param rec table
local function finish(rec)
  if rec.done then return end
  rec.done = true
  stop_timer(rec)
  if rec.autocmd then pcall(vim.api.nvim_del_autocmd, rec.autocmd) end
  if rec.chat_autocmd then pcall(vim.api.nvim_del_autocmd, rec.chat_autocmd) end
  if vim.api.nvim_buf_is_valid(rec.src_buf) then
    pcall(vim.api.nvim_buf_clear_namespace, rec.src_buf, ns, 0, -1)
  end
  if pending[rec.chat_buf] == rec then pending[rec.chat_buf] = nil end
end

--- Advance the spinner frame on the selection's first line.
local function tick(rec)
  if rec.done or not vim.api.nvim_buf_is_valid(rec.src_buf) then return end
  local pos = vim.api.nvim_buf_get_extmark_by_id(rec.src_buf, ns, rec.mark_start, {})
  if #pos == 0 then return end
  rec.frame = rec.frame % #FRAMES + 1
  pcall(vim.api.nvim_buf_set_extmark, rec.src_buf, ns, pos[1], 0, {
    id = rec.spinner_id,
    virt_text = { { FRAMES[rec.frame] .. " Agentfile working", "Comment" } },
    virt_text_pos = "eol",
  })
end

--- Replace the anchored lines with one set_lines call, only if they still hold
--- exactly the lines that were sent.
---@param rec table
---@param new_lines string[]
---@return boolean ok, string|nil reason
local function apply(rec, new_lines)
  local buf = rec.src_buf
  if not vim.api.nvim_buf_is_valid(buf) then return false, "the buffer was closed" end
  if not vim.bo[buf].modifiable then return false, "the buffer is no longer modifiable" end
  local s = vim.api.nvim_buf_get_extmark_by_id(buf, ns, rec.mark_start, {})
  local e = vim.api.nvim_buf_get_extmark_by_id(buf, ns, rec.mark_end, {})
  if #s == 0 or #e == 0 then return false, "the selected lines were removed" end
  local first, last = s[1], e[1]
  if last < first or last >= vim.api.nvim_buf_line_count(buf) then return false, "the selected lines moved" end
  local ok_now, now = pcall(vim.api.nvim_buf_get_lines, buf, first, last + 1, false)
  if not ok_now or not vim.deep_equal(now, rec.original) then return false, "the selected lines changed" end
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, first, last + 1, false, new_lines)
  if not ok then return false, tostring(err) end
  return true
end

--- Drop blank lines at both ends, in place.
local function trim_blank(lines)
  while #lines > 0 and vim.trim(lines[#lines]) == "" do table.remove(lines) end
  while #lines > 0 and vim.trim(lines[1]) == "" do table.remove(lines, 1) end
  return lines
end

--- Answer text as replacement lines: one surrounding code fence is removed when
--- the whole answer is wrapped in one. Indentation is kept.
---@param text string
---@return string[]
local function clean_answer(text)
  local lines = trim_blank(vim.split(text, "\n", { plain = true }))
  if #lines >= 2 then
    local open = lines[1]:match("^%s*(`+)[^`]*$")
    local close = lines[#lines]:match("^%s*(`+)%s*$")
    if open and close and #open >= 3 and #close >= #open then
      table.remove(lines)
      table.remove(lines, 1)
      trim_blank(lines)
    end
  end
  return lines
end

--- The [me] block sent to the chat: the task, where the lines are, the lines in
--- the literal context envelope (as :AgentfileAdd sends a selection), and the
--- instruction for the reply.
---@param src_buf number
---@param line1 number
---@param line2 number
---@param task string
---@param selected string[]
---@return string[]
local function chat_block(src_buf, line1, line2, task, selected)
  local display = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(src_buf), ":.")
  local lang = (vim.bo[src_buf].filetype:match("^[^%.]+") or "text")
  local out = {
    markers.escape_line(task),
    string.format("File: `%s` (lines %d-%d)", display, line1, line2),
    "",
  }
  vim.list_extend(out, tool_result.context_lines(selected, lang))
  out[#out + 1] = ""
  out[#out + 1] = INSTRUCTION
  return out
end

--- Mark the selection (anchors for the later replace), highlight it, and show
--- the spinner on its first line.
---@param rec table
local function start_placeholder(rec, line1, line2)
  local buf = rec.src_buf
  rec.mark_start = vim.api.nvim_buf_set_extmark(buf, ns, line1 - 1, 0, { right_gravity = false })
  rec.mark_end = vim.api.nvim_buf_set_extmark(buf, ns, line2 - 1, 0, {})
  local last = vim.api.nvim_buf_get_lines(buf, line2 - 1, line2, false)[1] or ""
  vim.api.nvim_buf_set_extmark(buf, ns, line1 - 1, 0, {
    end_row = line2 - 1,
    end_col = #last,
    hl_group = PENDING_HL,
    hl_eol = true,
  })
  rec.spinner_id = vim.api.nvim_buf_set_extmark(buf, ns, line1 - 1, 0, {
    virt_text = { { FRAMES[1] .. " Agentfile working", "Comment" } },
    virt_text_pos = "eol",
  })
end

--- Send the range to the chat as a turn, and keep it as a placeholder until the
--- chat's final answer arrives.
---@param buf number
---@param line1 number
---@param line2 number
---@param task string
function M.start(buf, line1, line2, task)
  local why = block_reason(buf, line1, line2)
  if why then
    notify(why, vim.log.levels.WARN)
    return
  end

  local selected = vim.api.nvim_buf_get_lines(buf, line1 - 1, line2, false)
  local chat_buf = chat.open(require("agentfile").last_chat_path or "chat.agentfile")
  transcript.append_chat_lines(chat_buf, chat_block(buf, line1, line2, task, selected))

  local rec = { src_buf = buf, chat_buf = chat_buf, original = selected, frame = 0, done = false }
  start_placeholder(rec, line1, line2)
  rec.autocmd = vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function() M.abort(chat_buf, "the file buffer was closed") end,
  })
  rec.chat_autocmd = vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = chat_buf,
    once = true,
    callback = function() M.abort(chat_buf, "the chat buffer was closed") end,
  })
  rec.timer = (vim.uv or vim.loop).new_timer()
  rec.timer:start(100, 100, vim.schedule_wrap(function() tick(rec) end))

  pending[chat_buf] = rec
  notify(string.format("sent lines %d-%d to the chat; its final answer replaces them.", line1, line2))
  require("agentfile").send(chat_buf)
  -- The chat did not start a request (trust gate declined, or it refused the turn).
  if pending[chat_buf] == rec and state.get(chat_buf).status == "idle" then
    M.abort(chat_buf, "the chat did not start a request")
  end
end

--- User command entry: :[range]AgentfileDo [task]. Without a range, the current line.
---@param args table # nvim user command args (line1, line2, args)
function M.command(args)
  local buf = vim.api.nvim_get_current_buf()
  local line1, line2 = math.min(args.line1, args.line2), math.max(args.line1, args.line2)
  local why = block_reason(buf, line1, line2)
  if why then
    notify(why, vim.log.levels.WARN)
    return
  end
  local function go(text)
    text = vim.trim(text or "")
    if text == "" then return end
    M.start(buf, line1, line2, text)
  end
  local task = vim.trim(args.args or "")
  if task ~= "" then
    go(task)
  else
    vim.ui.input({ prompt = "Agentfile task: " }, go)
  end
end

--- Called by the chat (send.lua) when a turn ends with a plain final answer and
--- no tool calls. A cheap no-op when no Do waits on this chat.
---@param chat_buf number
---@param text string # the answer's full text
---@param info table|nil # { finish_reason = ... }
function M.resolve(chat_buf, text, info)
  local rec = pending[chat_buf]
  if not rec then return end
  if info and info.finish_reason == "length" then
    notify("the answer was cut off (max_tokens); nothing was applied.", vim.log.levels.WARN)
    return finish(rec)
  end
  local lines = clean_answer(text or "")
  if #lines == 0 then
    notify("the answer was empty; nothing was applied.", vim.log.levels.WARN)
    return finish(rec)
  end
  local ok, why = apply(rec, lines)
  if ok then
    notify(string.format("replaced %d line(s) with %d (u undoes it). The file is not saved.", #rec.original, #lines))
  else
    vim.fn.setreg('"', lines, "l")
    notify("answer not applied (" .. why .. "). It is in the unnamed register; paste it with p.", vim.log.levels.WARN)
  end
  finish(rec)
end

--- Called by the chat (send.lua) when a turn ends without a plain final answer
--- (error, cancel, limits, invalid responses given up). Nothing is applied.
--- A cheap no-op when no Do waits on this chat.
---@param chat_buf number
---@param reason string
function M.abort(chat_buf, reason)
  local rec = pending[chat_buf]
  if not rec then return end
  finish(rec)
  notify(string.format("Do request ended without an answer (%s). Nothing was applied.", reason),
    vim.log.levels.WARN)
end

--- :AgentfileStop in the source buffer: abort its pending Do and cancel the chat's
--- running turn. The abort notice is printed once; the chat cancel finds nothing
--- left to report. Returns false when no Do is pending for buf.
---@param buf number
---@return boolean cancelled
function M.cancel(buf)
  local rec = pending_for_source(buf)
  if not rec then return false end
  local chat_buf = rec.chat_buf
  M.abort(chat_buf, "cancelled")
  if vim.api.nvim_buf_is_valid(chat_buf) then
    require("agentfile").cancel(chat_buf)
  end
  return true
end

---@param buf number # source buffer
---@return boolean
function M.is_running(buf)
  return pending_for_source(buf) ~= nil
end

return M

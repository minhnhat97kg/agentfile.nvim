-- lua/agentfile/do.lua
-- :Agentfile do sends the selected lines to the chat as one [me] block and leaves
-- them in the file as a highlighted placeholder. The chat runs its normal agent
-- loop (history, tools, approval, trust gate). When that turn ends with a reply
-- that is one code block, its lines replace the placeholder; any other reply
-- leaves them. Nothing is applied on error, cancel, a cut-off answer or a turn
-- that ends without an answer. The file is never saved.
-- :Agentfile ask sends a question to the chat, with the selection as context when
-- ranged. Its turn is answer-only: approval.lua refuses write and run tools in it.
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
local INSTRUCTION = "For this request only: reply with only one code block holding the new text of these lines "
  .. "(no text outside it, no line numbers). You may read files with tools first; do not call tools that edit "
  .. "or run. If the request does not ask for a change, answer in plain text instead. Later messages are normal chat."
local ASK_INSTRUCTION = "For this request only: answer in plain text; do not change files or run commands."

vim.api.nvim_set_hl(0, PENDING_HL, { default = true, link = "DiffChange" })

local notify = require("agentfile.oneshot").notify

-- chat buffer -> pending record. One Do per chat at a time.
local pending = {}

local function is_chat(buf)
  return vim.api.nvim_buf_get_name(buf):match("%.agentfile$") ~= nil
    or CHAT_FILETYPES[vim.bo[buf].filetype] == true
end

--- Why a buffer cannot be the source of a request, or nil. `edits` is true for
--- do, which replaces lines and so needs a modifiable buffer; ask only reads.
---@param buf number
---@param edits boolean
---@return string|nil
local function refusal(buf, edits)
  if not vim.api.nvim_buf_is_valid(buf) then return "the buffer is not valid" end
  if is_chat(buf) then return "does not work in a chat buffer; use the chat to send requests" end
  if vim.bo[buf].buftype ~= "" then return "only works in regular file buffers" end
  if vim.api.nvim_buf_get_name(buf) == "" then return "needs a buffer with a file name" end
  if edits and not vim.bo[buf].modifiable then return "needs a modifiable buffer" end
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

--- Why the chat cannot take a new request now, or nil.
---@return string|nil
local function chat_reason()
  local known = require("agentfile.buffers").find(require("agentfile").last_chat_path or "chat.agentfile")
  if known and pending[known] then
    return "Another :Agentfile do is already waiting for this chat. :Agentfile stop cancels it."
  end
  if known then
    local status = state.get(known).status
    if status ~= "idle" then
      return "The chat is busy (" .. status .. "); wait for it to finish, then try again."
    end
  end
  return nil
end

--- Why a range cannot be sent now, or nil when it can. `cmd` names the command
--- in notices; `edits` is true for do (see refusal).
---@param cmd string
---@param buf number
---@param line1 number
---@param line2 number
---@param edits boolean
---@return string|nil
local function block_reason(cmd, buf, line1, line2, edits)
  local why = refusal(buf, edits)
  if why then return cmd .. " " .. why end
  if edits and pending_for_source(buf) then
    return "A :Agentfile do request is already running in this buffer. :Agentfile stop cancels it."
  end
  if line1 < 1 or line2 < line1 or line2 > vim.api.nvim_buf_line_count(buf) then
    return "Invalid line range."
  end
  if line2 - line1 + 1 > MAX_LINES then
    return string.format("%s sends at most %d lines; this range has %d. Select fewer.",
      cmd, MAX_LINES, line2 - line1 + 1)
  end
  return chat_reason()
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

--- The new lines when the whole answer is one code block, else nil. An empty
--- answer gives {}. The block opens with a fence of 3+ backticks (it may name a
--- language) and closes with a bare fence at least as long. A bare fence of that
--- length or longer in between ends the block early, so the answer is not one
--- block. A longer outer fence may hold ``` lines. Indentation is kept.
---@param text string
---@return string[]|nil
local function code_block(text)
  local lines = trim_blank(vim.split(text, "\n", { plain = true }))
  if #lines == 0 then return {} end
  if #lines < 2 then return nil end
  local open = lines[1]:match("^%s*(`+)[^`]*$")
  local close = lines[#lines]:match("^%s*(`+)%s*$")
  if not open or not close or #open < 3 or #close < #open then return nil end
  for i = 2, #lines - 1 do
    local fence = lines[i]:match("^%s*(`+)%s*$")
    if fence and #fence >= #open then return nil end
  end
  return trim_blank(vim.list_slice(lines, 2, #lines - 1))
end

--- The [me] block sent to the chat: the task, where the lines are, the lines in
--- the literal context envelope (as :Agentfile add sends a selection), and the
--- instruction for the reply.
---@param src_buf number
---@param line1 number
---@param line2 number
---@param task string
---@param selected string[]
---@param instruction string
---@return string[]
local function chat_block(src_buf, line1, line2, task, selected, instruction)
  local display = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(src_buf), ":.")
  local lang = (vim.bo[src_buf].filetype:match("^[^%.]+") or "text")
  local out = {
    markers.escape_line(task),
    string.format("File: `%s` (lines %d-%d)", display, line1, line2),
    "",
  }
  vim.list_extend(out, tool_result.context_lines(selected, lang))
  out[#out + 1] = ""
  out[#out + 1] = instruction
  return out
end

--- Start the chat's turn in a mode ("do" or "ask"). The mode is set only for
--- this send: send.lua copies it into the turn, and approval.lua reads it there.
---@param chat_buf number
---@param mode string
local function send_turn(chat_buf, mode)
  state.get(chat_buf).next_turn_mode = mode
  require("agentfile").send(chat_buf)
  state.get(chat_buf).next_turn_mode = nil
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
  local why = block_reason(":Agentfile do", buf, line1, line2, true)
  if why then
    notify(why, vim.log.levels.WARN)
    return
  end

  local selected = vim.api.nvim_buf_get_lines(buf, line1 - 1, line2, false)
  local chat_buf = chat.open(require("agentfile").last_chat_path or "chat.agentfile")
  transcript.append_chat_lines(chat_buf, chat_block(buf, line1, line2, task, selected, INSTRUCTION))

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
  notify(string.format("sent lines %d-%d to the chat; a code block reply replaces them.", line1, line2))
  send_turn(chat_buf, "do")
  -- The chat did not start a request (trust gate declined, or it refused the turn).
  if pending[chat_buf] == rec and state.get(chat_buf).status == "idle" then
    M.abort(chat_buf, "the chat did not start a request")
  end
end

--- User command entry: :[range]Agentfile do [task]. Without a range, the current line.
---@param args table # nvim user command args (line1, line2, args)
function M.command(args)
  local buf = vim.api.nvim_get_current_buf()
  local line1, line2 = math.min(args.line1, args.line2), math.max(args.line1, args.line2)
  local why = block_reason(":Agentfile do", buf, line1, line2, true)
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

--- Send a question as an "ask" turn. With a range, the selection goes with it
--- as context, as for do. No pending record and no placeholder: the answer is
--- only read in the chat.
---@param buf number
---@param ranged boolean
---@param line1 number
---@param line2 number
---@param question string
local function send_ask(buf, ranged, line1, line2, question)
  local chat_buf = chat.open(require("agentfile").last_chat_path or "chat.agentfile")
  local block
  if ranged then
    local selected = vim.api.nvim_buf_get_lines(buf, line1 - 1, line2, false)
    block = chat_block(buf, line1, line2, question, selected, ASK_INSTRUCTION)
  else
    block = { markers.escape_line(question), "", ASK_INSTRUCTION }
  end
  transcript.append_chat_lines(chat_buf, block)
  send_turn(chat_buf, "ask")
end

--- User command entry: :[range]Agentfile ask [question]. Refused when the chat
--- is busy or a do waits on it. Asks with vim.ui.input when there is no text.
---@param args table # nvim user command args (range, line1, line2, args)
function M.ask(args)
  local buf = vim.api.nvim_get_current_buf()
  local ranged = (args.range or 0) > 0
  local line1, line2 = math.min(args.line1, args.line2), math.max(args.line1, args.line2)
  local function reason()
    if ranged then return block_reason(":Agentfile ask", buf, line1, line2, false) end
    return chat_reason()
  end
  local why = reason()
  if why then
    notify(why, vim.log.levels.WARN)
    return
  end
  local function go(text)
    text = vim.trim(text or "")
    if text == "" then return end
    -- The chat may have become busy while the question was typed.
    local later = reason()
    if later then
      notify(later, vim.log.levels.WARN)
      return
    end
    send_ask(buf, ranged, line1, line2, text)
  end
  local question = vim.trim(args.args or "")
  if question ~= "" then
    go(question)
  else
    vim.ui.input({ prompt = "Agentfile question: " }, go)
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
  -- Only a reply that is one code block changes the file; any other reply stays in the chat.
  local lines = code_block(text or "")
  if lines == nil then
    notify("answered in the chat; the lines were not changed.")
    return finish(rec)
  end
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

--- :Agentfile stop in the source buffer: abort its pending Do and cancel the chat's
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

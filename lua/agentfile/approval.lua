-- lua/agentfile/approval.lua
-- Tool execution: skill gate, approval of dangerous tools, execution and result blocks.
local state = require("agentfile.state")
local tools = require("agentfile.tools")
local tool_result = require("agentfile.tool_result")
local markers = require("agentfile.markers")
local loop = require("agentfile.loop")
local ui = require("agentfile.ui")
local budget = require("agentfile.budget")
local transcript = require("agentfile.transcript")
local context_block = require("agentfile.context_block")
local append_block_header = transcript.append_block_header
local append_text_block = transcript.append_text_block
local ensure_me_block = transcript.ensure_me_block
local find_result_block = transcript.find_result_block
local scroll_to_bottom = transcript.scroll_to_bottom
local M = {}

--- Execute a tool and, for run_command, stream output into a floating window.
---@param bufnr number
---@param call table # { name, args }
---@param cb function(success: boolean, result: string)
---@param context? table
local function execute_tool_with_progress(bufnr, call, cb, context)
  local buf_state = state.get(bufnr)
  local progress = nil

  -- Written files are listed in the chat's [context] block after success.
  local snap = nil
  if call.name == "write_file" or call.name == "edit_file" then
    snap = context_block.snapshot(call.args and call.args.path)
  end

  if call.name == "run_command" then
    local summary = tostring(call.args and call.args.command or ""):gsub("[\r\n]+", " "):sub(1, 40)
    progress = ui.command_progress("agentfile: " .. summary)
    buf_state.active_progress = progress
  end

  local function finish(ok, result)
    if progress then
      progress:close()
      if buf_state.active_progress == progress then
        buf_state.active_progress = nil
      end
    end
    if ok and snap and not buf_state.cancelled then
      local added, removed = context_block.finish_change(snap)
      if added and context_block.record_file_change(bufnr, snap.rel, added, removed, context and context.id) then
        budget.update_context_marker(bufnr)
      end
    end
    cb(ok, result)
  end

  local exec_context = vim.tbl_extend("force", context or {}, {
    bufnr = bufnr,
    buf_state = buf_state,
    on_output = function(chunk)
      if progress then
        progress:append(chunk)
      end
    end,
  })
  tools.execute(call.name, call.args, finish, exec_context)
end

--- Whether the chat's `skills` list allows a tool. An empty or missing list
--- allows everything; `done` is always allowed so the loop can finish.
---@param config table
---@param name string
---@return boolean
local function skill_enabled(config, name)
  local skills = config.skills
  if type(skills) ~= "table" or next(skills) == nil or name == "done" then
    return true
  end
  for _, skill in ipairs(skills) do
    if skill == name then
      return true
    end
  end
  return false
end

--- Park a dangerous call behind the approval prompt. Writes a pending [result]
--- under tool_id (the pair id for user-typed calls), then asks in the UI.
--- approve_tool runs the call and then calls resume; reject_tool and a
--- dismissed prompt record "rejected" and do not call resume.
---@param bufnr number
---@param call table
---@param tool_id number
---@param config table
---@param resume function
function M.request_approval(bufnr, call, tool_id, config, resume)
  local buf_state = state.get(bufnr)
  -- Keep an audit/result slot in the chat; approval happens in Neovim UI.
  buf_state.suppress_save_hook = true
  append_text_block(bufnr, markers.format("result", { id = tool_id, status = "pending" }),
    table.concat(tool_result.lines("Waiting for approval in Neovim."), "\n"))
  buf_state.suppress_save_hook = false
  buf_state.pending_tool = {
    id = tool_id,
    call = call,
    config = config,
    resume = resume,
  }
  state.transition(bufnr, "awaiting_approval")
  local pending = buf_state.pending_tool
  vim.schedule(function()
    if not vim.api.nvim_buf_is_valid(bufnr) or buf_state.cancelled
      or buf_state.pending_tool ~= pending then return end
    ui.confirm_tool(call, function(choice, reason)
      if not vim.api.nvim_buf_is_valid(bufnr) or buf_state.cancelled
        or buf_state.pending_tool ~= pending then return end
      if choice == "allow" then
        M.approve_tool(bufnr)
      elseif choice == "reject" then
        M.reject_tool(bufnr, reason)
      else
        M.reject_tool(bufnr)
      end
    end)
  end)
end

--- Run a single tool call: explicit @done, approval gate, or execution.
--- Calls cb("continue" | "done" | "stop") to tell the executor how to proceed.
---@param bufnr number
---@param config table
---@param call table
---@param cb function # receives "continue" | "done" | "stop"
local function run_one_tool(bufnr, config, call, cb)
  local buf_state = state.get(bufnr)
  local tool_spec = tools.get(call.name)
  local is_dangerous = tool_spec and tool_spec.is_dangerous
  local auto_run = config.auto_run_tools == true

  buf_state.tool_counter = buf_state.tool_counter + 1
  local tool_id = buf_state.tool_counter

  -- Explicit completion. Without it, "no tool call" is ambiguous: the model may
  -- have finished, or it may have forgotten the tool syntax.
  if call.name == "done" then
    local summary = tostring(call.args.summary or ""):gsub("[\r\n]+", " ")
    summary = summary:gsub("%s+$", "")
    buf_state.exit_status = "submitted"
    buf_state.submission = summary

    buf_state.suppress_save_hook = true
    append_text_block(bufnr, markers.format("result", { id = tool_id, status = "ok" }),
      table.concat(tool_result.lines(summary ~= "" and summary or "Task marked complete."), "\n"))
    append_text_block(bufnr, markers.format("done"),
      transcript.literal_text(summary ~= "" and summary or "Task complete."))
    ensure_me_block(bufnr)
    buf_state.suppress_save_hook = false

    state.transition(bufnr, "idle")
    budget.update_context_marker(bufnr)
    cb("done")
    return
  end

  -- Model-issued calls outside the chat's skills are refused, never prompted.
  local function record_result(ok, result)
    if buf_state.cancelled or not vim.api.nvim_buf_is_valid(bufnr) then return end
    buf_state.suppress_save_hook = true
    local status = ok and "ok" or "error"
    append_block_header(bufnr, markers.format("result", { id = tool_id, status = status }))

    local line_count = vim.api.nvim_buf_line_count(bufnr)
    local result_lines = tool_result.lines(result)
    vim.api.nvim_buf_set_lines(bufnr, line_count - 1, line_count, false, result_lines)
    scroll_to_bottom(bufnr)
    buf_state.suppress_save_hook = false

    cb("continue")
  end

  if not skill_enabled(config, call.name) then
    record_result(false, string.format("Tool @%s is not enabled in this chat's skills.", call.name))
    return
  end

  if is_dangerous and not auto_run then
    M.request_approval(bufnr, call, tool_id, config, cb)
    return
  end

  -- Auto-run or read-only tool
  execute_tool_with_progress(bufnr, call, record_result,
    { id = tool_id, chat_path = vim.api.nvim_buf_get_name(bufnr), config = config })
end

--- Handle tool calls emitted by the agent, one after another in the order the
--- model wrote them.
---@param bufnr number
---@param tool_calls table[]
---@param config table
function M.handle_tool_calls(bufnr, tool_calls, config)
  local buf_state = state.get(bufnr)
  if buf_state.cancelled or not vim.api.nvim_buf_is_valid(bufnr) then return end
  if #tool_calls == 0 then return end

  state.transition(bufnr, "tools_running")

  loop.run_sequential(tool_calls, function(call, cb)
    run_one_tool(bufnr, config, call, cb)
  end, function()
    state.transition(bufnr, "idle")
    require("agentfile.send").send(bufnr)
  end)
end

--- Approve pending tool
function M.approve_tool(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local buf_state = state.get(bufnr)
  if buf_state.status ~= "awaiting_approval" or not buf_state.pending_tool then
    vim.notify("[agentfile] No pending tool call to approve.", vim.log.levels.WARN)
    return
  end

  local pending = buf_state.pending_tool
  local resume = pending.resume
  buf_state.pending_tool = nil
  state.transition(bufnr, "tools_running")

  execute_tool_with_progress(bufnr, pending.call, function(ok, result)
    if buf_state.cancelled or not vim.api.nvim_buf_is_valid(bufnr) then return end
    buf_state.suppress_save_hook = true
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local block = find_result_block(lines, pending.id, "pending")
    if block then
      local status = ok and "ok" or "error"
      local replace_lines = {
        markers.format("result", { id = pending.id, status = status })
      }
      for _, rl in ipairs(tool_result.lines(result)) do
        table.insert(replace_lines, rl)
      end
      -- Replace only the pending block, keep everything after it.
      vim.api.nvim_buf_set_lines(bufnr, block.start_line - 1, block.end_line, false, replace_lines)
    end
    buf_state.suppress_save_hook = false
    if resume then
      resume("continue")
    end
  end, { id = pending.id, chat_path = vim.api.nvim_buf_get_name(bufnr), config = pending.config })
end

--- Reject pending tool
---@param bufnr? number
---@param reason? string
function M.reject_tool(bufnr, reason)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local buf_state = state.get(bufnr)
  if buf_state.status ~= "awaiting_approval" or not buf_state.pending_tool then
    vim.notify("[agentfile] No pending tool call to reject.", vim.log.levels.WARN)
    return
  end

  local pending = buf_state.pending_tool
  buf_state.pending_tool = nil

  buf_state.suppress_save_hook = true
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local block = find_result_block(lines, pending.id, "pending")
  if block then
    local msg = "Tool execution was rejected by user."
    if reason and reason ~= "" then
      msg = "Tool execution was rejected by user: " .. reason
    end
    local replacement = { markers.format("result", { id = pending.id, status = "rejected" }) }
    vim.list_extend(replacement, tool_result.lines(msg))
    vim.api.nvim_buf_set_lines(bufnr, block.start_line - 1, block.end_line, false, replacement)
  end
  ensure_me_block(bufnr)
  buf_state.suppress_save_hook = false
  state.transition(bufnr, "idle")
end

M.execute_tool_with_progress = execute_tool_with_progress

return M

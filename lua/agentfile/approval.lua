-- lua/agentfile/approval.lua
-- Tool execution: skill gate, approval of dangerous tools, execution and result blocks.
local state = require("agentfile.state")
local tools = require("agentfile.tools")
local tool_result = require("agentfile.tool_result")
local markers = require("agentfile.markers")
local loop = require("agentfile.loop")
local prompt = require("agentfile.prompt")
local budget = require("agentfile.budget")
local transcript = require("agentfile.transcript")
local context_block = require("agentfile.context_block")
local append_block_header = transcript.append_block_header
local append_text_block = transcript.append_text_block
local ensure_me_block = transcript.ensure_me_block
local find_result_block = transcript.find_result_block
local scroll_to_bottom = transcript.scroll_to_bottom
local confine = require("agentfile.tools.confine")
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
    progress = prompt.command_progress("agentfile: " .. summary)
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
      require("agentfile.undo").record(buf_state, snap)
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
--- allows everything. Names the plugin no longer has are simply never matched.
---@param config table
---@param name string
---@return boolean
local function skill_enabled(config, name)
  local skills = config.skills
  if type(skills) ~= "table" or next(skills) == nil then
    return true
  end
  for _, skill in ipairs(skills) do
    if skill == name then
      return true
    end
  end
  return false
end

--- Whether "allow edits" may cover this call: a file edit inside the working
--- directory. Hidden paths (.git hooks, .env, ...) and chat files always ask.
---@param call table
---@return boolean
local function coverable_edit(call)
  if call.name ~= "edit_file" and call.name ~= "write_file" then return false end
  local path = call.args and call.args.path
  local root = (vim.uv or vim.loop).fs_realpath(vim.fn.getcwd())
  if not root or confine.refuse_path(path, root) then return false end
  local real = confine.resolve(root .. "/" .. path)
  for _, p in ipairs({ path, real and real:sub(#root + 2) or "." }) do
    if p:lower():match("%.agentfile$") then return false end
    for seg in p:gmatch("[^/\\]+") do
      if seg:sub(1, 1) == "." and seg ~= "." then return false end
    end
  end
  return true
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
    prompt.confirm_tool(call, function(choice, reason)
      if not vim.api.nvim_buf_is_valid(bufnr) or buf_state.cancelled
        or buf_state.pending_tool ~= pending then return end
      if choice == "allow" then
        M.approve_tool(bufnr)
      elseif choice == "allow_edits" then
        buf_state.allow_edits = true
        M.approve_tool(bufnr)
      elseif choice == "reject" then
        M.reject_tool(bufnr, reason)
      else
        M.reject_tool(bufnr)
      end
    end, coverable_edit(call))
  end)
end

--- Why a tool may not run in this chat turn, or nil. An ask or do turn never
--- writes or runs commands, whoever wrote the call and whatever auto_run says.
---@param buf_state table
---@param name string
---@return string|nil
function M.turn_refusal(buf_state, name)
  if not buf_state.turn_mode or not tools.is_dangerous(name) then return nil end
  if buf_state.turn_mode == "ask" then
    return string.format("@%s is blocked: this request is a question. Answer it in plain text.", name)
  end
  return string.format("@%s is blocked: reply with only one code block holding the new lines.", name)
end

--- Run a single tool call: approval gate, skill gate, or execution.
--- Calls cb("continue") when the batch may go on. A dangerous call waiting for
--- approval, or a dismissed prompt, never calls cb, so the batch stops there.
---@param bufnr number
---@param config table
---@param call table
---@param cb function # receives "continue"
local function run_one_tool(bufnr, config, call, cb)
  local buf_state = state.get(bufnr)
  local tool_spec = tools.get(call.name)
  local is_dangerous = tool_spec and tool_spec.is_dangerous
  local auto_run = config.auto_run_tools == true

  buf_state.tool_counter = buf_state.tool_counter + 1
  local tool_id = buf_state.tool_counter

  -- Model-issued calls outside the chat's skills are refused, never prompted.
  local function record_result(ok, result)
    if buf_state.cancelled or not vim.api.nvim_buf_is_valid(bufnr) then return end
    transcript.append_result(bufnr, tool_id, ok, result)
    cb("continue")
  end

  if not skill_enabled(config, call.name) then
    record_result(false, string.format("Tool @%s is not enabled in this chat's skills.", call.name))
    return
  end

  local refused = M.turn_refusal(buf_state, call.name)
  if refused then
    record_result(false, refused)
    return
  end

  local edits_allowed = buf_state.allow_edits == true and coverable_edit(call)
  if is_dangerous and not auto_run and not edits_allowed then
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

M.coverable_edit = coverable_edit
M.execute_tool_with_progress = execute_tool_with_progress

return M

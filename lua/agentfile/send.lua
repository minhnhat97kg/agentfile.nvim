-- lua/agentfile/send.lua
-- Turn driver: builds the request, streams the model reply, runs or retries tool calls.
local parser = require("agentfile.parser")
local serializer = require("agentfile.serializer")
local state = require("agentfile.state")
local client = require("agentfile.client")
local tools = require("agentfile.tools")
local markers = require("agentfile.markers")
local config_mod = require("agentfile.config")
local agent_config = require("agentfile.agent_config")
local tool_result = require("agentfile.tool_result")
local loop = require("agentfile.loop")
local budget = require("agentfile.budget")
local transcript = require("agentfile.transcript")
local trust = require("agentfile.trust")
local approval = require("agentfile.approval")
local context_block = require("agentfile.context_block")
local append_block_header = transcript.append_block_header
local ensure_me_block = transcript.ensure_me_block
local scroll_to_bottom = transcript.scroll_to_bottom
local create_buffer_writer = transcript.create_buffer_writer
local confirm_host = trust.confirm_host
local confirm_auto_run = trust.confirm_auto_run
local execute_tool_with_progress = approval.execute_tool_with_progress
local payload_chars = budget.payload_chars
local keep_think_on_error = budget.keep_think_on_error
local build_tools_prompt = budget.build_tools_prompt

local M = {}

--- Stop or retry after an invalid/truncated model response.
---@param bufnr number
---@param config table
---@param agent table|nil
---@param buf_state table
---@param reason string
--- First line outside code fences that starts like a call to a known tool.
--- Used when no call parsed: such a line is a call the model got wrong, not prose.
---@param text string
---@return string|nil
local function unparsed_call_line(text)
  local in_fence = false
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if line:match("^%s*```") then
      in_fence = not in_fence
    elseif not in_fence then
      local name = line:match("^%s*@([a-z][a-z0-9_]*)")
      if name and tools.get(name) then return vim.trim(line) end
    end
  end
  return nil
end

--- A :AgentfileDo waiting on this chat ends here without a final answer. Loaded
--- lazily: agentfile.do is a sibling module that must not be required first here.
---@param bufnr number
---@param reason string
local function do_abort(bufnr, reason)
  require("agentfile.do").abort(bufnr, reason)
end

local function retry_format_error(bufnr, config, agent, buf_state, reason)
  buf_state.format_errors = (buf_state.format_errors or 0) + 1
  buf_state.last_format_error = reason
  local max_errors = (agent and agent.max_format_errors) or 3

  if max_errors > 0 and buf_state.format_errors >= max_errors then
    buf_state.exit_status = "format_error"
    transcript.show_error(bufnr, string.format(
      "Repeated invalid responses (%d/%d): %s. Send a new [me] request to continue.",
      buf_state.format_errors, max_errors, reason
    ))
    do_abort(bufnr, "repeated invalid responses")
    return
  end

  vim.notify(string.format(
    "[agentfile] %s Asking the model to retry (%d/%s).",
    reason, buf_state.format_errors, max_errors > 0 and tostring(max_errors) or "∞"
  ), vim.log.levels.WARN)

  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(bufnr) and not state.get(bufnr).cancelled then
      M.send(bufnr)
    end
  end)
end

--- Main send trigger
---@param bufnr number
function M.send(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local buf_state = state.get(bufnr)

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local file_config, end_fm = parser.parse_frontmatter(lines)
  local config = config_mod.resolve(file_config)
  -- [context] notes are task data: they never decide what runs or is sent.
  local all_blocks = parser.parse_blocks(lines, end_fm + 1)
  local blocks = parser.without_context(all_blocks)

  if #blocks == 0 then return end

  -- A new send always clears a previous cancellation flag. A retry request is
  -- consumed here, so a failing retry sets the flag again and nothing else does.
  buf_state.cancelled = false
  local retry = buf_state.retry_pending
  buf_state.retry_pending = false

  -- Nothing is sent or executed until the file's host and auto-run are approved.
  if not confirm_host(bufnr, file_config.host) then return end
  confirm_auto_run(bufnr, file_config, config)

  -- Clean up empty trailing [me] blocks if user typed under an earlier [me]
  while #blocks > 1 and blocks[#blocks].role == "user" and blocks[#blocks].content == "" do
    table.remove(blocks)
  end

  -- A new user prompt (or a retry) starts a fresh agent loop; tool-loop turns
  -- end with [result].
  if retry or (blocks[#blocks] and blocks[#blocks].role == "user") then
    buf_state.agent_steps = 0
    buf_state.format_errors = 0
    buf_state.last_format_error = nil
    buf_state.turn_started_at = (vim.uv or vim.loop).now()
    buf_state.exit_status = nil
    buf_state.submission = nil
  end

  local agent, config_error = agent_config.resolve(config)
  if not agent then
    transcript.show_error(bufnr, config_error)
    return
  end

  -- Wall-clock limit for one user request; the step budget alone does not
  -- protect against a slow model or a stuck command.
  if agent.enabled and agent.wall_time_limit > 0 and buf_state.turn_started_at then
    local elapsed = ((vim.uv or vim.loop).now() - buf_state.turn_started_at) / 1000
    if elapsed > agent.wall_time_limit then
      buf_state.exit_status = "time_exceeded"
      transcript.show_error(bufnr, string.format(
        "Reached agent.wall_time_limit (%ss). Send a new [me] request to continue.",
        agent.wall_time_limit
      ))
      do_abort(bufnr, "reached agent.wall_time_limit")
      return
    end
  end

  -- Check if user called a tool in their [me] prompt (e.g. @read_file(...)) that has no [result] yet
  local last_block = blocks[#blocks]
  if last_block and last_block.role == "user" then
    local pairs = parser.pair_tools_and_results(blocks)
    for _, pair in ipairs(pairs) do
      if pair.block_index == #blocks and not pair.result then
        -- A dangerous call typed in a [me] block needs the same approval as a
        -- model call. Its pending result uses the pair id, so later saves see it
        -- as answered and never run it twice.
        if tools.is_dangerous(pair.tool.name) and config.auto_run_tools ~= true then
          buf_state.tool_counter = math.max(buf_state.tool_counter or 0, pair.id)
          approval.request_approval(bufnr, pair.tool, pair.id, config, function()
            state.transition(bufnr, "idle")
            vim.schedule(function() M.send(bufnr) end)
          end)
          return
        end

        -- Execute user-invoked tool before sending to LLM!
        state.transition(bufnr, "tools_running")
        execute_tool_with_progress(bufnr, pair.tool, function(ok, result)
          if buf_state.cancelled or not vim.api.nvim_buf_is_valid(bufnr) then return end
          buf_state.suppress_save_hook = true
          local status = ok and "ok" or "error"
          append_block_header(bufnr, markers.format("result", { id = pair.id, status = status }))

          local line_count = vim.api.nvim_buf_line_count(bufnr)
          local result_lines = tool_result.lines(result)
          vim.api.nvim_buf_set_lines(bufnr, line_count - 1, line_count, false, result_lines)
          scroll_to_bottom(bufnr)
          buf_state.suppress_save_hook = false

          state.transition(bufnr, "idle")

          -- Automatically continue to send prompt with tool result included
          vim.schedule(function()
            M.send(bufnr)
          end)
        end, { id = pair.id, chat_path = vim.api.nvim_buf_get_name(bufnr), config = config })
        return
      end
    end
  end

  local is_compact_request = last_block and last_block.role == "user" and (last_block.content:match("^%s*/compact%s*$") or last_block.content:match("/compact"))

  if agent.enabled and (buf_state.agent_steps or 0) >= agent.max_steps then
    buf_state.exit_status = "limits_exceeded"
    transcript.show_error(bufnr, "Reached agent.max_steps (" .. agent.max_steps .. "). Send a new [me] request to continue.")
    do_abort(bufnr, "reached agent.max_steps")
    return
  end

  -- Transition state
  if not state.transition(bufnr, "streaming") then
    -- Maybe currently idle -> parsing -> streaming
    state.transition(bufnr, "parsing")
    if not state.transition(bufnr, "streaming") then
      vim.notify("[agentfile] Buffer is busy: " .. buf_state.status, vim.log.levels.WARN)
      return
    end
  end

  state.record_sent(bufnr, lines)
  buf_state.agent_steps = (buf_state.agent_steps or 0) + 1

  local messages
  if is_compact_request then
    -- Compact flow: instruct the model to produce a concise summary
    local history_messages = serializer.serialize_messages(blocks, nil, nil)
    -- Drop the system prompt and the /compact command itself from history
    local kept = {}
    for _, msg in ipairs(history_messages) do
      if msg.role ~= "system" then
        kept[#kept + 1] = msg
      end
    end
    table.remove(kept)

    messages = {
      {
        role = "system",
        content = "You are an expert summarizer. Summarize the key facts, decisions, file modifications, and current context from the conversation so far in concise bullet points. This summary will replace older history to save context."
      }
    }
    for _, msg in ipairs(kept) do
      table.insert(messages, msg)
    end
    table.insert(messages, {
      role = "user",
      content = "Please summarize all essential points of our conversation so far into a concise summary block."
    })
  else
    -- Standard turn flow
    local tools_prompt = build_tools_prompt(config)
    local max_turns = config.max_turns -- optional sliding window limit
    messages = serializer.serialize_messages(blocks, tools_prompt, max_turns, {
      keep_think_on_error = keep_think_on_error(config),
      task_text = context_block.task_text(all_blocks),
    })

    -- Augment the system prompt (step budget, thinking controls, recovery nudges).
    local augment = loop.prompt_augment({
      bufnr = bufnr,
      config = config,
      agent = agent,
      buf_state = buf_state,
      blocks = blocks,
    })
    if augment ~= "" then
      messages[1].content = messages[1].content .. "\n\n" .. augment
    end
  end

  -- Show the context size of the payload we are about to send.
  buf_state.payload_chars = payload_chars(messages)
  budget.update_context_marker(bufnr)

  local current_section = nil -- "think" | "agent"
  local writer = create_buffer_writer(bufnr)
  local full_agent_text = ""

  -- Temporarily disable save hook while writing
  buf_state.suppress_save_hook = true
  buf_state.writer = writer

  local callbacks = {
    on_think_chunk = function(chunk)
      if current_section ~= "think" then
        current_section = "think"
        writer.close()
        append_block_header(bufnr, markers.format("think"))
        writer = create_buffer_writer(bufnr)
        buf_state.writer = writer
      end
      writer.write(chunk)
    end,
    on_agent_chunk = function(chunk)
      if current_section ~= "agent" then
        current_section = "agent"
        writer.close()
        append_block_header(bufnr, markers.format("agent"))
        writer = create_buffer_writer(bufnr)
        buf_state.writer = writer
      end
      full_agent_text = full_agent_text .. chunk
      writer.write(chunk)
    end,
    on_usage = function(usage)
      if type(usage) ~= "table" then return end
      buf_state.usage = usage
      local prompt_tokens = tonumber(usage.prompt_tokens)
      if prompt_tokens and prompt_tokens > 0 and (buf_state.payload_chars or 0) > 0 then
        -- Calibrate the character/4 estimate with the provider's real count.
        buf_state.chars_per_token = buf_state.payload_chars / prompt_tokens
      end
    end,
    on_retry = function(attempt, delay, reason)
      vim.notify(string.format(
        "[agentfile] %s. Retrying in %dms (attempt %d).", reason, delay, attempt + 1
      ), vim.log.levels.WARN)
    end,
    on_complete = function(info)
      info = info or {}
      writer.close()
      buf_state.writer = nil
      buf_state.active_job = nil

      if is_compact_request then
        local summary = vim.trim(full_agent_text)
        if summary == "" or info.finish_reason == "length" then
          -- An empty or cut-off summary would replace the history with nothing useful.
          vim.notify("[agentfile] /compact: the summary was "
            .. (summary == "" and "empty" or "cut off by max_tokens") .. "; history kept.", vim.log.levels.WARN)
          append_block_header(bufnr, markers.format("me"))
        else
          -- The summary becomes the whole conversation: the header and any
          -- [system] / [context] blocks stay, everything else is replaced by one
          -- [me] block that starts with the summary (so the next turn sees it).
          local cur = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
          local _, end_fm = parser.parse_frontmatter(cur)
          local out = vim.list_slice(cur, 1, end_fm)
          for _, b in ipairs(parser.parse_blocks(cur, end_fm + 1)) do
            if b.kind == "system" or b.kind == "context" then
              vim.list_extend(out, vim.list_slice(cur, b.start_line, b.end_line))
            end
          end
          vim.list_extend(out, { markers.format("me"), "Summary of the earlier conversation (compacted):", "" })
          for _, l in ipairs(vim.split(summary, "\n", { plain = true })) do
            out[#out + 1] = markers.escape_line(l)
          end
          vim.list_extend(out, { "", "" })
          vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, out)
        end
        scroll_to_bottom(bufnr)
        buf_state.format_errors = 0
        buf_state.exit_status = "completed"
        budget.update_context_marker(bufnr)
        buf_state.suppress_save_hook = false
        state.transition(bufnr, "idle")
        do_abort(bufnr, "the chat ran /compact")
        return
      end

      local tool_calls = {}
      local reason = nil

      if agent.enabled then
        if info.finish_reason == "length" then
          -- A truncated response may contain half a tool call; never run it.
          reason = "response was cut off by max_tokens (finish_reason=length)"
        else
          tool_calls = parser.extract_tool_calls(full_agent_text, { allow_fenced = true })
          if #tool_calls == 0 and full_agent_text:gsub("%s", "") == "" then
            reason = "model returned an empty response"
          elseif #tool_calls == 0 then
            local bad = unparsed_call_line(full_agent_text)
            if bad then
              reason = string.format(
                "tool call could not be parsed: %s. Write @name({\"key\": \"value\"}) with the closing parenthesis; put long text in a <<'EOF' body.",
                vim.fn.strcharpart(bad, 0, 80)
              )
            end
          end
        end
      end

      if reason then
        buf_state.suppress_save_hook = false
        state.transition(bufnr, "idle")
        budget.update_context_marker(bufnr)
        retry_format_error(bufnr, config, agent, buf_state, reason)
        return
      end

      -- A clean response resets the consecutive-invalid counter.
      buf_state.format_errors = 0
      buf_state.last_format_error = nil

      -- Tools must be handled before starting a new [me] block, otherwise the
      -- [result] would be appended after it.
      if #tool_calls == 0 then
        -- Nothing left to run: start a new turn for the user.
        buf_state.exit_status = "completed"
        append_block_header(bufnr, markers.format("me"))
        scroll_to_bottom(bufnr)

        -- Refresh the meter with the response included (it is the context of
        -- the next turn). The latest [me] line carries the suffix.
        budget.update_context_marker(bufnr)
        buf_state.suppress_save_hook = false
        state.transition(bufnr, "idle")
        require("agentfile.do").resolve(bufnr, full_agent_text, info)
        return
      end

      local batch_ok, batch_err = tools.validate_batch(tool_calls)
      if not batch_ok then
        buf_state.suppress_save_hook = false
        state.transition(bufnr, "idle")
        budget.update_context_marker(bufnr)
        retry_format_error(bufnr, config, agent, buf_state, batch_err)
        return
      end

      -- @done ends the loop without a final answer, so a waiting Do gives up.
      for _, call in ipairs(tool_calls) do
        if call.name == "done" then
          do_abort(bufnr, "the model ended with @done")
          break
        end
      end

      budget.update_context_marker(bufnr)
      buf_state.suppress_save_hook = false
      state.transition(bufnr, "idle")
      approval.handle_tool_calls(bufnr, tool_calls, config)
    end,
    on_error = function(err)
      writer.close()
      buf_state.writer = nil
      buf_state.active_job = nil
      buf_state.exit_status = "error"
      buf_state.suppress_save_hook = false
      -- A failed request may be resent by the next save, with the same history.
      buf_state.retry_pending = true
      state.transition(bufnr, "idle")
      transcript.show_error(bufnr, err)
      do_abort(bufnr, "request failed")
    end
  }

  buf_state.active_job = client.stream_chat(config, messages, callbacks)
end

--- Cancel ongoing request/stream
function M.cancel(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local buf_state = state.get(bufnr)
  local had_job = buf_state.active_job ~= nil or buf_state.active_command ~= nil

  buf_state.cancelled = true
  buf_state.exit_status = "cancelled"
  -- Cancelling a model request lets the next save resend it once.
  if buf_state.active_job ~= nil then
    buf_state.retry_pending = true
  end

  if buf_state.writer then
    pcall(function() buf_state.writer.close() end)
    buf_state.writer = nil
  end

  if buf_state.active_job then
    pcall(function() buf_state.active_job:kill(9) end)
    buf_state.active_job = nil
  end

  if buf_state.active_command then
    pcall(function() buf_state.active_command:kill(9) end)
    buf_state.active_command = nil
  end

  if buf_state.active_progress then
    pcall(function() buf_state.active_progress:close() end)
    buf_state.active_progress = nil
  end

  buf_state.suppress_save_hook = false
  state.transition(bufnr, "idle")

  if had_job then
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(bufnr) then
        buf_state.suppress_save_hook = true
        ensure_me_block(bufnr)
        buf_state.suppress_save_hook = false
      end
    end)
  end

  vim.notify("[agentfile] Request cancelled.", vim.log.levels.INFO)
  do_abort(bufnr, "cancelled")
end

--- Called on BufWritePost
function M.on_save(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local should_send = state.should_trigger_send(bufnr, lines)
  if should_send then
    M.send(bufnr)
  end
end

return M

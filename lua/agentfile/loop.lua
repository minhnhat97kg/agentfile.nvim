-- lua/agentfile/loop.lua
-- Agent loop helpers: the ReAct note appended to the system prompt for each
-- model call, and sequential execution of a tool batch.

local M = {}

--- Status of the most recent [result] in the active turn, or nil.
local function last_result_status(blocks)
  for i = #blocks, 1, -1 do
    local block = blocks[i]
    if block.role == "result" then
      return block.status
    end
    if block.role == "user" then
      return nil
    end
  end
  return nil
end

--- Text appended to the system message for the next model call: step budget,
--- thinking controls, recovery nudges.
---@param ctx table # { bufnr, config, agent, buf_state, blocks }
---@return string
function M.prompt_augment(ctx)
  local buf_state = ctx.buf_state
  local agent = ctx.agent
  local config = ctx.config
  local blocks = ctx.blocks
  local parts = {}

  if agent and agent.enabled then
    local progress = string.format("Agent step %d of %d.", buf_state.agent_steps, agent.max_steps)
    if buf_state.agent_steps == agent.max_steps then
      progress = progress .. " This is your FINAL step. Do not call tools. Answer the user's request using the results already available."
        .. " Clearly state anything you could not verify; do not invent unread file contents."
    else
      progress = progress .. " Avoid repeating successful reads/listings. Inspect relevant unread source files, then summarize."
    end
    parts[#parts + 1] = progress
  end

  local is_thinking_disabled = config.thinking == false
    or (type(config.thinking) == "table" and config.thinking.enabled == false)
  local is_thinking_concise = config.thinking_concise == true
    or (type(config.thinking) == "table" and config.thinking.concise == true)
  if is_thinking_disabled then
    parts[#parts + 1] = "Skip internal thinking (<think>...</think>). Provide the response directly."
  elseif is_thinking_concise then
    parts[#parts + 1] = "Think concisely: keep your internal reasoning brief, focused, and under 150 words before answering."
  end

  if (buf_state.format_errors or 0) > 0 and buf_state.last_format_error then
    parts[#parts + 1] = "Your previous response was invalid: " .. buf_state.last_format_error
      .. ". Respond with exactly one valid tool call or a concise final answer, and be brief."
  end

  if last_result_status(blocks) == "error" then
    parts[#parts + 1] = "The last tool call failed. State the root cause in one sentence in [think], then do something different. Do not repeat the identical call."
  end

  return table.concat(parts, "\n\n")
end

--- Run tool calls one at a time in the given order. A decision other than
--- "continue" ("done" / "stop") ends the batch without calling finish.
---@param calls table[]
---@param run_one fun(call: table, cb: fun(decision: string))
---@param finish fun()
function M.run_sequential(calls, run_one, finish)
  local i = 1
  local function next_step()
    if i > #calls then
      finish()
      return
    end
    local call = calls[i]
    i = i + 1
    run_one(call, function(decision)
      if decision == "continue" then
        next_step()
      end
    end)
  end
  next_step()
end

return M

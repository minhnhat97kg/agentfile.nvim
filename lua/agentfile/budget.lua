-- lua/agentfile/budget.lua
-- Context meter: prompt/token estimates and the [me](context used/limit) marker.
local parser = require("agentfile.parser")
local serializer = require("agentfile.serializer")
local state = require("agentfile.state")
local tools = require("agentfile.tools")
local markers = require("agentfile.markers")
local agent_config = require("agentfile.agent_config")
local context_block = require("agentfile.context_block")
local M = {}

--- Build the system-side prompt with environment info plus available tools.
--- Relative tool paths resolve from Neovim's current working directory.
---@param config table
---@return string
local function build_tools_prompt(config)
  local tools_prompt = tools.get_schema_prompt(config.skills)
  local env = string.format(
    "Current working directory: %s\nRelative paths used by tools are resolved from this directory.",
    vim.fn.getcwd()
  )
  env = env .. "\nFor read/understand/explain requests, only inspect files; do not write, edit, or run programs unless requested."
    .. "\nListing a directory does not change the working directory. Use returned paths exactly: settings/settings.go, not settings.go."
    .. "\nTo understand a project, prioritize README, module/build files and source files. Read chat transcripts only if relevant to the request."
    .. "\nDo not read the active chat file: this conversation is already in context. Entries marked [directory] require list_files, not read_file."
    .. "\nWait for results of all tool calls before choosing the next action. Do not repeat a successful read unless needed."
    .. "\nUse list_files for directories, read_file for files. Summarize when you have enough information."
    .. "\nUse search to find text in file contents and to list files by glob; prefer it over reading many files."

  local parts = { env }
  if tools_prompt and tools_prompt ~= "" then
    parts[#parts + 1] = tools_prompt
  end

  return table.concat(parts, "\n\n")
end

--- Whether failed [think] blocks should be replayed once on the next request.
---@param config table
---@return boolean
local function keep_think_on_error(config)
  if config.thinking_keep_on_error == true then
    return true
  end
  return type(config.thinking) == "table" and config.thinking.keep_on_error == true
end

--- Total characters in a serialized payload (proxy for token count).
---@param messages table[]
---@return number
local function payload_chars(messages)
  local chars = 0
  for _, msg in ipairs(messages or {}) do
    chars = chars + vim.fn.strchars(msg.content or "") + 16
  end
  return chars
end

--- Rough token estimate, calibrated with the provider's real usage when known.
---@param messages table[]
---@param chars_per_token? number
---@return number
local function estimate_context_tokens(messages, chars_per_token)
  local cpt = tonumber(chars_per_token) or 4
  if cpt <= 0 then cpt = 4 end
  return math.ceil(payload_chars(messages) / cpt)
end

--- Rewrite the latest [me] line with an inline context-size suffix:
---   [me](context 1234/8192)
--- The suffix is UI only and is stripped by the parser.
---@param bufnr number
function M.update_context_marker(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local file_config, end_fm = parser.parse_frontmatter(lines)
  local config = require("agentfile.config").resolve(file_config)
  local blocks = parser.parse_blocks(lines, end_fm + 1)
  local buf_state = state.get(bufnr)

  local target = nil
  for i = #blocks, 1, -1 do
    if blocks[i].role == "user" then
      target = blocks[i]
      break
    end
  end
  if not target then
    buf_state.context_used = nil
    buf_state.context_limit = nil
    return
  end

  local tools_prompt = build_tools_prompt(config)
  local messages = serializer.serialize_messages(blocks, tools_prompt, config.max_turns, {
    keep_think_on_error = keep_think_on_error(config),
    task_text = context_block.task_text(blocks),
  })
  local used = estimate_context_tokens(messages, buf_state.chars_per_token)
  local limit = tonumber(config.context_window) or require("agentfile.config").BUILTIN.context_window

  local extras = {}
  local agent = select(1, agent_config.resolve(config))
  if agent and agent.enabled and (buf_state.agent_steps or 0) > 0 then
    extras[#extras + 1] = string.format("step %d/%d", buf_state.agent_steps, agent.max_steps)
  end
  if buf_state.turn_started_at then
    local now = (vim.uv or vim.loop).now()
    extras[#extras + 1] = string.format("%ds", math.max(0, math.floor((now - buf_state.turn_started_at) / 1000)))
  end
  local detail = #extras > 0 and (" · " .. table.concat(extras, " · ")) or ""
  local suffix = string.format("(context %d/%d%s)", used, limit, detail)
  local new_line = markers.format("me") .. suffix

  -- Keep the latest values for the winbar/statusline (cheap, no re-parse).
  buf_state.context_used = used
  buf_state.context_limit = limit

  if lines[target.start_line] ~= new_line then
    local was_modified = vim.bo[bufnr].modified
    local was_suppressed = buf_state.suppress_save_hook
    buf_state.suppress_save_hook = true
    local ok = pcall(
      vim.api.nvim_buf_set_lines,
      bufnr,
      target.start_line - 1,
      target.start_line,
      false,
      { new_line }
    )
    buf_state.suppress_save_hook = was_suppressed

    -- Updating our own meter must not leave a clean buffer marked as modified.
    if ok and not was_modified then
      pcall(function()
        vim.bo[bufnr].modified = false
      end)
    end
  end

end

M.build_tools_prompt = build_tools_prompt
M.keep_think_on_error = keep_think_on_error
M.payload_chars = payload_chars
M.estimate_context_tokens = estimate_context_tokens

return M

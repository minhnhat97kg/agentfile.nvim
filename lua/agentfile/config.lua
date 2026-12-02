-- lua/agentfile/config.lua
-- Single source of configuration defaults.
-- Precedence (lowest to highest): built-in defaults, setup({ defaults = ... }),
-- then the chat file header. Lists replace the earlier list; tables merge.
local parser = require("agentfile.parser")

local M = {}

--- Built-in defaults. Never sets auto_run_tools to true.
M.BUILTIN = {
  host = "http://localhost:9931/v1",
  model = "ggml-org/gemma-4-E2B-it-GGUF:Q8_0",
  context_window = 32768,
  max_tokens = 2048,
  auto_run_tools = false,
  agent = { enabled = true, max_steps = 4, max_format_errors = 3 },
}

--- Default system prompt. Used when the chat has no [system] block with content;
--- the tools prompt and environment info are appended in both cases.
M.DEFAULT_SYSTEM = table.concat({
  "You are a coding assistant working in Neovim, in the project's current working directory.",
  "You can read files, search, edit or write files and run shell commands with the tools below.",
  "",
  "Rules:",
  "1. Find files with @search or @list_files and read them with @read_file. Never guess file contents.",
  "2. For questions and explanations only read; do not edit files or run programs unless asked.",
  "3. Make the smallest change. Use @edit_file for a unique target and @write_file for a full rewrite.",
  "4. After a change, verify it with a test, lint or build command and look at the result.",
  "5. If a tool fails, state the cause in one sentence, then change your approach.",
  "6. Keep answers short: what you read or changed and what verified it.",
}, "\n")

-- Defaults given to setup({ defaults = ... }).
M.user = {}

--- A table is a list when it has integer keys starting at 1.
local function is_list(v)
  return type(v) == "table" and v[1] ~= nil
end

local function is_dict(v)
  return type(v) == "table" and not is_list(v)
end

--- Merge `over` onto `base`. Dict tables merge key by key; anything else
--- (including lists) is replaced as a whole.
local function merge(base, over)
  local out = vim.deepcopy(base)
  for k, v in pairs(over or {}) do
    if is_dict(v) and is_dict(out[k]) then
      out[k] = merge(out[k], v)
    else
      out[k] = vim.deepcopy(v)
    end
  end
  return out
end

--- Store the user's setup() defaults.
---@param defaults? table
function M.set_user(defaults)
  M.user = defaults or {}
end

--- Merged config for a given file header (built-in < setup < file).
---@param file_config? table
---@return table
function M.resolve(file_config)
  return merge(merge(M.BUILTIN, M.user), file_config or {})
end

--- Merged config for a chat buffer.
---@param bufnr number
---@return table
function M.for_buffer(bufnr)
  local file_config = parser.parse_frontmatter(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
  return M.resolve(file_config)
end

return M

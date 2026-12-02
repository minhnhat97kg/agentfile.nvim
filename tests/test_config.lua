-- tests/test_config.lua
-- Defaults and precedence (built-in < setup() < file header), trust gates that
-- judge only the file header, and the default system prompt.
local t = require("tests.minimal_init")
local agentfile = require("agentfile")
local config = require("agentfile.config")
local parser = require("agentfile.parser")
local serializer = require("agentfile.serializer")
local trust = require("agentfile.trust")
local client = require("agentfile.client")
local state = require("agentfile.state")

local function chat(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

-- Any prompt in these tests is a failure.
local function no_prompt(fn)
  local real = vim.fn.confirm
  vim.fn.confirm = function() error("unexpected confirmation prompt") end
  local ok, err = pcall(fn)
  vim.fn.confirm = real
  if not ok then error(err, 0) end
end

t.run("built-in defaults are one table and never enable auto_run_tools", function()
  local d = config.resolve({})
  t.assert_eq(d.host, "http://localhost:9931/v1", "default host")
  t.assert_eq(d.model, "ggml-org/gemma-4-E2B-it-GGUF:Q8_0", "default model")
  t.assert_eq(d.context_window, 32768, "default context window")
  t.assert_eq(d.max_tokens, 2048, "default max tokens")
  t.assert_eq(d.auto_run_tools, false, "auto_run_tools defaults to false")
  t.assert_eq(d.agent, { enabled = true, max_steps = 4, max_format_errors = 3 }, "default agent table")
  t.assert_eq(d.skills, nil, "no skills list means all tools")
end)

t.run("setup() defaults override built-ins; file header overrides setup()", function()
  config.set_user({ host = "http://setup.test:1/v1" })
  t.assert_eq(config.resolve({}).host, "http://setup.test:1/v1", "setup() beats built-in")
  t.assert_eq(config.resolve({ host = "http://file.test:2/v1" }).host, "http://file.test:2/v1",
    "file header beats setup()")
  config.set_user(nil)
end)

t.run("partial nested override keeps the other nested values", function()
  config.set_user({ agent = { max_steps = 7 } })
  local merged = config.resolve({ agent = { max_format_errors = 1 } })
  t.assert_eq(merged.agent, { enabled = true, max_steps = 7, max_format_errors = 1 },
    "setup and file each override one nested value")
  config.set_user(nil)
end)

t.run("a list in a later layer replaces the earlier list", function()
  config.set_user({ skills = { "read_file", "list_files" } })
  t.assert_eq(config.resolve({}).skills, { "read_file", "list_files" }, "setup list used, unknown names kept as data")
  t.assert_eq(config.resolve({ skills = { "search" } }).skills, { "search" }, "file list replaces, not merged")
  config.set_user(nil)
end)

t.run("a header-less chat sends to the default host and model", function()
  local buf = chat({ "[me]", "hello" })
  local seen
  local real = client.stream_chat
  client.stream_chat = function(cfg, messages, callbacks)
    seen = cfg
    callbacks.on_error("stop here")
    return { kill = function() end }
  end
  agentfile.send(buf)
  client.stream_chat = real
  t.assert_eq(seen.host, "http://localhost:9931/v1", "default host used")
  t.assert_eq(seen.model, "ggml-org/gemma-4-E2B-it-GGUF:Q8_0", "default model used")
end)

t.run("a header-less chat never prompts for confirmation", function()
  local buf = chat({ "[me]", "hello" })
  no_prompt(function()
    t.assert_eq(trust.confirm_host(buf, nil), true, "no host in file: allowed silently")
    local file_config = {}
    trust.confirm_auto_run(buf, file_config, config.resolve(file_config))
  end)
end)

t.run("a host set by setup() is trusted without a prompt", function()
  config.set_user({ host = "http://lan.test:9000/v1" })
  local buf = chat({ "[me]", "hello" })
  no_prompt(function()
    t.assert_eq(trust.confirm_host(buf, "http://lan.test:9000/v1"), true, "setup host trusted")
  end)
  config.set_user(nil)
end)

t.run("a different host in the file still asks", function()
  local buf = chat({ "[me]", "hello" })
  local real = vim.fn.confirm
  local asked = false
  vim.fn.confirm = function() asked = true; return 1 end
  local allowed = trust.confirm_host(buf, "http://unknown.test:9/v1")
  vim.fn.confirm = real
  t.assert_true(asked, "unknown host prompts")
  t.assert_eq(allowed, false, "declined host is not used")
end)

t.run("auto_run_tools from setup() does not prompt", function()
  config.set_user({ auto_run_tools = true })
  local buf = chat({ "[me]", "hello" })
  no_prompt(function()
    local file_config = { auto_run_tools = true }
    local merged = config.resolve(file_config)
    trust.confirm_auto_run(buf, file_config, merged)
    t.assert_eq(merged.auto_run_tools, true, "setup() consent kept")
  end)
  config.set_user(nil)
end)

t.run("the new chat template is only an empty [me] block", function()
  t.assert_eq(agentfile.default_template(), { "[me]", "" }, "template content")
  local path = "e_cfg_new_chat.agentfile"
  agentfile.last_chat_path = path
  local buf = agentfile.open(path)
  t.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "[me]", "" }, "new file holds the template")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

t.run("the status line shows the default model for a header-less chat", function()
  local buf = chat({ "[me]", "" })
  local statusline = require("agentfile.ui").statusline(buf)
  t.assert_true(statusline:find("gemma-4-E2B", 1, true) ~= nil, "default model shown")
end)

t.run("default system prompt is used when no [system] block has content", function()
  local blocks = parser.parse_blocks({ "[me]", "hi" })
  local messages = serializer.serialize_messages(blocks, "TOOLS")
  t.assert_eq(messages[1].role, "system", "system message first")
  t.assert_eq(messages[1].content, config.DEFAULT_SYSTEM .. "\n\nTOOLS", "default prompt then tools prompt")
  t.assert_true(messages[1].content:find("@search", 1, true) ~= nil, "default prompt names the search tool")
  t.assert_true(messages[1].content:find("grep", 1, true) == nil, "default prompt has no removed tools")
  t.assert_true(messages[1].content:find("apply_patch", 1, true) == nil, "no apply_patch")
end)

t.run("a [system] block with content replaces the default prompt", function()
  local blocks = parser.parse_blocks({ "[system]", "Custom rules.", "[me]", "hi" })
  local messages = serializer.serialize_messages(blocks, "TOOLS")
  t.assert_eq(messages[1].content, "Custom rules.\n\nTOOLS", "custom prompt replaces default, tools appended")
end)

t.run("an old file with the old default [system] block is not duplicated", function()
  local blocks = parser.parse_blocks({
    "[system]", config.DEFAULT_SYSTEM, "[me]", "hi",
  })
  local messages = serializer.serialize_messages(blocks, "TOOLS")
  local content = messages[1].content
  local _, count = content:gsub("You are a coding assistant", "")
  t.assert_eq(count, 1, "system prompt appears once")
  local _, tools_count = content:gsub("TOOLS", "")
  t.assert_eq(tools_count, 1, "tools prompt appended once")
end)

t.run("the default prompt is also used for the context meter estimate", function()
  local buf = chat({ "[me]", "hello" })
  require("agentfile.budget").update_context_marker(buf)
  local used = state.get(buf).context_used
  t.assert_true(used ~= nil and used > #config.DEFAULT_SYSTEM / 4, "meter counts the default prompt")
end)

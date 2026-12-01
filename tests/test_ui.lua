local t = require("tests.minimal_init")
local markers = require("agentfile.markers")
local state = require("agentfile.state")
local ui = require("agentfile.ui")

t.run("Statusline reports state, step, context and model", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "---",
    "model: test-model",
    "context_window: 1000",
    "---",
    markers.format("me"),
    "hi",
  })

  local buf_state = state.get(buf)
  buf_state.status = "streaming"
  buf_state.agent_steps = 2
  buf_state.context_used = 950
  buf_state.context_limit = 1000

  local line = ui.statusline(buf)
  t.assert_true(line:find("generating", 1, true) ~= nil, "status text")
  t.assert_true(line:find("step 2/4", 1, true) ~= nil, "step budget")
  t.assert_true(line:find("950/1.0k (95%)", 1, true) ~= nil, "context meter")
  t.assert_true(line:find("test-model", 1, true) ~= nil, "model name")
  t.assert_true(ui.winbar():find("AgentfileContextError", 1, true) ~= nil, "red context at 95%")
end)


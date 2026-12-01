-- tests/test_retry.lua
-- Retry-on-save: only a failed or cancelled model request is resent by the next
-- save, even when the history did not change. Everything else needs a new edit.
local t = require("tests.minimal_init")
local agentfile = require("agentfile")
local client = require("agentfile.client")
local tools = require("agentfile.tools")
local state = require("agentfile.state")

local real_stream, real_execute = client.stream_chat, tools.execute

-- Each call to stream_chat runs the next scripted step, which decides how the
-- request ends.
local steps, sent, executed
local function scripted(...)
  steps = { ... }
  sent = {}
  executed = 0
  client.stream_chat = function(config, messages, callbacks)
    sent[#sent + 1] = { config = config, messages = messages }
    local step = steps[#sent]
    if step then step(callbacks) end
    return { kill = function() end }
  end
end

local function fail(msg) return function(cb) cb.on_error(msg) end end
local function answer(text) return function(cb)
  cb.on_agent_chunk(text)
  cb.on_complete({ finish_reason = "stop" })
end end
local function hang() return function() end end

local function chat(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

local function block_roles(bufnr)
  local parser = require("agentfile.parser")
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local _, end_fm = parser.parse_frontmatter(lines)
  local roles = {}
  for _, b in ipairs(parser.parse_blocks(lines, end_fm + 1)) do roles[#roles + 1] = b.role end
  return roles
end

t.run("a save after a failed request resends the same history once", function()
  scripted(fail("connection refused"), answer("done"))
  local buf = chat({ "[me]", "fix it" })

  agentfile.send(buf)
  t.assert_eq(#sent, 1, "first request sent")
  t.assert_eq(block_roles(buf), { "user", "error", "user" }, "error block shown, empty [me] ready")
  t.assert_true(state.get(buf).retry_pending, "retry flagged after the failure")

  agentfile.on_save(buf)
  t.assert_eq(#sent, 2, "save resends although nothing changed")
  t.assert_eq(sent[2].messages[#sent[2].messages].content, "fix it", "history still ends with the request")
  t.assert_true(not state.get(buf).retry_pending, "flag cleared when the retry starts")

  agentfile.on_save(buf)
  t.assert_eq(#sent, 2, "a later save without edits does not resend")
end)

t.run("a retry that fails again is retried again on the next save", function()
  scripted(fail("HTTP 500"), fail("HTTP 500"), answer("ok"))
  local buf = chat({ "[me]", "try" })
  agentfile.send(buf)
  agentfile.on_save(buf)
  t.assert_eq(#sent, 2, "retry sent")
  t.assert_true(state.get(buf).retry_pending, "failed retry flags again")
  agentfile.on_save(buf)
  t.assert_eq(#sent, 3, "next save retries once more")
end)

t.run("cancelling a model request lets the next save resend it", function()
  scripted(hang(), answer("done"))
  local buf = chat({ "[me]", "long task" })
  agentfile.send(buf)
  t.assert_eq(#sent, 1, "request started")
  agentfile.cancel(buf)
  t.assert_true(state.get(buf).retry_pending, "cancel flags a retry")

  agentfile.on_save(buf)
  t.assert_eq(#sent, 2, "save after cancel resends")
end)

t.run("cancelling a running command does not flag a retry", function()
  scripted()
  local buf = chat({ "[me]", "hi" })
  state.get(buf).active_command = { kill = function() end }
  agentfile.cancel(buf)
  t.assert_true(not state.get(buf).retry_pending, "no model request was cancelled")
end)

t.run("a completed request never resends without a new edit", function()
  scripted(answer("hello"))
  local buf = chat({ "[me]", "hi" })
  agentfile.send(buf)
  t.assert_true(not state.get(buf).retry_pending, "success does not flag a retry")
  agentfile.on_save(buf)
  t.assert_eq(#sent, 1, "save without edits sends nothing")
end)

t.run("a retry resets the agent step counter", function()
  scripted(fail("down"), answer("ok"))
  local buf = chat({ "[me]", "go" })
  agentfile.send(buf)
  state.get(buf).agent_steps = 3
  agentfile.on_save(buf)
  t.assert_eq(state.get(buf).agent_steps, 1, "steps restart at one for the retry")
end)

t.run("a retry never re-runs a tool call that already has a result", function()
  steps = nil
  tools.execute = function(name, args, cb)
    executed = executed + 1
    cb(true, "file body")
  end
  scripted(fail("timeout"), answer("ok"))
  local buf = chat({
    "[me]", '@read_file({"path": "a.txt"})',
    "[result id=1 status=ok]", "file body",
    "[me]", "now summarize",
  })
  agentfile.send(buf)
  agentfile.on_save(buf)
  tools.execute = real_execute
  t.assert_eq(#sent, 2, "retry happened")
  t.assert_eq(executed, 0, "answered tool call was not executed again")
end)

t.run("an empty new chat does not send on save", function()
  scripted()
  local buf = chat(agentfile.default_template())
  agentfile.on_save(buf)
  t.assert_eq(#sent, 0, "empty [me] never sends")
end)

client.stream_chat = real_stream

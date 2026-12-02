-- tests/test_integration.lua
local t = require("tests.minimal_init")
local agentfile = require("agentfile")
local state = require("agentfile.state")
local parser = require("agentfile.parser")

t.run("End-to-End Orchestrator Simulation", function()
  -- Create a scratch buffer in neovim
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(bufnr)

  local initial_lines = {
    "---",
    "host: https://api.openai.com/v1",
    "model: gpt-4o",
    "token: test_token",
    "auto_run_tools: false",
    "---",
    "",
    "[system]",
    "You are a test assistant.",
    "",
    "[me]",
    "Please run a command!"
  }
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, initial_lines)

  -- Check turn detection
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local should_send, reason = state.should_trigger_send(bufnr, lines)
  t.assert_true(should_send, "new buffer with [me] triggers send")

  -- Test tool approval flow simulation
  state.get(bufnr).pending_tool = {
    id = 1,
    call = { name = "read_file", args = { path = "tests/minimal_init.lua" } },
    config = {}
  }
  state.transition(bufnr, "awaiting_approval")

  -- Append pending result line to buffer
  vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, {
    "",
    "[result id=1 status=pending]",
    "Tool @read_file is waiting for confirmation."
  })

  -- Call approve_tool
  agentfile.approve_tool(bufnr)

  -- Verify state after approve
  local updated_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local found_ok = false
  for _, l in ipairs(updated_lines) do
    if l:find("%[result id=1 status=ok%]") then
      found_ok = true
      break
    end
  end
  t.assert_true(found_ok, "result block updated to status=ok upon approval")
end)

local function message_text(bufnr)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

--- Buffer with a pending tool call waiting for approval (no [ask] block).
local function pending_chat(pending_id, call, config)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(bufnr)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
    "[me]",
    "change a file",
    "",
    "[agent]",
    '@' .. call.name .. "(" .. vim.json.encode(call.args) .. ")",
    "",
    "[result id=" .. pending_id .. " status=pending]",
    "Waiting for approval in Neovim.",
  })
  state.get(bufnr).pending_tool = { id = pending_id, call = call, config = config or {} }
  state.transition(bufnr, "awaiting_approval")
  return bufnr
end

t.run("Approving a pending tool runs it and replaces the pending result", function()
  local bufnr = pending_chat(1, { name = "read_file", args = { path = "tests/minimal_init.lua" } })
  agentfile.approve_tool(bufnr)

  local text = message_text(bufnr)
  t.assert_true(text:find("%[result id=1 status=ok%]") ~= nil, "pending result becomes ok")
  t.assert_true(text:find("status=pending", 1, true) == nil, "pending marker removed")
  t.assert_true(text:find("Waiting for approval", 1, true) == nil, "placeholder text removed")
  t.assert_eq(state.get(bufnr).pending_tool, nil, "pending tool cleared")
end)

t.run("Rejecting a pending tool writes a rejected result and runs nothing", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local target = dir .. "/a.txt"
  local bufnr = pending_chat(2, { name = "write_file", args = { path = target, content = "x" } })
  agentfile.reject_tool(bufnr)

  local text = message_text(bufnr)
  t.assert_true(text:find("%[result id=2 status=rejected%]") ~= nil, "pending result becomes rejected")
  t.assert_true(text:find("Tool execution was rejected by user.", 1, true) ~= nil, "default rejection text")
  t.assert_true(text:find("%[me%]") ~= nil, "fresh me block after reject")
  t.assert_true(vim.fn.filereadable(target) == 0, "rejected write does not happen")
  t.assert_eq(state.get(bufnr).status, "idle", "buffer is idle after reject")
  vim.fn.delete(dir, "rf")
end)

t.run("Rejecting with a reason keeps the reason in the result", function()
  local bufnr = pending_chat(3, { name = "write_file", args = { path = "a.txt", content = "x" } })
  agentfile.reject_tool(bufnr, "don't write a.txt, write b.txt instead")

  local text = message_text(bufnr)
  t.assert_true(text:find("%[result id=3 status=rejected%]") ~= nil, "pending result becomes rejected")
  t.assert_true(text:find("don't write a%.txt, write b%.txt instead") ~= nil, "rejection reason included in result")
  t.assert_true(text:find("%[me%]") ~= nil, "fresh me block after reject")
end)

t.run("Approve and reject with nothing pending only notify", function()
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(bufnr)
  local lines = { "[me]", "hello", "", "[result id=9 status=ok]", "fine" }
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)

  local notes = {}
  local notify = vim.notify
  vim.notify = function(msg) notes[#notes + 1] = msg end
  agentfile.approve_tool(bufnr)
  agentfile.reject_tool(bufnr, "late reason")
  vim.notify = notify

  t.assert_eq(#notes, 2, "both calls report a warning")
  t.assert_true(notes[1]:find("No pending tool call to approve", 1, true) ~= nil, "approve message")
  t.assert_true(notes[2]:find("No pending tool call to reject", 1, true) ~= nil, "reject message")
  t.assert_eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), lines, "buffer untouched")
end)

t.run("Context meter is written to the latest [me] line", function()
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(bufnr)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
    "---",
    "context_window: 1000",
    "---",
    "",
    "[system]",
    "test",
    "",
    "[me]",
    "hello",
  })

  local config = select(1, parser.parse_frontmatter(
    vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  ))
  agentfile.update_context_marker(bufnr, config)

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local marker = nil
  for _, line in ipairs(lines) do
    if line:match("^%[me%]%(context %d+/1000%)$") then
      marker = line
    end
  end
  t.assert_true(marker ~= nil, "me line contains (context used/1000)")

  local blocks = parser.parse_blocks(lines, 3)
  local me = nil
  for _, block in ipairs(blocks) do
    if block.role == "user" then
      me = block
    end
  end
  t.assert_eq(me.content, "hello", "context suffix is not part of the message")
end)

t.run("@done ends the loop explicitly", function()
  local client = require("agentfile.client")
  local stream = client.stream_chat
  local requests = 0
  client.stream_chat = function(_, _, callbacks)
    requests = requests + 1
    callbacks.on_agent_chunk('@done({"summary":"fixed"})')
    callbacks.on_complete({ finish_reason = "stop" })
  end

  local ok, err = pcall(function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "---", "agent:", "  max_steps: 4", "---", "[me]", "fix it",
    })
    agentfile.send(buf)
    t.assert_true(vim.wait(1000, function()
      return message_text(buf):find("[done]", 1, true) ~= nil
    end), "done block written")

    t.assert_eq(requests, 1, "no second model request after @done")
    t.assert_eq(state.get(buf).exit_status, "submitted", "exit status recorded")
    local text = message_text(buf)
    t.assert_true(text:find("%[result id=1 status=ok%]") ~= nil, "completion result written")
    t.assert_true(text:find("[done]", 1, true) ~= nil, "done block present")
    t.assert_true(text:find("step 1/4", 1, true) ~= nil, "context meter shows the step")
  end)
  client.stream_chat = stream
  if not ok then error(err) end
end)

t.run("Truncated response retries instead of ending", function()
  local client = require("agentfile.client")
  local stream = client.stream_chat
  local requests = 0
  local second_system
  client.stream_chat = function(_, messages, callbacks)
    requests = requests + 1
    if requests == 1 then
      callbacks.on_agent_chunk('partial @read_file({"path')
      callbacks.on_complete({ finish_reason = "length" })
    else
      second_system = messages[1].content
      callbacks.on_agent_chunk("done now")
      callbacks.on_complete({ finish_reason = "stop" })
    end
  end

  local ok, err = pcall(function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "---", "agent:", "  max_steps: 4", "  max_format_errors: 3", "---", "[me]", "read it",
    })
    agentfile.send(buf)
    t.assert_true(vim.wait(1000, function() return requests == 2 end), "retried once")
    t.assert_true(second_system:find("was invalid", 1, true) ~= nil, "corrective nudge injected")
    t.assert_true(second_system:find("finish_reason=length", 1, true) ~= nil, "reason mentioned")
    t.assert_true(message_text(buf):find("[me]", 1, true) ~= nil, "final answer opened a new turn")
  end)
  client.stream_chat = stream
  if not ok then error(err) end
end)

t.run("Repeated invalid responses stop the loop", function()
  local client = require("agentfile.client")
  local stream = client.stream_chat
  local requests = 0
  client.stream_chat = function(_, _, callbacks)
    requests = requests + 1
    callbacks.on_agent_chunk("cut off again")
    callbacks.on_complete({ finish_reason = "length" })
  end

  local ok, err = pcall(function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "---", "agent:", "  max_steps: 8", "  max_format_errors: 2", "---", "[me]", "go",
    })
    agentfile.send(buf)
    t.assert_true(vim.wait(1000, function()
      return message_text(buf):find("Repeated invalid responses", 1, true) ~= nil
    end), "gives up after the budget")
    t.assert_eq(requests, 2, "bounded by max_format_errors")
    t.assert_eq(state.get(buf).exit_status, "format_error", "exit status recorded")
    t.assert_true(message_text(buf):find("[error]", 1, true) ~= nil, "error block shown")
  end)
  client.stream_chat = stream
  if not ok then error(err) end
end)

t.run("Multiple mutating tools in one turn are rejected", function()
  local client = require("agentfile.client")
  local tools = require("agentfile.tools")
  local stream, execute = client.stream_chat, tools.execute
  local requests, executions = 0, 0
  tools.execute = function() executions = executions + 1 end
  client.stream_chat = function(_, messages, callbacks)
    requests = requests + 1
    if requests == 1 then
      callbacks.on_agent_chunk(table.concat({
        '@write_file({"path":"a.go","content":"x"})',
        '@edit_file({"path":"b.go","target":"y","replacement":"z"})',
      }, "\n"))
    else
      callbacks.on_agent_chunk("ok, split them")
    end
    callbacks.on_complete({ finish_reason = "stop" })
  end

  local ok, err = pcall(function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "---", "agent:", "  max_steps: 4", "---", "[me]", "edit two files",
    })
    agentfile.send(buf)
    t.assert_true(vim.wait(1000, function() return requests == 2 end), "asks the model to split the batch")
    t.assert_eq(executions, 0, "no mutating tool ran")
  end)
  client.stream_chat, tools.execute = stream, execute
  if not ok then error(err) end
end)

t.run("A malformed tool call is reported back to the model, prose that names a tool is not", function()
  local client = require("agentfile.client")
  local stream = client.stream_chat
  local function run(first_reply)
    local requests, second_system = 0, nil
    client.stream_chat = function(_, messages, callbacks)
      requests = requests + 1
      if requests == 1 then
        callbacks.on_agent_chunk(first_reply)
      else
        second_system = messages[1].content
        callbacks.on_agent_chunk("ok")
      end
      callbacks.on_complete({ finish_reason = "stop" })
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "---", "agent:", "  max_steps: 4", "  max_format_errors: 3", "---", "[me]", "edit it",
    })
    agentfile.send(buf)
    vim.wait(500, function() return requests == 2 end)
    return requests, second_system
  end
  local ok, err = pcall(function()
    local n, sys = run('@read_file {"path": "a.txt"')
    t.assert_eq(n, 2, "bad call triggers one retry")
    t.assert_true(sys:find("could not be parsed", 1, true) ~= nil, "model told the call was unparsable")
    local n2 = run("Use @read_file to look at a file, it is handy.")
    t.assert_eq(n2, 1, "prose mentioning a tool is a final answer")
  end)
  client.stream_chat = stream
  if not ok then error(err) end
end)

t.run("/compact replaces the history with the summary and keeps header and [system]", function()
  local client = require("agentfile.client")
  local stream = client.stream_chat
  local seen
  client.stream_chat = function(_, messages, callbacks)
    seen = messages
    callbacks.on_agent_chunk("- fixed the Makefile\n[me]\nafter")
    callbacks.on_complete({ finish_reason = "stop" })
  end
  local ok, err = pcall(function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "---", "model: m", "---", "[system]", "be brief", "[me]", "old question", "[agent]", "old answer", "[me]", "/compact",
    })
    agentfile.send(buf)
    t.assert_true(vim.wait(1000, function()
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("Summary of the earlier", 1, true) ~= nil
    end), "summary written")
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    t.assert_true(text:find("model: m", 1, true) ~= nil, "header kept")
    t.assert_true(text:find("be brief", 1, true) ~= nil, "[system] block kept")
    t.assert_true(text:find("old question", 1, true) == nil, "old history cleared")
    t.assert_true(text:find("old answer", 1, true) == nil, "old answer cleared")
    t.assert_true(text:find("[reset]", 1, true) == nil, "no reset marker added")
    t.assert_true(text:find("- fixed the Makefile", 1, true) ~= nil, "summary kept")
    t.assert_true(text:find("\\[me]\nafter", 1, true) ~= nil, "marker-like summary line escaped")

    local parsed = require("agentfile.parser").parse_blocks(vim.api.nvim_buf_get_lines(buf, 0, -1, false), 4)
    local last = parsed[#parsed]
    t.assert_true(last.role == "user" and last.content:find("fixed the Makefile", 1, true) ~= nil,
      "the next turn starts from the summary")
  end)
  client.stream_chat = stream
  if not ok then error(err) end
end)

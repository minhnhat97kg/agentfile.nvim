-- tests/test_do.lua
-- :AgentfileDo: one request per range, applied once on arrival, never over
-- edited lines, trust gate for the chat header host, refused buffers, timers.
local t = require("tests.minimal_init")
local agentfile = require("agentfile")
local client = require("agentfile.client")
local do_task = require("agentfile.do")

agentfile.setup({})

local ns = vim.api.nvim_create_namespace("agentfile_do")
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local seq = 0

-- Stubs for one test: calls holds the client requests, S holds the answers
-- for vim.ui.input and vim.fn.confirm, notes the vim.notify messages.
local S, calls, notes, confirms

local function sandbox(opts, fn)
  local real = { stream = client.stream_chat, notify = vim.notify, input = vim.ui.input, confirm = vim.fn.confirm }
  S = { input = (opts or {}).input, confirm = (opts or {}).confirm or 1 }
  calls, notes, confirms = {}, {}, 0
  client.stream_chat = function(cfg, messages, callbacks)
    local call = { cfg = cfg, messages = messages, cb = callbacks, killed = false }
    calls[#calls + 1] = call
    return { kill = function() call.killed = true end }
  end
  vim.notify = function(msg) notes[#notes + 1] = msg end
  vim.ui.input = function(_, cb) cb(S.input) end
  vim.fn.confirm = function()
    confirms = confirms + 1
    return S.confirm
  end
  local ok, err = pcall(fn)
  client.stream_chat = real.stream
  vim.notify = real.notify
  vim.ui.input = real.input
  vim.fn.confirm = real.confirm
  if not ok then error(err, 0) end
end

local function new_file(lines, name)
  seq = seq + 1
  local path = string.format("%s/f%d_%s", dir, seq, name or "src.lua")
  vim.fn.writefile(lines, path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf(), path
end

local function set_chat(header)
  seq = seq + 1
  local path = string.format("%s/chat%d.agentfile", dir, seq)
  vim.fn.writefile(header, path)
  agentfile.last_chat_path = path
  return path
end

local function get(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function reply(call, text, finish)
  call.cb.on_agent_chunk(text)
  call.cb.on_complete({ finish_reason = finish or "stop" })
end

local function has_note(text)
  for _, n in ipairs(notes) do
    if n:find(text, 1, true) then return true end
  end
  return false
end

local function undo(buf)
  vim.api.nvim_buf_call(buf, function() vim.cmd("silent! undo") end)
end

t.run("replaces the selected lines with one reply, and one undo restores them", function()
  sandbox({}, function()
    set_chat({ "---", "model: test-model-do", "---", "[me]", "" })
    local buf = new_file({ "one", "two", "three" })
    vim.cmd("2AgentfileDo make it upper")
    t.assert_eq(#calls, 1, "one request sent")
    t.assert_eq(calls[1].cfg.model, "test-model-do", "chat header model is merged in")
    reply(calls[1], "TWO")
    t.assert_eq(get(buf), { "one", "TWO", "three" }, "selection replaced")
    t.assert_eq(vim.bo[buf].modified, true, "buffer changed in memory")
    undo(buf)
    t.assert_eq(get(buf), { "one", "two", "three" }, "single undo restores the lines")
  end)
end)

t.run("without a chat, setup defaults and built-ins are used", function()
  sandbox({}, function()
    agentfile.last_chat_path = dir .. "/no_such_chat.agentfile"
    local buf = new_file({ "x" })
    vim.cmd("1AgentfileDo task")
    t.assert_eq(calls[1].cfg.host, "http://localhost:9931/v1", "built-in host used")
    t.assert_eq(confirms, 0, "no prompt for the built-in host")
    reply(calls[1], "y")
    t.assert_eq(get(buf), { "y" }, "applied")
  end)
end)

t.run("a code fence around the whole answer is removed and indentation is kept", function()
  sandbox({}, function()
    local buf = new_file({ "a", "  b", "  c", "d" })
    vim.cmd("2,3AgentfileDo indent it")
    reply(calls[1], "```\n    B\n      C\n```\n")
    t.assert_eq(get(buf), { "a", "    B", "      C", "d" }, "fence stripped, indentation kept")
  end)
end)

t.run("a fence that is not around the whole answer is kept as text", function()
  sandbox({}, function()
    local buf = new_file({ "a", "b" })
    vim.cmd("2AgentfileDo add a note")
    reply(calls[1], "```lua\nx\n```\nafter")
    t.assert_eq(get(buf), { "a", "```lua", "x", "```", "after" }, "only a wrapping fence is removed")
  end)
end)

t.run("edits above and below the selection while waiting are kept", function()
  sandbox({}, function()
    local buf = new_file({ "top", "x1", "x2", "bottom" })
    vim.cmd("2,3AgentfileDo task")
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "new1", "new2" })
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "tail" })
    reply(calls[1], "Y1\nY2")
    t.assert_eq(get(buf), { "new1", "new2", "top", "Y1", "Y2", "bottom", "tail" },
      "answer lands on the anchored lines")
  end)
end)

t.run("edits inside the selection are not overwritten; the answer goes to the register", function()
  sandbox({}, function()
    local buf = new_file({ "a", "b", "c" })
    vim.fn.setreg('"', "before")
    vim.cmd("2,3AgentfileDo task")
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "B typed" })
    reply(calls[1], "X\nY")
    t.assert_eq(get(buf), { "a", "B typed", "c" }, "user text kept")
    t.assert_eq(vim.fn.getreg('"', 1, true), { "X", "Y" }, "answer is in the unnamed register")
    t.assert_true(has_note("not applied"), "the user is told it was not applied")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
  end)
end)

t.run("a length cut-off leaves the buffer unchanged", function()
  sandbox({}, function()
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    reply(calls[1], "half a lin", "length")
    t.assert_eq(get(buf), { "keep" }, "unchanged")
    t.assert_true(has_note("cut off"), "reason notified")
  end)
end)

t.run("an empty or whitespace-only answer leaves the buffer unchanged", function()
  sandbox({}, function()
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    reply(calls[1], "  \n \n")
    t.assert_eq(get(buf), { "keep" }, "unchanged")
    t.assert_true(has_note("empty"), "reason notified")
  end)
end)

t.run("a request error leaves the buffer unchanged", function()
  sandbox({}, function()
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    calls[1].cb.on_error("HTTP 500 from host")
    t.assert_eq(get(buf), { "keep" }, "unchanged")
    t.assert_true(has_note("request failed"), "error notified")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
  end)
end)

t.run("AgentfileStop cancels the request; a late reply is ignored", function()
  sandbox({}, function()
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    vim.cmd("AgentfileStop")
    t.assert_eq(calls[1].killed, true, "the HTTP job is killed")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
    reply(calls[1], "late answer")
    t.assert_eq(get(buf), { "keep" }, "late reply not applied")
    t.assert_true(has_note("cancelled"), "cancel notified")
  end)
end)

t.run("an untrusted chat host is declined: nothing sent, nothing written into the source", function()
  sandbox({ confirm = 1 }, function()
    set_chat({ "---", "host: http://untrusted-do.test:9/v1", "---", "[me]", "" })
    local buf, path = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    t.assert_eq(confirms, 1, "the host was asked about once")
    t.assert_eq(#calls, 0, "no request sent")
    t.assert_eq(get(buf), { "keep" }, "no error block in the source buffer")
    t.assert_eq(vim.bo[buf].modified, false, "source buffer not modified")
    t.assert_eq(vim.fn.readfile(path), { "keep" }, "source file on disk unchanged")
    t.assert_true(has_note("not trusted"), "decline notified")
  end)
end)

t.run("a chat host the user confirms is used", function()
  sandbox({ confirm = 2 }, function()
    set_chat({ "---", "host: http://trusted-do.test:9/v1", "---", "[me]", "" })
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    t.assert_eq(#calls, 1, "request sent after confirmation")
    t.assert_eq(calls[1].cfg.host, "http://trusted-do.test:9/v1", "confirmed host used")
    reply(calls[1], "done")
    t.assert_eq(get(buf), { "done" }, "applied")
  end)
end)

t.run("a reply containing a tool call runs nothing and is only text", function()
  sandbox({}, function()
    local real_system = vim.system
    local ran = 0
    vim.system = function()
      ran = ran + 1
      error("no process may start")
    end
    local buf = new_file({ "echo hi" })
    vim.cmd("1AgentfileDo task")
    local call = '@run_command({"command": "touch do_should_not_exist"})'
    reply(calls[1], call)
    vim.system = real_system
    t.assert_eq(get(buf), { call }, "the reply is the replacement text")
    t.assert_eq(ran, 0, "no process started")
    t.assert_eq(vim.fn.filereadable("do_should_not_exist"), 0, "no file created")
    t.assert_eq(#calls, 1, "no follow-up request")
  end)
end)

t.run("a chat buffer is refused", function()
  sandbox({}, function()
    local path = dir .. "/refused.agentfile"
    vim.fn.writefile({ "[me]", "hi" }, path)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local buf = vim.api.nvim_get_current_buf()
    local before = get(buf)
    vim.cmd("1AgentfileDo task")
    t.assert_eq(#calls, 0, "no request")
    t.assert_eq(get(buf), before, "chat untouched")
    t.assert_true(has_note("chat buffer"), "refusal notified")
  end)
end)

t.run("a non-file or non-modifiable buffer is refused", function()
  sandbox({}, function()
    local scratch = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(scratch)
    vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "scratch" })
    vim.cmd("1AgentfileDo task")
    t.assert_eq(#calls, 0, "no request from a scratch buffer")
    t.assert_true(has_note("regular file"), "scratch buffer refused")

    local buf = new_file({ "locked" })
    vim.bo[buf].modifiable = false
    vim.cmd("1AgentfileDo task")
    t.assert_eq(#calls, 0, "no request from a locked buffer")
    t.assert_true(has_note("modifiable"), "locked buffer refused")
    vim.bo[buf].modifiable = true
  end)
end)

t.run("the spinner shows while waiting and is cleared after the outcome", function()
  sandbox({}, function()
    local buf = new_file({ "a", "b" })
    vim.cmd("1,2AgentfileDo task")
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    local has_spinner = false
    for _, m in ipairs(marks) do
      if m[4].virt_text then has_spinner = true end
    end
    t.assert_true(has_spinner, "spinner virtual text present")
    reply(calls[1], "A\nB")
    t.assert_eq(#vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}), 0, "marks and spinner cleared")
  end)
end)

t.run("one running request per buffer; a second one is refused", function()
  sandbox({}, function()
    local buf = new_file({ "a" })
    vim.cmd("1AgentfileDo one")
    vim.cmd("1AgentfileDo two")
    t.assert_eq(#calls, 1, "only one request")
    t.assert_true(has_note("already running"), "second request refused")
    reply(calls[1], "A")
    t.assert_eq(get(buf), { "A" }, "first request applied")
  end)
end)

t.run("a cancelled or empty task input sends nothing; a typed task is used", function()
  sandbox({ input = nil }, function()
    new_file({ "a" })
    vim.cmd("1AgentfileDo")
    t.assert_eq(#calls, 0, "cancelled input sends nothing")
    S.input = "   "
    vim.cmd("1AgentfileDo")
    t.assert_eq(#calls, 0, "blank input sends nothing")
    S.input = "make it loud"
    vim.cmd("1AgentfileDo")
    t.assert_eq(#calls, 1, "typed task sends one request")
    t.assert_true(calls[1].messages[2].content:find("make it loud", 1, true) ~= nil, "task in the message")
  end)
end)

t.run("the request names the file, filetype, selection and delimited context", function()
  sandbox({}, function()
    local lines = {}
    for i = 1, 200 do lines[i] = "L" .. i end
    lines[60] = "a ```` b"
    local buf = new_file(lines)
    vim.cmd("60AgentfileDo task")
    local content = calls[1].messages[2].content
    local shown = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":.")
    t.assert_true(content:find("File: " .. shown, 1, true) ~= nil, "file named")
    t.assert_true(content:find("\n`````\n", 1, true) ~= nil, "fence longer than the backtick run")
    t.assert_true(content:find("\nL10\n", 1, true) ~= nil, "50 lines of context before")
    t.assert_true(content:find("\nL9\n", 1, true) == nil, "no more than 50 lines before")
    t.assert_true(content:find("\nL110\n", 1, true) ~= nil, "50 lines of context after")
    t.assert_true(content:find("\nL111\n", 1, true) == nil, "no more than 50 lines after")
    t.assert_true(calls[1].messages[1].content:find("no code fence", 1, true) ~= nil, "system prompt forbids fences")
    reply(calls[1], "A")
  end)
end)

t.run("the spinner timer is stopped on every outcome and on buffer wipe", function()
  local uv = vim.uv or vim.loop
  local real_new = uv.new_timer
  local made = {}
  uv.new_timer = function(...)
    local tm = real_new(...)
    made[#made + 1] = tm
    return tm
  end
  local function all_stopped(from)
    t.assert_true(#made > from, "a timer was started")
    for i = from + 1, #made do
      t.assert_true(not made[i]:is_active() and made[i]:is_closing(), "timer " .. i .. " stopped and closed")
    end
  end
  local ok, err = pcall(function()
    sandbox({}, function()
      -- success
      local before = #made
      local buf = new_file({ "a" })
      vim.cmd("1AgentfileDo task")
      reply(calls[1], "A")
      all_stopped(before)
      t.assert_eq(get(buf), { "A" }, "applied")

      -- cancel
      before = #made
      buf = new_file({ "b" })
      vim.cmd("1AgentfileDo task")
      vim.cmd("AgentfileStop")
      all_stopped(before)

      -- buffer wipe
      before = #made
      buf = new_file({ "c" })
      vim.cmd("1AgentfileDo task")
      vim.api.nvim_buf_delete(buf, { force = true })
      all_stopped(before)
      t.assert_eq(do_task.is_running(buf), false, "wiped buffer has no running request")
    end)
  end)
  uv.new_timer = real_new
  if not ok then error(err, 0) end
end)

t.run("the last chat's conversation is sent as background, bounded and delimited", function()
  sandbox({}, function()
    local lines = { "---", "model: m", "---", "[me]", "we use tabs here", "[agent]", "ok" }
    for i = 1, 600 do lines[#lines + 1] = "filler line number " .. i end
    set_chat(lines)
    new_file({ "x" })
    vim.cmd("1AgentfileDo fix")
    local msg = calls[1].messages[2].content
    t.assert_true(msg:find("Chat conversation so far", 1, true) ~= nil, "history section present")
    t.assert_true(msg:find("filler line number 600", 1, true) ~= nil, "newest lines kept")
    t.assert_true(msg:find("we use tabs here", 1, true) == nil, "oldest lines dropped by the cap")
    t.assert_true(msg:find("earlier conversation omitted", 1, true) ~= nil, "cut is announced")
    t.assert_true(msg:find("model: m", 1, true) == nil, "header is not part of the history")
    t.assert_true(#msg < 8000 + 3000, "request stays bounded")
  end)
end)

t.run("a chat with no conversation adds no history section", function()
  sandbox({}, function()
    set_chat({ "---", "model: m", "---" })
    new_file({ "x" })
    vim.cmd("1AgentfileDo fix")
    t.assert_true(calls[1].messages[2].content:find("Chat conversation", 1, true) == nil, "no section")
  end)
end)

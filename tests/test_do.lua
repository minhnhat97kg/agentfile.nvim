-- tests/test_do.lua
-- :AgentfileDo: the selection goes to the chat as one turn; the chat's final
-- plain answer replaces the placeholder lines. Errors, cancels and turns that end
-- without an answer change nothing. Refused ranges, buffers and chats.
local t = require("tests.minimal_init")
local agentfile = require("agentfile")
local client = require("agentfile.client")
local do_task = require("agentfile.do")
local state = require("agentfile.state")
local tool_result = require("agentfile.tool_result")

agentfile.setup({})

local ns = vim.api.nvim_create_namespace("agentfile_do")
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local seq = 0

local DEFAULT_CHAT = { "---", "model: test-model-do", "---", "[me]", "" }

-- Stubs for one test: calls holds the client requests, S holds the answers
-- for vim.ui.input and vim.fn.confirm, notes the vim.notify messages.
local S, calls, notes, confirms

local function set_chat(header)
  seq = seq + 1
  local path = string.format("%s/chat%d.agentfile", dir, seq)
  vim.fn.writefile(header, path)
  agentfile.last_chat_path = path
  return path
end

local function sandbox(opts, fn)
  local real = { stream = client.stream_chat, notify = vim.notify, input = vim.ui.input, confirm = vim.fn.confirm }
  S = { input = (opts or {}).input, confirm = (opts or {}).confirm or 1 }
  calls, notes, confirms = {}, {}, 0
  set_chat(DEFAULT_CHAT)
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

--- The loaded buffer of a chat path.
local function chat_of(path)
  local real = vim.fn.resolve(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.fn.resolve(vim.api.nvim_buf_get_name(b)) == real then return b end
  end
  return nil
end

local function get(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function text_of(buf)
  return table.concat(get(buf), "\n")
end

--- The model answers one request: its text, then the end of the turn.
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

local function marks(buf)
  return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

t.run("the selection goes to the chat as one turn: task, file, lines, envelope, instruction", function()
  sandbox({}, function()
    local path = agentfile.last_chat_path
    local buf = new_file({ "one", "two", "three" })
    vim.cmd("2AgentfileDo make it upper")
    t.assert_eq(#calls, 1, "one request, sent through the chat")
    t.assert_eq(calls[1].cfg.model, "test-model-do", "chat header model is used")
    local last = calls[1].messages[#calls[1].messages]
    t.assert_eq(last.role, "user", "the request ends with the user turn")
    t.assert_true(last.content:find("make it upper", 1, true) ~= nil, "task in the turn")

    local chat_text = text_of(chat_of(path))
    local shown = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":.")
    local lang = vim.bo[buf].filetype:match("^[^%.]+") or "text"
    t.assert_true(chat_text:find("File: `" .. shown .. "` (lines 2-2)", 1, true) ~= nil, "file and lines named")
    local envelope = table.concat(tool_result.context_lines({ "two" }, lang), "\n")
    t.assert_true(chat_text:find(envelope, 1, true) ~= nil, "selection in the literal context envelope")
    t.assert_true(chat_text:find("For this request only: reply with just the new text", 1, true) ~= nil,
      "reply instruction is the last line")
    t.assert_eq(get(buf), { "one", "two", "three" }, "the lines stay in the file as the placeholder")
    t.assert_eq(vim.bo[buf].modified, false, "the file is not modified while waiting")
    t.assert_true(do_task.is_running(buf), "the Do is waiting")
  end)
end)

t.run("the placeholder is highlighted and shows the spinner while waiting", function()
  sandbox({}, function()
    local buf = new_file({ "a", "b" })
    vim.cmd("1,2AgentfileDo task")
    local has_spinner, has_hl = false, false
    for _, m in ipairs(marks(buf)) do
      if m[4].virt_text then has_spinner = true end
      if m[4].hl_group == "AgentfileDoPending" then has_hl = true end
    end
    t.assert_true(has_spinner, "spinner virtual text present")
    t.assert_true(has_hl, "whole range highlighted with AgentfileDoPending")
    reply(calls[1], "A\nB")
    t.assert_eq(#marks(buf), 0, "marks, highlight and spinner cleared")
  end)
end)

t.run("the chat's final answer replaces the placeholder; one undo restores it", function()
  sandbox({}, function()
    local path = agentfile.last_chat_path
    local buf = new_file({ "one", "two", "three" })
    vim.cmd("2AgentfileDo make it upper")
    reply(calls[1], "TWO")
    t.assert_eq(get(buf), { "one", "TWO", "three" }, "final answer replaces the selected lines")
    t.assert_eq(vim.bo[buf].modified, true, "buffer changed in memory")
    t.assert_true(text_of(chat_of(path)):find("TWO", 1, true) ~= nil, "the answer is also in the chat")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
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
    t.assert_eq(#marks(buf), 0, "marks cleared")
  end)
end)

t.run("a cut-off answer leaves the buffer unchanged", function()
  sandbox({}, function()
    set_chat({ "---", "agent:", "  enabled: false", "---", "[me]", "" })
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    reply(calls[1], "half a lin", "length")
    t.assert_eq(get(buf), { "keep" }, "unchanged")
    t.assert_true(has_note("cut off"), "reason notified")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
  end)
end)

t.run("a repeated invalid response gives up the Do without applying", function()
  sandbox({}, function()
    set_chat({ "---", "agent:", "  max_format_errors: 1", "---", "[me]", "" })
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    reply(calls[1], "half a lin", "length")
    t.assert_eq(#calls, 1, "no retry once the budget is spent")
    t.assert_eq(get(buf), { "keep" }, "unchanged")
    t.assert_true(has_note("repeated invalid responses"), "reason notified")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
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

t.run("a request error leaves the buffer unchanged and clears the placeholder", function()
  sandbox({}, function()
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    calls[1].cb.on_error("HTTP 500 from host")
    t.assert_eq(get(buf), { "keep" }, "unchanged")
    t.assert_true(has_note("request failed"), "error notified")
    t.assert_true(has_note("without an answer"), "the Do ends without an answer")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
    t.assert_eq(#marks(buf), 0, "marks and spinner cleared")
  end)
end)

t.run(":AgentfileStop in the source buffer cancels the Do and the chat turn", function()
  sandbox({}, function()
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    vim.api.nvim_set_current_buf(buf)
    vim.cmd("AgentfileStop")
    t.assert_eq(calls[1].killed, true, "the chat's HTTP job is killed")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
    t.assert_eq(#marks(buf), 0, "marks and spinner cleared")
    t.assert_eq(has_note("without an answer (cancelled)"), true, "cancel reported once")
    pcall(reply, calls[1], "late answer")
    t.assert_eq(get(buf), { "keep" }, "late reply not applied")
  end)
end)

t.run("stopping from the chat buffer also ends the Do", function()
  sandbox({}, function()
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    vim.cmd("AgentfileStop")
    t.assert_eq(calls[1].killed, true, "the chat's HTTP job is killed")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
    t.assert_eq(get(buf), { "keep" }, "unchanged")
  end)
end)

t.run("an untrusted chat host is declined: nothing sent, nothing written into the source", function()
  sandbox({ confirm = 1 }, function()
    set_chat({ "---", "host: http://untrusted-do.test:9/v1", "---", "[me]", "" })
    local buf, path = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    t.assert_eq(confirms, 1, "the host was asked about once")
    t.assert_eq(#calls, 0, "no request sent")
    t.assert_eq(get(buf), { "keep" }, "source buffer unchanged")
    t.assert_eq(vim.bo[buf].modified, false, "source buffer not modified")
    t.assert_eq(vim.fn.readfile(path), { "keep" }, "source file on disk unchanged")
    t.assert_true(has_note("did not start a request"), "the Do ends without an answer")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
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

t.run("a turn that calls a tool does not end the Do; the next answer does", function()
  sandbox({}, function()
    local target = dir .. "/tool_target.txt"
    vim.fn.writefile({ "hello" }, target)
    local buf = new_file({ "keep", "x" })
    vim.cmd("2AgentfileDo task")
    reply(calls[1], '@read_file({"path": "' .. target .. '"})')
    t.assert_true(do_task.is_running(buf), "still waiting after a tool call")
    t.assert_eq(get(buf), { "keep", "x" }, "source untouched while the chat works")
    t.assert_true(vim.wait(2000, function() return #calls == 2 end), "the chat asked the model again")
    t.assert_true(do_task.is_running(buf), "still waiting after the tool result")
    reply(calls[2], "X")
    t.assert_eq(get(buf), { "keep", "X" }, "the final answer is applied")
  end)
end)

t.run("reaching agent.max_steps ends the Do without applying", function()
  sandbox({}, function()
    set_chat({ "---", "agent:", "  max_steps: 1", "---", "[me]", "" })
    local buf = new_file({ "keep", "x" })
    vim.cmd("2AgentfileDo task")
    reply(calls[1], '@read_file({"path": "' .. dir .. '/none.txt"})')
    t.assert_true(vim.wait(2000, function() return has_note("reached agent.max_steps") end),
      "the limit ends the Do")
    t.assert_eq(#calls, 1, "no further request")
    t.assert_eq(get(buf), { "keep", "x" }, "unchanged")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
  end)
end)

t.run("a turn that ends with @done ends the Do without applying", function()
  sandbox({}, function()
    local buf = new_file({ "keep" })
    vim.cmd("1AgentfileDo task")
    reply(calls[1], '@done({"summary": "nothing to change"})')
    t.assert_true(has_note("@done"), "the Do ends without an answer")
    t.assert_eq(get(buf), { "keep" }, "unchanged")
    t.assert_eq(do_task.is_running(buf), false, "slot freed")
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

t.run("a non-file, unnamed or non-modifiable buffer is refused", function()
  sandbox({}, function()
    local scratch = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(scratch)
    vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "scratch" })
    vim.cmd("1AgentfileDo task")
    t.assert_eq(#calls, 0, "no request from a scratch buffer")
    t.assert_true(has_note("regular file"), "scratch buffer refused")

    local unnamed = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(unnamed)
    vim.api.nvim_buf_set_lines(unnamed, 0, -1, false, { "unnamed" })
    vim.cmd("1AgentfileDo task")
    t.assert_eq(#calls, 0, "no request from an unnamed buffer")
    t.assert_true(has_note("file name"), "unnamed buffer refused")

    local buf = new_file({ "locked" })
    vim.bo[buf].modifiable = false
    vim.cmd("1AgentfileDo task")
    t.assert_eq(#calls, 0, "no request from a locked buffer")
    t.assert_true(has_note("modifiable"), "locked buffer refused")
    vim.bo[buf].modifiable = true
  end)
end)

t.run("a selection longer than 200 lines is refused and nothing changes", function()
  sandbox({}, function()
    local lines = {}
    for i = 1, 201 do lines[i] = "L" .. i end
    local buf = new_file(lines)
    vim.cmd("1,201AgentfileDo task")
    t.assert_eq(#calls, 0, "no request")
    t.assert_eq(get(buf), lines, "source unchanged")
    t.assert_true(has_note("at most 200 lines"), "refusal notified")
    t.assert_eq(#marks(buf), 0, "no placeholder")
  end)
end)

t.run("a busy chat refuses the Do", function()
  sandbox({}, function()
    local path = agentfile.last_chat_path
    local cbuf = require("agentfile.chat").open(path)
    state.transition(cbuf, "parsing")
    local buf = new_file({ "a" })
    vim.cmd("1AgentfileDo task")
    t.assert_eq(#calls, 0, "no request")
    t.assert_true(has_note("busy"), "busy chat refused")
    t.assert_eq(get(buf), { "a" }, "source unchanged")
    state.transition(cbuf, "idle")
  end)
end)

t.run("one running Do per source buffer, and one per chat; a second one is refused", function()
  sandbox({}, function()
    local buf = new_file({ "a" })
    vim.cmd("1AgentfileDo one")
    t.assert_eq(#calls, 1, "one request")
    vim.api.nvim_set_current_buf(buf)
    vim.cmd("1AgentfileDo two")
    t.assert_eq(#calls, 1, "second request in the same buffer refused")
    t.assert_true(has_note("already running"), "same-buffer refusal notified")

    local other = new_file({ "b" })
    vim.cmd("1AgentfileDo three")
    t.assert_eq(#calls, 1, "second buffer refused while the chat is busy")
    t.assert_true(has_note("already waiting for this chat"), "refusal notified")
    reply(calls[1], "A")
    t.assert_eq(get(buf), { "A" }, "first request applied")
    t.assert_eq(get(other), { "b" }, "refused buffer untouched")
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
    t.assert_true(calls[1].messages[#calls[1].messages].content:find("make it loud", 1, true) ~= nil,
      "task in the turn")
  end)
end)

t.run("the spinner timer is stopped on every outcome and on buffer wipe", function()
  local uv = vim.uv or vim.loop
  local real_new = uv.new_timer
  -- Only the spinner's timers (started every 100 ms) are recorded; other code
  -- and the chat's stream writer start timers of their own.
  local made = {}
  uv.new_timer = function(...)
    local tm = real_new(...)
    return setmetatable({}, { __index = function(_, k)
      local v = tm[k]
      if k == "start" then
        return function(_, ms, rep, cb)
          if ms == 100 then made[#made + 1] = tm end
          return tm:start(ms, rep, cb)
        end
      end
      if type(v) == "function" then
        return function(_, ...) return v(tm, ...) end
      end
      return v
    end })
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
      vim.api.nvim_set_current_buf(buf)
      vim.cmd("AgentfileStop")
      all_stopped(before)

      -- buffer wipe: the Do ends; the chat's own turn then finishes as usual
      before = #made
      buf = new_file({ "c" })
      vim.cmd("1AgentfileDo task")
      vim.api.nvim_buf_delete(buf, { force = true })
      t.assert_eq(do_task.is_running(buf), false, "wiped buffer has no running request")
      reply(calls[#calls], "later")
      all_stopped(before)
    end)
  end)
  uv.new_timer = real_new
  if not ok then error(err, 0) end
end)

t.run("the request keeps the chat conversation: the turn is appended to the chat", function()
  sandbox({}, function()
    local path = set_chat({ "---", "model: m", "---", "[me]", "we use tabs here", "[agent]", "ok", "[me]", "" })
    new_file({ "x" })
    vim.cmd("1AgentfileDo fix")
    t.assert_eq(#calls, 1, "one request")
    local sent = calls[1].messages
    local found = false
    for _, msg in ipairs(sent) do
      if msg.content:find("we use tabs here", 1, true) then found = true end
    end
    t.assert_true(found, "earlier turns of the chat are in the request")
    t.assert_true(text_of(chat_of(path)):find("fix", 1, true) ~= nil, "the task is in the chat")
  end)
end)

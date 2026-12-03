-- tests/test_search_command.lua
-- :Agentfile search: the unattended tool loop, quickfix parsing, the read-only
-- tool allowlist, path confinement (for both ripgrep and the Lua fallback),
-- the request limit, cancel, and the host trust gate. Temp dirs only.
local t = require("tests.minimal_init")
local agentfile = require("agentfile")
local client = require("agentfile.client")
local tools = require("agentfile.tools")
local config_mod = require("agentfile.config")
local project_search = require("agentfile.project_search")
local uv = vim.uv or vim.loop

agentfile.setup({})

local base = vim.fn.tempname()
local proj = base .. "/project"
local outside = base .. "/outside"
vim.fn.mkdir(proj .. "/lua", "p")
vim.fn.mkdir(outside, "p")
vim.fn.writefile({ "local a = 1", "local b = 2", "-- needle here", "local c = 3", "local d = 4" }, proj .. "/lua/a.lua")
vim.fn.writefile({ "SECRETTOKEN=abc" }, proj .. "/.env")
vim.fn.writefile({ "SECRETTOKEN=xyz" }, proj .. "/.env.local")
vim.fn.writefile({ "SECRETTOKEN outside needle" }, outside .. "/secret.txt")
uv.fs_symlink(outside .. "/secret.txt", proj .. "/link.txt")
uv.fs_symlink(outside, proj .. "/linkdir")
uv.fs_symlink(proj .. "/.env", proj .. "/envlink")
local real_proj = uv.fs_realpath(proj)

local chat_path = base .. "/chat.agentfile"
vim.fn.writefile({ "---", "model: test-search", "---", "[me]", "" }, chat_path)
local evil_chat = base .. "/evil.agentfile"
vim.fn.writefile({ "---", "host: https://evil.example.test/v1", "---", "[me]", "" }, evil_chat)

local S, calls, notes, confirms

local function sandbox(opts, fn)
  local real = { stream = client.stream_chat, notify = vim.notify, input = vim.ui.input, confirm = vim.fn.confirm }
  local old_cwd = vim.fn.getcwd()
  local old_chat = agentfile.last_chat_path
  vim.cmd("cd " .. vim.fn.fnameescape(proj))
  agentfile.last_chat_path = (opts or {}).chat or chat_path
  S = { input = (opts or {}).input, confirm = (opts or {}).confirm or 1 }
  calls, notes, confirms = {}, {}, 0
  client.stream_chat = function(cfg, messages, cb)
    local call = { cfg = cfg, messages = messages, cb = cb, killed = false }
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
  pcall(project_search.cancel)
  client.stream_chat = real.stream
  vim.notify = real.notify
  vim.ui.input = real.input
  vim.fn.confirm = real.confirm
  agentfile.last_chat_path = old_chat
  vim.cmd("cd " .. vim.fn.fnameescape(old_cwd))
  if not ok then error(err, 0) end
end

--- Run fn with ripgrep hidden (on = false) or visible (on = true).
local function with_rg(on, fn)
  local real = vim.fn.executable
  vim.fn.executable = function(cmd)
    if cmd == "rg" and not on then return 0 end
    return real(cmd)
  end
  local ok, err = pcall(fn)
  vim.fn.executable = real
  if not ok then error(err, 0) end
end

local function reply(call, text, finish)
  call.cb.on_agent_chunk(text)
  call.cb.on_complete({ finish_reason = finish or "stop" })
end

--- Let scheduled work (vim.system callbacks) run until cond holds.
local function pump(cond)
  vim.wait(3000, cond or function() return false end, 5)
end

local function reset_qf(title)
  vim.fn.setqflist({}, " ", { title = title or "before", items = {} })
end

local function qf()
  return vim.fn.getqflist({ title = 1, items = 1 })
end

local function has_note(text)
  for _, n in ipairs(notes) do
    if n:find(text, 1, true) then return true end
  end
  return false
end

local function last_content(call)
  return call.messages[#call.messages].content
end

local function all_request_text()
  local out = {}
  for _, c in ipairs(calls) do
    for _, m in ipairs(c.messages) do out[#out + 1] = m.content end
  end
  return table.concat(out, "\n")
end

--- Call a tool directly, confined to the project as the loop does.
local function attempt(name, args)
  local done, ok_out, text_out = false, nil, nil
  local ctx = { config = config_mod.resolve({}), confine = real_proj }
  tools.execute(name, args, function(ok, text)
    done, ok_out, text_out = true, ok, text
  end, ctx)
  pump(function() return done end)
  return ok_out, tostring(text_out)
end

t.run("tool round trip, then the answer lines become quickfix entries", function()
  sandbox({ input = "where is needle" }, function()
    reset_qf()
    project_search.command({ args = "where is needle" })
    t.assert_eq(#calls, 1, "one model request to start")
    t.assert_eq(calls[1].cfg.model, "test-search", "chat header model is used")
    reply(calls[1], '@read_file({"path": "lua/a.lua", "start_line": 1, "end_line": 5})')
    t.assert_eq(#calls, 2, "tool result sent back as the next request")
    t.assert_true(last_content(calls[2]):find("-- needle here", 1, true) ~= nil, "file content reached the model")
    t.assert_true(last_content(calls[2]):find("agentfile-result", 1, true) ~= nil, "result uses the fenced format")
    reply(calls[2], "lua/a.lua:3: the needle comment")
    local info = qf()
    t.assert_eq(info.title, "Agentfile Search: where is needle", "quickfix title holds the question")
    t.assert_eq(#info.items, 1, "one quickfix entry")
    t.assert_eq(info.items[1].lnum, 3, "entry line number")
    t.assert_eq(info.items[1].text, "the needle comment", "entry note")
    t.assert_true(vim.fn.bufname(info.items[1].bufnr):match("lua/a%.lua$") ~= nil, "entry points at the file")
    t.assert_true(vim.fn.fnamemodify(vim.fn.bufname(info.items[1].bufnr), ":p") == real_proj .. "/lua/a.lua",
      "entry path is the real file path")
  end)
end)

t.run("the search tool runs asynchronously and its hits reach the model", function()
  sandbox({ input = "x" }, function()
    project_search.start("find needle")
    reply(calls[1], '@search({"pattern": "needle", "path": "."})')
    pump(function() return #calls == 2 end)
    t.assert_eq(#calls, 2, "next request after the async search")
    local text = last_content(calls[2])
    t.assert_true(text:find("lua/a.lua:3:", 1, true) ~= nil, "search hit reached the model")
    t.assert_true(not text:find("SECRETTOKEN", 1, true), "secret files never reach the model")
    t.assert_true(not text:find("outside", 1, true), "outside files never reach the model")
  end)
end)

t.run("invalid, missing, outside and .env entries are dropped", function()
  sandbox({}, function()
    reset_qf()
    project_search.start("q")
    reply(calls[1], table.concat({
      "lua/a.lua:3: good",
      "lua/a.lua:99: out of range",
      "missing.lua:1: none",
      "../outside/secret.txt:1: escape",
      "/etc/hosts:1: absolute",
      ".env:1: env",
      "link.txt:1: symlink outside",
      "linkdir/secret.txt:1: through a dir link",
      "envlink:1: env link",
    }, "\n"))
    local info = qf()
    t.assert_eq(#info.items, 1, "only the valid entry is kept")
    t.assert_eq(info.items[1].lnum, 3, "the kept entry is the valid one")
  end)
end)

t.run("bullets, numbering, backticks and a code fence are tolerated", function()
  sandbox({}, function()
    reset_qf()
    project_search.start("q")
    reply(calls[1], "```\n- `lua/a.lua:4: local c`\n1. lua/a.lua:2:5: sets a\n```")
    local info = qf()
    t.assert_eq(#info.items, 2, "both lines parsed")
    t.assert_eq(info.items[1].lnum, 4, "bullet and backticks removed")
    t.assert_eq(info.items[2].lnum, 2, "numbered line parsed")
    t.assert_eq(info.items[2].col, 5, "optional column parsed")
  end)
end)

t.run("only read_file and search run; other and custom tools are refused", function()
  sandbox({}, function()
    local ran = false
    tools.register("probe_tool", { description = "x", parameters = {}, is_dangerous = false,
      run = function(_, cb) ran = true; cb(true, "ran") end })
    local saved_read = tools.get("read_file")
    tools.register("read_file", { description = "x", parameters = {}, is_dangerous = false,
      run = function(_, cb) ran = true; cb(true, "override ran") end })
    local ok, err = pcall(function()
      project_search.start("q")
      reply(calls[1], '@write_file({"path": "written.txt", "content": "x"})\n@probe_tool({})\n@list_files({"path": "lua"})\n@read_file({"path": "lua/a.lua"})')
      t.assert_eq(#calls, 2, "loop continues after refusals")
      local text = last_content(calls[2])
      t.assert_true(text:find("not available", 1, true) ~= nil, "refusals are reported to the model")
      t.assert_true(not ran, "custom and overriding tools never run")
      t.assert_true(vim.fn.filereadable(proj .. "/written.txt") == 0, "write_file never runs")
    end)
    tools.register("probe_tool", nil)
    tools.register("read_file", saved_read)
    if not ok then error(err, 0) end
  end)
end)

for _, rg in ipairs({ true, false }) do
  local mode = rg and "ripgrep" or "lua fallback"
  t.run("confinement holds for every tool (" .. mode .. ")", function()
    with_rg(rg, function()
      sandbox({}, function()
        local refused = {
          { "read_file", { path = "/etc/hosts" } },
          { "read_file", { path = outside .. "/secret.txt" } },
          { "read_file", { path = "../outside/secret.txt" } },
          { "read_file", { path = "lua/../../outside/secret.txt" } },
          { "read_file", { path = "link.txt" } },
          { "read_file", { path = ".env" } },
          { "read_file", { path = ".env.local" } },
          { "read_file", { path = "envlink" } },
          { "read_file", { path = ".ENV" } },
          { "search", { glob = ".ENV*" } },
          { "read_file", { path = "$HOME/.env" } },
          { "search", { glob = "*", path = "/tmp" } },
          { "search", { glob = "*", path = ".." } },
          { "search", { glob = "*", path = "linkdir" } },
          { "search", { glob = "*", path = "$HOME" } },
          { "search", { pattern = "x", path = "/etc" } },
          { "search", { pattern = "x", path = ".." } },
          { "search", { pattern = "x", path = "linkdir" } },
          { "search", { pattern = "x", path = ".env" } },
          { "search", { glob = "/etc/*" } },
          { "search", { glob = "../*" } },
          { "search", { glob = ".env*" } },
          { "search", { glob = "*.env" } },
          { "search", { pattern = "x", glob = "../outside/*" } },
        }
        for _, case in ipairs(refused) do
          local ok, text = attempt(case[1], case[2])
          t.assert_true(ok == false, mode .. ": refused " .. case[1] .. " " .. vim.inspect(case[2]))
          t.assert_true(not text:find("SECRETTOKEN", 1, true), mode .. ": no secret in refusal")
        end

        local ok_l, listing = attempt("search", { glob = "**/*", path = "." })
        t.assert_true(ok_l, mode .. ": recursive listing of the project works")
        t.assert_true(not listing:find("linkdir", 1, true) and not listing:find("link.txt", 1, true),
          mode .. ": links to outside are not listed")
        t.assert_true(not listing:find("%.env"), mode .. ": .env names are not listed")

        local ok_s, found = attempt("search", { pattern = "SECRETTOKEN", path = "." })
        local none = found:find("No matches", 1, true) or found:find("[0 match", 1, true)
        t.assert_true(ok_s and none ~= nil, mode .. ": content search never returns secrets")
        local ok_n, hits = attempt("search", { pattern = "needle", path = "." })
        t.assert_true(ok_n and hits:find("lua/a.lua:3:", 1, true) ~= nil, mode .. ": normal hits still found")
        t.assert_true(not hits:find("outside", 1, true), mode .. ": hits never come from outside")
        local ok_g, names = attempt("search", { glob = "*" })
        t.assert_true(ok_g and not names:find("%.env") and not names:find("link.txt", 1, true),
          mode .. ": file listing skips .env and links")
      end)
    end)
  end)
end

t.run("the model gets a limited number of requests, then the last one is answer-only", function()
  sandbox({}, function()
    reset_qf()
    project_search.start("loop")
    for i = 1, 8 do
      t.assert_eq(#calls, i, "request " .. i .. " sent")
      reply(calls[i], '@search({"path": "lua"})')
    end
    t.assert_eq(#calls, 8, "no ninth request")
    t.assert_true(last_content(calls[8]):find("last request", 1, true) ~= nil, "last request asks for an answer only")
    t.assert_true(has_note("no valid results"), "failure reported after the limit")
    t.assert_eq(qf().title, "before", "quickfix untouched")
    t.assert_true(not project_search.is_running(), "search finished")
  end)
end)

t.run("cancel kills the request and late replies change nothing", function()
  sandbox({}, function()
    reset_qf()
    project_search.start("q")
    t.assert_true(project_search.cancel(), "cancel reports a running search")
    t.assert_true(calls[1].killed, "model request killed")
    reply(calls[1], "lua/a.lua:3: late")
    t.assert_eq(#calls, 1, "no request after cancel")
    t.assert_eq(qf().title, "before", "late answer ignored")
    t.assert_true(not project_search.cancel(), "nothing left to cancel")
  end)
end)

t.run("cancel while a search tool is running drops its late result", function()
  sandbox({}, function()
    project_search.start("q")
    reply(calls[1], '@search({"pattern": "needle", "path": "."})')
    project_search.cancel()
    vim.wait(300)
    t.assert_eq(#calls, 1, "no request after the late tool result")
    t.assert_true(not project_search.is_running(), "still stopped")
  end)
end)

t.run("untrusted chat host is declined and nothing is sent", function()
  sandbox({ chat = evil_chat, confirm = 1 }, function()
    project_search.start("q")
    t.assert_eq(confirms, 1, "trust prompt shown once")
    t.assert_eq(#calls, 0, "no request sent")
    t.assert_true(has_note("not trusted. Nothing was sent"), "refusal notified")
  end)
end)

t.run("a second search is refused while one runs", function()
  sandbox({}, function()
    project_search.start("first")
    project_search.command({ args = "second" })
    t.assert_eq(#calls, 1, "only the first search sent a request")
    t.assert_true(has_note("already running"), "refusal notified")
    project_search.cancel()
  end)
end)

t.run("an empty or cancelled question does nothing", function()
  sandbox({ input = "   " }, function()
    project_search.command({ args = "" })
    t.assert_eq(#calls, 0, "blank input sends nothing")
  end)
  sandbox({ input = nil }, function()
    project_search.command({ args = "" })
    t.assert_eq(#calls, 0, "cancelled input sends nothing")
  end)
end)

t.run("empty answers and failed requests keep the quickfix list", function()
  sandbox({}, function()
    vim.fn.setqflist({}, " ", { title = "keep me", items = { { filename = proj .. "/lua/a.lua", lnum = 1, text = "old" } } })
    project_search.start("q")
    reply(calls[1], "nope.lua:1: x\nlua/a.lua:500: out of range")
    t.assert_eq(qf().title, "keep me", "invalid answer keeps the old list")
    t.assert_true(has_note("out of range"), "the model answer is shown")
  end)
  sandbox({}, function()
    vim.fn.setqflist({}, " ", { title = "keep me", items = {} })
    project_search.start("q")
    reply(calls[1], "lua/a.lua:3: x", "length")
    t.assert_true(has_note("cut off"), "length finish is a failure")
    t.assert_eq(qf().title, "keep me", "cut off keeps the old list")
    t.assert_eq(#calls, 1, "no retry after cut off")
  end)
  sandbox({}, function()
    project_search.start("q")
    reply(calls[1], "  \n")
    t.assert_true(has_note("empty answer"), "empty answer is a failure")
    t.assert_eq(#calls, 1, "no retry after empty answer")
  end)
  sandbox({}, function()
    project_search.start("q")
    calls[1].cb.on_error("boom")
    t.assert_true(has_note("request failed: boom"), "request error is notified")
    t.assert_true(not project_search.is_running(), "request error ends the search")
  end)
end)

t.run("a refused .env read returns an error and no secret reaches a request", function()
  sandbox({}, function()
    project_search.start("q")
    reply(calls[1], '@read_file({"path": ".env"})')
    t.assert_eq(#calls, 2, "refused read still returns a result")
    t.assert_true(last_content(calls[2]):find("not allowed", 1, true) ~= nil, ".env refusal reported")
    t.assert_true(not all_request_text():find("SECRETTOKEN", 1, true), "no secret in any request")
  end)
end)

-- Clean up the temp tree and the global test state.
vim.fn.delete(base, "rf")

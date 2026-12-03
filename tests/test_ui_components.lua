-- tests/test_ui_components.lua
-- Opens the UI components headlessly: approval prompt and progress popup.
local t = require("tests.minimal_init")
local prompt = require("agentfile.prompt")
local client = require("agentfile.client")
local agentfile = require("agentfile")

local real_select, real_input = vim.ui.select, vim.ui.input

--- Number of floating windows (nui draws a popup border as its own window).
local function float_count()
  local n = 0
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then n = n + 1 end
  end
  return n
end

--- Run prompt.confirm_tool with a scripted select answer and input answer.
--- Returns the list of on_choice calls and what the prompts looked like.
local function run_confirm(select_answer, input_answer)
  local calls, seen = {}, {}
  vim.ui.select = function(items, opts, cb)
    seen.items, seen.prompt = items, opts.prompt
    cb(select_answer)
  end
  vim.ui.input = function(opts, cb)
    seen.input_prompt = opts.prompt
    cb(input_answer)
  end
  local ok, err = pcall(prompt.confirm_tool, { name = "run_command", args = { command = "make test" } },
    function(choice, reason) calls[#calls + 1] = { choice = choice, reason = reason } end)
  vim.ui.select, vim.ui.input = real_select, real_input
  if not ok then error(err) end
  return calls, seen
end

t.run("Approval prompt lists Deny first and shows the summary", function()
  local calls, seen = run_confirm(nil, nil)
  t.assert_eq(seen.items, { "Deny", "Allow", "Reject with reason" }, "menu order, Deny preselected")
  t.assert_true(seen.prompt:find("make test", 1, true) ~= nil, "prompt names the command")
  t.assert_eq(#calls, 1, "dismissing the prompt answers once")
  t.assert_eq(calls[1].choice, "deny", "dismissing denies")
end)

t.run("Only an explicit Allow approves", function()
  local calls = run_confirm("Allow", nil)
  t.assert_eq(calls, { { choice = "allow", reason = nil } }, "Allow approves once")
  calls = run_confirm("Deny", nil)
  t.assert_eq(calls[1].choice, "deny", "Deny denies")
end)

t.run("Reject with reason asks for a reason and keeps it", function()
  local calls, seen = run_confirm("Reject with reason", "use make check instead")
  t.assert_true(seen.input_prompt ~= nil, "reason is asked with vim.ui.input")
  t.assert_eq(calls, { { choice = "reject", reason = "use make check instead" } }, "reason passed on")
end)

t.run("Empty or cancelled reason still rejects", function()
  local calls = run_confirm("Reject with reason", "")
  t.assert_eq(calls, { { choice = "reject", reason = nil } }, "empty reason rejects without reason")
  calls = run_confirm("Reject with reason", nil)
  t.assert_eq(calls, { { choice = "reject", reason = nil } }, "cancelled input rejects once")
end)

--- Run one dangerous tool through the real approval path with a scripted answer.
local function approval_run(answer)
  local original_stream = client.stream_chat
  client.stream_chat = function() return { kill = function() end } end
  vim.ui.select = function(items, _, cb)
    cb(answer == "first" and items[1] or answer)
  end

  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local target = dir .. "/out.txt"
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "[me]", "write it" })

  local ok, err = pcall(function()
    agentfile.handle_tool_calls(buf, { { name = "write_file", args = { path = target, content = "hi" } } }, {})
    t.assert_true(vim.wait(1000, function()
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      return text:find("%[result id=1 status=%a+%]") ~= nil and text:find("status=pending", 1, true) == nil
    end), "approval writes a final result")
  end)
  client.stream_chat, vim.ui.select = original_stream, real_select
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  local written = vim.fn.filereadable(target) == 1
  vim.fn.delete(dir, "rf")
  if not ok then error(err) end
  return written, text
end

t.run("Choosing Allow in the prompt runs the tool", function()
  local written, text = approval_run("Allow")
  t.assert_true(written, "file written after Allow")
  t.assert_true(text:find("%[result id=1 status=ok%]") ~= nil, "result ok")
end)

t.run("Choosing Deny or dismissing writes nothing", function()
  local written, text = approval_run("Deny")
  t.assert_true(not written, "file not written after Deny")
  t.assert_true(text:find("%[result id=1 status=rejected%]") ~= nil, "result rejected")

  written, text = approval_run(nil)
  t.assert_true(not written, "file not written after dismiss")
  t.assert_true(text:find("%[result id=1 status=rejected%]") ~= nil, "dismiss gives a rejected result")
end)

t.run("Command progress opens after a delay without taking focus", function()
  local before_win = vim.api.nvim_get_current_win()
  local before_wins = float_count()

  local quick = prompt.command_progress("agentfile: quick")
  quick:append("fast")
  quick:close()
  vim.wait(400, function() return false end)
  t.assert_eq(float_count(), before_wins, "a command that finishes early shows nothing")

  local before_bufs = #vim.api.nvim_list_bufs()
  local progress = prompt.command_progress("agentfile: test")
  progress:append("line one\nline two")
  t.assert_true(vim.wait(1000, function() return float_count() > before_wins end), "popup window opens")
  t.assert_eq(vim.api.nvim_get_current_win(), before_win, "focus stays where it was")

  local shown = false
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), "\n")
      if text:find("line two", 1, true) then shown = true end
    end
  end
  t.assert_true(shown, "output is rendered in the popup")

  progress:close()
  t.assert_eq(float_count(), before_wins, "close removes the popup and its border")
  t.assert_eq(#vim.api.nvim_list_bufs(), before_bufs, "close leaves no buffer behind")
end)

t.run("Approval shows a side-by-side diff for edit_file and closes it", function()
  local path = vim.fn.tempname()
  vim.fn.writefile({ "one", "two", "three" }, path)
  local tabs = #vim.api.nvim_list_tabpages()
  local close = prompt.open_diff({ name = "edit_file", args = { path = path, target = "two", replacement = "TWO" } })
  t.assert_eq(#vim.api.nvim_list_tabpages(), tabs + 1, "diff opens in its own tab")
  local wins = vim.api.nvim_tabpage_list_wins(0)
  t.assert_eq(#wins, 2, "two windows")
  t.assert_true(vim.wo[wins[1]].diff and vim.wo[wins[2]].diff, "both in diff mode")
  t.assert_eq(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(wins[2]), 0, -1, false)[2], "TWO", "right side is proposed text")
  close()
  t.assert_eq(#vim.api.nvim_list_tabpages(), tabs, "diff tab closed")
  t.assert_eq(type(prompt.open_diff({ name = "run_command", args = { command = "ls" } })), "function", "other tools get a no-op")
  vim.fn.delete(path)
end)

t.run("Agentfile undo restores edited files and removes created ones", function()
  local state = require("agentfile.state")
  local tools = require("agentfile.tools")
  local undo = require("agentfile.undo")
  local ctx = require("agentfile.context_block")
  local buf = vim.api.nvim_create_buf(false, true)
  local bs = state.get(buf)
  local a, b = vim.fn.tempname(), vim.fn.tempname()
  vim.fn.writefile({ "old" }, a)
  local function run(name, args)
    local snap = ctx.snapshot(args.path)
    tools.execute(name, args, function() end)
    undo.record(bs, snap)
  end
  run("edit_file", { path = a, target = "old", replacement = "new" })
  run("write_file", { path = b, content = "fresh\n" })
  t.assert_eq(vim.fn.readfile(a)[1], "new", "edited")
  undo.run(buf)
  t.assert_eq(vim.fn.readfile(a)[1], "old", "edit undone")
  t.assert_eq(vim.fn.filereadable(b), 0, "created file removed")
  -- a file changed by the user afterwards is left alone
  run("edit_file", { path = a, target = "old", replacement = "agent" })
  vim.fn.writefile({ "user" }, a)
  undo.run(buf)
  t.assert_eq(vim.fn.readfile(a)[1], "user", "user change kept")
  vim.fn.delete(a)
end)

t.run("Project rules from AGENTS.md reach the system prompt", function()
  local budget = require("agentfile.budget")
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local old = vim.fn.getcwd()
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  vim.fn.writefile({ "Use tabs, never spaces." }, dir .. "/AGENTS.md")
  t.assert_true(budget.build_tools_prompt({}):find("Use tabs, never spaces.", 1, true) ~= nil, "rules included")
  t.assert_true(budget.build_tools_prompt({ project_rules = false }):find("Use tabs", 1, true) == nil, "can be turned off")
  vim.fn.delete(dir .. "/AGENTS.md")
  vim.fn.writefile({ "claude rules" }, dir .. "/CLAUDE.md")
  t.assert_true(budget.build_tools_prompt({}):find("claude rules", 1, true) ~= nil, "falls back to CLAUDE.md")
  vim.cmd("cd " .. vim.fn.fnameescape(old))
  vim.fn.delete(dir, "rf")
end)

t.run("@path attaches a project file to the request only", function()
  local file_ref = require("agentfile.file_ref")
  local serializer = require("agentfile.serializer")
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local old = vim.fn.getcwd()
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  vim.fn.writefile({ "SECRET=1" }, dir .. "/.env")
  vim.fn.writefile({ "local x = 1" }, dir .. "/a.lua")
  local out = file_ref.expand("look at @a.lua and @.env and @nope.lua and @/etc/passwd")
  t.assert_true(out:find("local x = 1", 1, true) ~= nil, "file attached")
  t.assert_true(out:find("SECRET", 1, true) == nil, ".env refused")
  t.assert_true(out:find("root:", 1, true) == nil, "absolute path refused")
  t.assert_eq(file_ref.expand("no mention here"), "no mention here", "plain text untouched")
  local blocks = { { role = "user", content = "see @a.lua" } }
  t.assert_true((function() local m = serializer.serialize_messages(blocks, nil, nil, { expand_files = true }); return m[#m].content end)():find("local x = 1", 1, true) ~= nil, "serializer expands when asked")
  t.assert_eq((function() local m = serializer.serialize_messages(blocks); return m[#m].content end)(), "see @a.lua", "hash path stays literal")
  vim.cmd("cd " .. vim.fn.fnameescape(old))
  vim.fn.delete(dir, "rf")
end)

t.run("Opening the @ menu types nothing by itself", function()
  local buf = vim.api.nvim_create_buf(false, true)
  require("agentfile.file_ref").attach(buf)
  t.assert_true(vim.bo[buf].completeopt:find("noinsert", 1, true) ~= nil, "noinsert set on the chat buffer")
end)

t.run("The walk skips nested hidden and vendored directories and links", function()
  local dir = vim.fn.tempname()
  for _, d in ipairs({ "/a/node_modules/x", "/a/.hid", "/a/ok" }) do vim.fn.mkdir(dir .. d, "p") end
  for _, f in ipairs({ "/a/node_modules/x/n.lua", "/a/.hid/h.lua", "/a/ok/y.lua" }) do vim.fn.writefile({ "" }, dir .. f) end
  vim.uv.fs_symlink(dir .. "/a", dir .. "/link")
  local seen = {}
  for _, e in ipairs(require("agentfile.tools.walk").list(dir)) do seen[e[1]] = true end
  t.assert_true(seen["a/ok/y.lua"] == true, "normal nested file listed")
  t.assert_eq(seen["a/node_modules/x/n.lua"], nil, "nested node_modules skipped")
  t.assert_eq(seen["a/.hid/h.lua"], nil, "nested hidden directory skipped")
  t.assert_eq(seen["link/ok/y.lua"], nil, "link not followed")
  vim.fn.delete(dir, "rf")
end)

t.run("Allow-edits covers only plain project files", function()
  local ok = require("agentfile.approval").coverable_edit
  local function edit(path) return ok({ name = "write_file", args = { path = path, content = "" } }) end
  t.assert_true(edit("lua/new_file.lua"), "project file")
  t.assert_eq(edit(".git/hooks/pre-commit"), false, "hidden path asks")
  t.assert_eq(edit("../x"), false, "outside asks")
  t.assert_eq(edit("/etc/hosts"), false, "absolute asks")
  t.assert_eq(edit("chat.agentfile"), false, "chat file asks")
  t.assert_eq(edit(nil), false, "no path asks")
  t.assert_eq(ok({ name = "run_command", args = { command = "ls" } }), false, "commands always ask")
end)

t.run("A malformed edit call still opens the prompt", function()
  t.assert_eq(type(prompt.open_diff({ name = "edit_file", args = { path = "README.md", target = "", replacement = "" } })), "function", "empty target")
  t.assert_eq(type(prompt.open_diff({ name = "edit_file", args = { path = "README.md", target = {}, replacement = 1 } })), "function", "wrong types")
end)

t.run("A timed-out command leaves no child behind", function()
  local pidfile, done = vim.fn.tempname(), nil
  require("agentfile.tools").execute("run_command", {
    command = "sleep 30 & echo $! > " .. pidfile .. "; wait", timeout_ms = 300,
  }, function(ok) done = { ok = ok } end)
  t.assert_true(vim.wait(5000, function() return done ~= nil end), "command returned")
  local pid = tonumber(vim.fn.readfile(pidfile)[1])
  t.assert_true(vim.wait(2000, function() return vim.uv.kill(pid, 0) ~= 0 end), "child is gone")
end)

t.run("]] and [[ jump between block markers", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "[me]", "hi", "", "[agent]", "yo", "", "[me]", "" })
  require("agentfile.ui").setup_buffer(buf)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd("normal ]]")
  t.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 4, "next block")
  vim.cmd("normal ]]")
  t.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 7, "next block again")
  vim.cmd("normal [[")
  t.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 4, "previous block")
end)

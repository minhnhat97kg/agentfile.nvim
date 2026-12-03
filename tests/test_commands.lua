-- tests/test_commands.lua
local t = require("tests.minimal_init")
local agentfile = require("agentfile")

agentfile.last_chat_path = "e_cmd_chat.agentfile"
agentfile.setup({})

local REMOVED_COMMANDS = {
  "AgentfileToggle", "AgentfileNew", "AgentfileSessions", "AgentfileBranch", "AgentfileDiag",
  "AgentfileGitDiff", "AgentfileSelection", "AgentfileContext", "AgentfileDiff",
  "AgentfileSend", "AgentfileCancel", "AgentfileApprove", "AgentfileReject", "AgentfileExport",
  "AgentfileMemory", "AgentfileAdd", "AgentfileDo", "AgentfileSearch", "AgentfileHistory",
  "AgentfileUndo", "AgentfileStop",
}

--- Runs fn with a stub in place of the function at tbl[key]; restores it after.
local function stub(tbl, key, fn, body)
  local real = tbl[key]
  tbl[key] = fn
  local ok, err = pcall(body)
  tbl[key] = real
  if not ok then error(err, 0) end
end

local function notify_capture(body)
  local real = vim.notify
  local got = {}
  vim.notify = function(msg, level) got[#got + 1] = { msg = msg, level = level } end
  local ok, err = pcall(body)
  vim.notify = real
  if not ok then error(err, 0) end
  return got
end

t.run("Only the Agentfile command remains", function()
  local cmds = vim.api.nvim_get_commands({})
  t.assert_true(cmds.Agentfile ~= nil, ":Agentfile exists")
  for _, name in ipairs(REMOVED_COMMANDS) do
    t.assert_true(cmds[name] == nil, name .. " is removed")
  end
end)

t.run("Global keymaps: toggle, add and stop only", function()
  t.assert_true(vim.fn.maparg("<leader>at", "n") ~= "", "<leader>at toggles")
  t.assert_true(vim.fn.maparg("<leader>aa", "n") ~= "", "<leader>aa adds current file")
  t.assert_true(vim.fn.maparg("<leader>aa", "v") ~= "", "<leader>aa adds selection")
  t.assert_true(vim.fn.maparg("<leader>ax", "n") ~= "", "<leader>ax stops")
  t.assert_true(vim.fn.maparg("<leader>aa", "v"):find("Agentfile add", 1, true) ~= nil,
    "visual <leader>aa runs :Agentfile add")
  t.assert_true(vim.fn.maparg("<leader>ax", "n"):find("Agentfile stop", 1, true) ~= nil,
    "<leader>ax runs :Agentfile stop")
  for _, lhs in ipairs({ "<leader>ab", "<leader>ae", "<leader>af", "<leader>aF", "<leader>ac",
    "<leader>ad", "<leader>ag", "<leader>am", "<leader>as", "<leader>au", "<leader>aD",
    "<leader>ay", "<leader>an" }) do
    t.assert_eq(vim.fn.maparg(lhs, "n"), "", lhs .. " is removed")
  end
end)

t.run("Agentfile add with a file path adds it as context", function()
  local src = "e_cmd_src.txt"
  vim.fn.writefile({ "alpha", "beta" }, src)
  vim.cmd("Agentfile add " .. src)
  local chat_buf = vim.fn.bufnr(vim.fn.fnamemodify(agentfile.last_chat_path, ":p"))
  local text = table.concat(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false), "\n")
  t.assert_true(text:find("File: `" .. src .. "`", 1, true) ~= nil, "file snippet added")
  t.assert_true(text:find("alpha", 1, true) ~= nil, "file content added")
  vim.fn.delete(src)
end)

t.run("Agentfile add dispatches diff, staged diff, diagnostics and the current file", function()
  local got = {}
  local real_diff, real_diag, real_context = agentfile.add_git_diff, agentfile.add_diagnostics, agentfile.add_context
  agentfile.add_git_diff = function(staged) got[#got + 1] = { "diff", staged } end
  agentfile.add_diagnostics = function() got[#got + 1] = { "diag" } end
  agentfile.add_context = function(paths) got[#got + 1] = { "context", paths } end

  vim.cmd("Agentfile add diff")
  vim.cmd("Agentfile add diff staged")
  vim.cmd("Agentfile add diag")
  vim.cmd("Agentfile add")

  agentfile.add_git_diff, agentfile.add_diagnostics, agentfile.add_context = real_diff, real_diag, real_context
  t.assert_eq(got[1], { "diff", false }, "diff adds unstaged changes")
  t.assert_eq(got[2], { "diff", true }, "diff staged adds staged changes")
  t.assert_eq(got[3], { "diag" }, "diag adds diagnostics")
  t.assert_eq(got[4][1], "context", "no args adds the current file")
  t.assert_eq(got[4][2], nil, "no args passes no paths")
end)

t.run("Agentfile add with a visual range adds the selection", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two", "three" })
  vim.cmd("normal! ggVj\27")
  vim.cmd("'<,'>Agentfile add")
  local chat_buf = vim.fn.bufnr(vim.fn.fnamemodify(agentfile.last_chat_path, ":p"))
  local text = table.concat(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false), "\n")
  t.assert_true(text:find("(lines 1-2)", 1, true) ~= nil, "selection range is added")
  t.assert_true(text:find("two", 1, true) ~= nil, "selected text is added")
  t.assert_true(text:find("three", 1, true) == nil, "unselected text is not added")
end)

t.run("Agentfile stop cancels the current buffer", function()
  local real_cancel = agentfile.cancel
  local got = nil
  agentfile.cancel = function(bufnr) got = bufnr end
  vim.cmd("Agentfile stop")
  agentfile.cancel = real_cancel
  t.assert_eq(got, vim.api.nvim_get_current_buf(), "stop cancels the current buffer")
end)

t.run("Agentfile without a subcommand toggles the panel", function()
  local got = "unset"
  stub(agentfile, "toggle", function(path) got = path end, function()
    vim.cmd("Agentfile")
  end)
  t.assert_eq(got, nil, "toggle with no file")
end)

t.run("an unknown subcommand gives one warning and sends nothing", function()
  local added = 0
  local got
  stub(agentfile, "add_context", function() added = added + 1 end, function()
    got = notify_capture(function() vim.cmd("Agentfile bogus do this") end)
  end)
  t.assert_eq(#got, 1, "one notice")
  t.assert_eq(got[1].level, vim.log.levels.WARN, "it is a warning")
  t.assert_true(got[1].msg:find("unknown subcommand 'bogus'", 1, true) ~= nil, "names the word")
  t.assert_true(got[1].msg:find("add, ask, do, open, search, stop, undo", 1, true) ~= nil, "lists the subcommands")
  t.assert_eq(added, 0, "nothing added to the chat")
end)

t.run("the text after the subcommand keeps its spacing", function()
  local got = nil
  stub(require("agentfile.project_search"), "command", function(a) got = a.args end, function()
    vim.cmd("Agentfile search   spaced   question")
  end)
  t.assert_eq(got, "spaced   question", "args after the word, spacing kept")
end)

t.run("do and ask get their range and the text; a range from the cmdline is kept", function()
  local seen = {}
  stub(require("agentfile.do"), "command", function(a) seen[#seen + 1] = { a.line1, a.line2, a.args } end, function()
    stub(require("agentfile.do"), "ask", function(a) seen[#seen + 1] = { a.range, a.args } end, function()
      vim.cmd("1,2Agentfile do  two  words")
      vim.cmd("Agentfile ask why")
    end)
  end)
  t.assert_eq(seen[1], { 1, 2, "two  words" }, "do gets the range and the task")
  t.assert_eq(seen[2], { 0, "why" }, "ask without a range gets range 0 and the question")
end)

t.run("undo and open route; open with a file never hides the chat", function()
  local undone = 0
  stub(require("agentfile.undo"), "run", function() undone = undone + 1 end, function()
    vim.cmd("Agentfile undo")
  end)
  t.assert_eq(undone, 1, "undo runs")

  local history = 0
  stub(require("agentfile.chat"), "history", function() history = history + 1 end, function()
    vim.cmd("Agentfile open")
  end)
  t.assert_eq(history, 1, "open with no file picks a chat")

  local path = "e_cmd_open.agentfile"
  vim.fn.writefile({ "[me]", "" }, path)
  vim.cmd("Agentfile open " .. path)
  local buf = vim.fn.bufnr(vim.fn.fnamemodify(path, ":p"))
  t.assert_true(vim.fn.bufwinid(buf) ~= -1, "the chat is shown")
  vim.cmd("Agentfile open " .. path)
  t.assert_true(vim.fn.bufwinid(buf) ~= -1, "a second open keeps it shown")
  vim.fn.delete(path)
end)

t.run("completion: subcommands first, then files for add and open", function()
  local words = vim.fn.getcompletion("Agentfile ", "cmdline")
  for _, name in ipairs({ "add", "ask", "do", "open", "search", "stop", "undo" }) do
    t.assert_true(vim.tbl_contains(words, name), name .. " is completed")
  end
  t.assert_eq(vim.fn.getcompletion("Agentfile d", "cmdline"), { "do" }, "prefix narrows the subcommands")
  t.assert_eq(vim.fn.getcompletion("Agentfile do ", "cmdline"), {}, "do has no completion")
  t.assert_eq(vim.fn.getcompletion("Agentfile ask ", "cmdline"), {}, "ask has no completion")
  t.assert_true(vim.tbl_contains(vim.fn.getcompletion("Agentfile add ", "cmdline"), "diff"), "add completes diff")
  t.assert_true(vim.tbl_contains(vim.fn.getcompletion("Agentfile add ", "cmdline"), "diag"), "add completes diag")
  t.assert_true(vim.tbl_contains(vim.fn.getcompletion("'<,'>Agentfile d", "cmdline"), "do"),
    "a range in the cmdline is skipped")
end)

vim.fn.delete(agentfile.last_chat_path)

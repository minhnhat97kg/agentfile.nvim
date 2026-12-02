-- tests/test_commands.lua
local t = require("tests.minimal_init")
local agentfile = require("agentfile")

agentfile.last_chat_path = "e_cmd_chat.agentfile"
agentfile.setup({})

local REMOVED_COMMANDS = {
  "AgentfileToggle", "AgentfileNew", "AgentfileSessions", "AgentfileBranch", "AgentfileDiag",
  "AgentfileGitDiff", "AgentfileSelection", "AgentfileContext", "AgentfileDiff",
  "AgentfileSend", "AgentfileCancel", "AgentfileApprove", "AgentfileReject", "AgentfileExport",
  "AgentfileMemory",
}

t.run("Only Agentfile, AgentfileAdd and AgentfileStop remain", function()
  local cmds = vim.api.nvim_get_commands({})
  t.assert_true(cmds.Agentfile ~= nil, ":Agentfile exists")
  t.assert_true(cmds.AgentfileAdd ~= nil, ":AgentfileAdd exists")
  t.assert_true(cmds.AgentfileStop ~= nil, ":AgentfileStop exists")
  t.assert_true(cmds.AgentfileUndo ~= nil, ":AgentfileUndo exists")
  t.assert_true(cmds.AgentfileHistory ~= nil, ":AgentfileHistory exists")
  for _, name in ipairs(REMOVED_COMMANDS) do
    t.assert_true(cmds[name] == nil, name .. " is removed")
  end
end)

t.run("Global keymaps: toggle, add and stop only", function()
  t.assert_true(vim.fn.maparg("<leader>at", "n") ~= "", "<leader>at toggles")
  t.assert_true(vim.fn.maparg("<leader>aa", "n") ~= "", "<leader>aa adds current file")
  t.assert_true(vim.fn.maparg("<leader>aa", "v") ~= "", "<leader>aa adds selection")
  t.assert_true(vim.fn.maparg("<leader>ax", "n") ~= "", "<leader>ax stops")
  for _, lhs in ipairs({ "<leader>ab", "<leader>ae", "<leader>af", "<leader>aF", "<leader>ac",
    "<leader>ad", "<leader>ag", "<leader>am", "<leader>as", "<leader>au", "<leader>aD",
    "<leader>ay", "<leader>an" }) do
    t.assert_eq(vim.fn.maparg(lhs, "n"), "", lhs .. " is removed")
  end
end)

t.run("AgentfileAdd with a file path adds it as context", function()
  local src = "e_cmd_src.txt"
  vim.fn.writefile({ "alpha", "beta" }, src)
  vim.cmd("AgentfileAdd " .. src)
  local chat_buf = vim.fn.bufnr(vim.fn.fnamemodify(agentfile.last_chat_path, ":p"))
  local text = table.concat(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false), "\n")
  t.assert_true(text:find("File: `" .. src .. "`", 1, true) ~= nil, "file snippet added")
  t.assert_true(text:find("alpha", 1, true) ~= nil, "file content added")
  vim.fn.delete(src)
end)

t.run("AgentfileAdd dispatches diff, staged diff and diagnostics", function()
  local real_diff, real_diag, real_context = agentfile.add_git_diff, agentfile.add_diagnostics, agentfile.add_context
  local got = {}
  agentfile.add_git_diff = function(staged) got[#got + 1] = { "diff", staged } end
  agentfile.add_diagnostics = function() got[#got + 1] = { "diag" } end
  agentfile.add_context = function(paths) got[#got + 1] = { "context", paths } end

  vim.cmd("AgentfileAdd diff")
  vim.cmd("AgentfileAdd diff staged")
  vim.cmd("AgentfileAdd diag")
  vim.cmd("AgentfileAdd")

  agentfile.add_git_diff, agentfile.add_diagnostics, agentfile.add_context = real_diff, real_diag, real_context
  t.assert_eq(got[1], { "diff", false }, "diff adds unstaged changes")
  t.assert_eq(got[2], { "diff", true }, "diff staged adds staged changes")
  t.assert_eq(got[3], { "diag" }, "diag adds diagnostics")
  t.assert_eq(got[4][1], "context", "no args adds the current file")
  t.assert_eq(got[4][2], nil, "no args passes no paths")
end)

t.run("AgentfileAdd with a visual range adds the selection", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two", "three" })
  vim.cmd("normal! ggVj\27")
  vim.cmd("'<,'>AgentfileAdd")
  local chat_buf = vim.fn.bufnr(vim.fn.fnamemodify(agentfile.last_chat_path, ":p"))
  local text = table.concat(vim.api.nvim_buf_get_lines(chat_buf, 0, -1, false), "\n")
  t.assert_true(text:find("(lines 1-2)", 1, true) ~= nil, "selection range is added")
  t.assert_true(text:find("two", 1, true) ~= nil, "selected text is added")
  t.assert_true(text:find("three", 1, true) == nil, "unselected text is not added")
end)

t.run("AgentfileStop cancels the current buffer", function()
  local real_cancel = agentfile.cancel
  local got = nil
  agentfile.cancel = function(bufnr) got = bufnr end
  vim.cmd("AgentfileStop")
  agentfile.cancel = real_cancel
  t.assert_eq(got, vim.api.nvim_get_current_buf(), "stop cancels the current buffer")
end)

vim.fn.delete(agentfile.last_chat_path)

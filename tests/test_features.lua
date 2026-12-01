-- tests/test_features.lua
local t = require("tests.minimal_init")
local agentfile = require("agentfile")

t.run("Toggle opens and closes chat split", function()
  local initial_wins = #vim.api.nvim_list_wins()
  agentfile.toggle("test_toggle.agentfile")
  t.assert_eq(#vim.api.nvim_list_wins(), initial_wins + 1, "split window opened")

  -- Toggle again to close
  agentfile.toggle("test_toggle.agentfile")
  t.assert_eq(#vim.api.nvim_list_wins(), initial_wins, "split window closed")

  local full = vim.fn.fnamemodify("test_toggle.agentfile", ":p")
  if vim.fn.filereadable(full) == 1 then vim.fn.delete(full) end
end)

t.run("Toggle hides the chat when it is the only window (no E444)", function()
  vim.cmd("only")
  local path = "e444_check_chat.agentfile"
  local bufnr = agentfile.open(path)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "[me]", "unsaved edit" })
  vim.bo[bufnr].modified = true
  t.assert_eq(#vim.api.nvim_list_wins(), 1, "chat is the only window")

  local ok, err = pcall(agentfile.toggle, path)
  t.assert_true(ok, "toggle does not raise: " .. tostring(err))
  t.assert_true(vim.api.nvim_win_get_buf(0) ~= bufnr, "window now shows another buffer")
  t.assert_true(vim.api.nvim_buf_is_valid(bufnr), "chat buffer is kept")
  t.assert_true(vim.bo[bufnr].modified, "unsaved changes are kept")
  t.assert_eq(vim.api.nvim_buf_get_lines(bufnr, 1, 2, false)[1], "unsaved edit", "chat text is kept")

  vim.bo[bufnr].modified = false
  vim.cmd("only")
  vim.api.nvim_buf_delete(bufnr, { force = true })
end)

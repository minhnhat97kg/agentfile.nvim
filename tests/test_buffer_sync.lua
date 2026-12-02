-- File tools must see unsaved buffer changes and keep open buffers in sync,
-- so a model write is never shadowed by the user's next :w.
local t = require("tests.minimal_init")
local tools = require("agentfile.tools")

local function open(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf()
end

local function close(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "clean" })
  vim.bo[buf].modified = false
end

t.run("write_file updates the open buffer and the disk", function()
  local path = "tests/scratch_bufsync_write.txt"
  vim.fn.writefile({ "old line 1", "old line 2" }, path)
  local buf = open(path)

  tools.execute("write_file", { path = path, content = "new 1\nnew 2\nnew 3" }, function(ok, result)
    t.assert_true(ok, "write_file through the buffer succeeded")
  end)

  t.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "new 1", "new 2", "new 3" },
    "open buffer shows the new content")
  t.assert_eq(vim.fn.readfile(path), { "new 1", "new 2", "new 3" }, "disk matches the write")
  t.assert_eq(vim.bo[buf].modified, false, "buffer is saved, not left dirty")

  os.remove(path)
  close(buf)
end)

t.run("read_file sees unsaved buffer changes", function()
  local path = "tests/scratch_bufsync_read.txt"
  vim.fn.writefile({ "disk one", "disk two" }, path)
  local buf = open(path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "disk one", "UNSAVED LINE" })
  t.assert_eq(vim.bo[buf].modified, true, "buffer is dirty before the read")

  tools.execute("read_file", { path = path }, function(ok, text)
    t.assert_true(ok, "read ok")
    t.assert_true(text:find("UNSAVED LINE", 1, true) ~= nil, "reads the buffer, not the disk")
    t.assert_true(text:find("disk two", 1, true) == nil, "stale disk line is absent")
  end)

  os.remove(path)
  close(buf)
end)

t.run("edit_file edits the open buffer, then syncs the disk", function()
  local path = "tests/scratch_bufsync_edit.txt"
  vim.fn.writefile({ "alpha", "beta" }, path)
  local buf = open(path)
  vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "GAMMA" }) -- unsaved change

  tools.execute("edit_file", { path = path, target = "beta", replacement = "X" }, function(ok, result)
    t.assert_eq(ok, false, "target that only exists on disk is refused")
    t.assert_true(result:find("not found", 1, true) ~= nil, "error names the miss")
  end)

  tools.execute("edit_file", { path = path, target = "GAMMA", replacement = "DELTA" }, function(ok)
    t.assert_true(ok, "target that only exists in the buffer is edited")
  end)

  t.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "alpha", "DELTA" },
    "open buffer updated")
  t.assert_eq(vim.fn.readfile(path), { "alpha", "DELTA" }, "disk synced")
  t.assert_eq(vim.bo[buf].modified, false, "buffer saved after the edit")

  os.remove(path)
  close(buf)
end)

t.run("virtual (nofile) buffers do not intercept file writes", function()
  local path = "tests/scratch_bufsync_nofile.txt"
  vim.fn.writefile({ "disk content" }, path)

  local buf = vim.api.nvim_create_buf(true, false)
  vim.bo[buf].buftype = "nofile"
  vim.api.nvim_buf_set_name(buf, vim.fn.fnamemodify(path, ":p"))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "virtual content" })

  tools.execute("write_file", { path = path, content = "written to disk" }, function(ok)
    t.assert_true(ok, "write ok")
  end)

  t.assert_eq(vim.fn.readfile(path), { "written to disk" }, "disk updated")
  t.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "virtual content" },
    "virtual buffer untouched")

  os.remove(path)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

t.run("a file without a loaded buffer still goes straight to disk", function()
  local path = "tests/scratch_bufsync_disk.txt"
  tools.execute("write_file", { path = path, content = "disk only\n" }, function(ok)
    t.assert_true(ok, "write ok")
  end)
  t.assert_eq(vim.fn.readfile(path), { "disk only" }, "content on disk")
  tools.execute("read_file", { path = path }, function(ok, text)
    t.assert_true(ok, "read ok")
    t.assert_true(text:find("disk only", 1, true) ~= nil, "reads from disk")
  end)
  os.remove(path)
end)

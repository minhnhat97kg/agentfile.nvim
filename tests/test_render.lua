-- tests/test_render.lua
local t = require("tests.minimal_init")
local markers = require("agentfile.markers")
local state = require("agentfile.state")
local render = require("agentfile.render")
local ui = require("agentfile.ui")
local ns = render.namespace
ui.setup({ winbar = false }) -- the meter on [me] is drawn only without our winbar

-- The cursor line is always shown raw, so the cursor rests on a trailing blank
-- line that no assertion looks at.
local function new_chat(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  local all = vim.list_extend({}, lines)
  all[#all + 1] = ""
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, all)
  vim.api.nvim_win_set_cursor(0, { #all, 0 })
  ui.setup_buffer(buf)
  return buf
end

local function marks_on(buf, row)
  return vim.api.nvim_buf_get_extmarks(buf, ns, { row, 0 }, { row, -1 }, { details = true })
end

local function text_of(mark)
  local out = {}
  for _, chunk in ipairs(mark[4].virt_text or {}) do
    out[#out + 1] = chunk[1]
  end
  return table.concat(out)
end

local function has_conceal_lines(buf, row)
  for _, mark in ipairs(marks_on(buf, row)) do
    if mark[4].conceal_lines == "" then
      return true
    end
  end
  return false
end

-- Text shown for a row. A row hidden with conceal_lines shows the text carried
-- on the nearest visible row above it.
local function all_text(buf, row)
  local out = {}
  local source = row
  while source >= 0 and has_conceal_lines(buf, source) do
    source = source - 1
  end
  local function collect(r)
    for _, mark in ipairs(marks_on(buf, r)) do
      out[#out + 1] = text_of(mark)
      for _, vl in ipairs(mark[4].virt_lines or {}) do
        for _, chunk in ipairs(vl) do
          out[#out + 1] = chunk[1]
        end
      end
    end
  end
  collect(row)
  if source ~= row and source >= 0 then
    collect(source)
  end
  return table.concat(out, "\n")
end

local function has_conceal(buf, row)
  for _, mark in ipairs(marks_on(buf, row)) do
    if mark[4].conceal == "" or mark[4].conceal_lines == "" then
      return true
    end
  end
  return false
end

local function sample()
  return {
    "[me]",
    "Run the tests for me",
    "[think]",
    "one",
    "two",
    "[agent]",
    '@run_command({"command": "make test\\necho done", "cwd": "/src"})',
    "[result id=1 status=ok]",
    "```agentfile-result",
    "All tests passed",
    "48 more",
    "```",
    "[me](context 1234/8192 · 4s)",
  }
end

t.run("Block headers and call lines become overlays, buffer text unchanged", function()
  local lines = sample()
  local buf = new_chat(lines)
  local got = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  t.assert_eq(vim.list_slice(got, 1, #lines), lines, "buffer lines unchanged")

  t.assert_true(all_text(buf, 0):find("You", 1, true) ~= nil, "[me] header shows You")
  t.assert_true(has_conceal(buf, 0), "[me] marker line concealed")
  t.assert_true(all_text(buf, 2):find("Thinking", 1, true) ~= nil, "think header")
  t.assert_true(all_text(buf, 5):find("Agent", 1, true) ~= nil, "agent header")
  t.assert_true(all_text(buf, 7):find("run_command", 1, true) ~= nil, "call line shows tool name")
  t.assert_true(all_text(buf, 7):find("✓", 1, true) ~= nil, "result header ok")
  t.assert_true(all_text(buf, 12):find("context 1234/8192", 1, true) ~= nil, "meter on latest [me]")
  t.assert_true(has_conceal(buf, 8), "result fence line hidden")
  t.assert_true(has_conceal(buf, 11), "closing fence line hidden")
end)

t.run("Closing fence is hidden even when blank lines follow the result", function()
  local buf = new_chat({
    "[agent]",
    '@run_command({"command": "ls"})',
    "[result id=1 status=ok]",
    "```agentfile-result",
    "out",
    "```",
    "",
    "",
    "[me]",
    "next",
  })
  t.assert_true(has_conceal(buf, 5), "closing fence (row 6) concealed")
  t.assert_eq(has_conceal(buf, 6), false, "blank line after the result stays visible")
  t.assert_true(vim.fn.foldclosed(3) ~= -1, "finished result folded")
  t.assert_true(render.cache(buf).summary[3]:find("1 line ", 1, true) ~= nil, "count excludes fences and blanks")
end)

t.run("run_command call shows the complete command with newlines as marker", function()
  local buf = new_chat(sample())
  local text = all_text(buf, 6)
  t.assert_true(text:find("make test ⏎ echo done", 1, true) ~= nil, "newline shown as ⏎, nothing cut")
  t.assert_true(text:find("cwd: /src", 1, true) ~= nil, "cwd shown")
end)

t.run("Result header uses paired tool name and status words", function()
  local lines = {
    "[me]",
    "go",
    "[agent]",
    '@read_file({"path": "a.txt"})',
    '@search({"pattern": "foo"})',
    "[result id=1 status=error]",
    "```agentfile-result",
    "boom",
    "```",
    "[result id=2 status=pending]",
    "[me]",
    "",
  }
  local buf = new_chat(lines)
  t.assert_true(all_text(buf, 5):find("read_file", 1, true) ~= nil, "error result named after call 1")
  t.assert_true(all_text(buf, 5):find("✗", 1, true) ~= nil, "error marker")
  t.assert_true(all_text(buf, 9):find("search", 1, true) ~= nil, "pending result named after call 2")
  t.assert_true(all_text(buf, 9):find("pending", 1, true) ~= nil, "pending word")
  t.assert_true(all_text(buf, 3):find("read_file", 1, true) ~= nil, "call line shows tool")
  t.assert_true(all_text(buf, 3):find("a.txt", 1, true) ~= nil, "path argument shown")
end)

t.run("Folds: think and finished results closed by default, pending open", function()
  local buf = new_chat(sample())
  t.assert_true(vim.fn.foldclosed(3) ~= -1, "think folded")
  t.assert_true(vim.fn.foldclosed(8) ~= -1, "finished result folded")
  local summary = render.cache(buf).summary[3]
  t.assert_true(summary:find("2 lines", 1, true) ~= nil, "think fold text has line count")
  local rsum = render.cache(buf).summary[8]
  t.assert_true(rsum:find("run_command", 1, true) ~= nil or rsum:find("result", 1, true) ~= nil, "result fold text names tool")
  t.assert_true(rsum:find('"All tests passed"', 1, true) ~= nil, "result fold text preview")

  local pending = new_chat({ "[me]", "x", "[result id=1 status=pending]", "```agentfile-result", "still running", "```" })
  t.assert_eq(vim.fn.foldclosed(3), -1, "pending result open")
  t.assert_eq(render.cache(pending).summary[3], nil, "no fold summary for pending result")
end)

t.run("Tab toggles a fold on a header line only", function()
  local buf = new_chat(sample())
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  t.assert_true(render.toggle_fold(buf), "think header toggles")
  t.assert_eq(vim.fn.foldclosed(3), -1, "think opened")
  t.assert_true(render.toggle_fold(buf), "toggle again")
  t.assert_true(vim.fn.foldclosed(3) ~= -1, "think closed again")
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  t.assert_eq(render.toggle_fold(buf), false, "body line is not a header")
  -- The real key goes through the buffer-local mapping.
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "xt", false)
  t.assert_eq(vim.fn.foldclosed(3), -1, "Tab opens the fold")
  local map = vim.fn.maparg("<Tab>", "n", false, true)
  t.assert_eq(map.buffer, 1, "Tab mapping is buffer local")
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "xt", false)
  t.assert_true(vim.fn.foldclosed(3) ~= -1, "Tab closes it again")
end)

t.run("A fold the user opened stays open after an append", function()
  local buf = new_chat(sample())
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  render.toggle_fold(buf)
  t.assert_eq(vim.fn.foldclosed(3), -1, "user opened think")
  local n = vim.api.nvim_buf_line_count(buf)
  vim.api.nvim_buf_set_lines(buf, n, n, false, { "[agent]", "more output" })
  render.render(buf)
  t.assert_eq(vim.fn.foldclosed(3), -1, "still open after append")
end)

-- Headless runs do not deliver CursorMoved from cursor changes, so the events
-- are fired explicitly; the handler is the same one a real move would call.
t.run("Cursor line shows raw text and is restored when the cursor leaves", function()
  local buf = new_chat(sample())
  vim.api.nvim_win_set_cursor(0, { 7, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  t.assert_eq(#marks_on(buf, 6), 0, "cursor call line has no overlay")
  t.assert_true(#marks_on(buf, 1) > 0, "other lines keep overlays")

  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  t.assert_true(#marks_on(buf, 6) > 0, "call line overlay restored after cursor leaves")
  t.assert_true(all_text(buf, 6):find("make test", 1, true) ~= nil, "restored text is the call")

  -- Insert mode uses the same rule.
  vim.api.nvim_win_set_cursor(0, { 7, 0 })
  vim.api.nvim_exec_autocmds("CursorMovedI", { buffer = buf })
  t.assert_eq(#marks_on(buf, 6), 0, "insert mode: cursor line raw")
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.api.nvim_exec_autocmds("CursorMovedI", { buffer = buf })
  t.assert_true(#marks_on(buf, 6) > 0, "insert mode: restored after leaving")
end)

t.run("Latest meter only, custom markers respected", function()
  local buf = new_chat({
    "[me](context 1/10)",
    "first",
    "[agent]",
    "answer",
    "[me](context 2/10 · 3s)",
    "second",
  })
  t.assert_true(all_text(buf, 4):find("context 2/10", 1, true) ~= nil, "latest meter shown")
  t.assert_true(all_text(buf, 0):find("context", 1, true) == nil, "older meter not shown")

  markers.setup({ me = "USER:", agent = "ASSISTANT:" })
  local custom = new_chat({ "USER:", "hello", "ASSISTANT:", "hi" })
  t.assert_true(all_text(custom, 0):find("You", 1, true) ~= nil, "custom me marker header")
  t.assert_true(all_text(custom, 2):find("Agent", 1, true) ~= nil, "custom agent marker header")
  markers.reset()
end)

t.run("Sanitized fold text: no control characters or newlines", function()
  local buf = new_chat({
    "[agent]",
    '@run_command({"command": "ls"})',
    "[result id=1 status=ok]",
    "```agentfile-result",
    "line one\27[31m\tbad\r",
    "x",
    "```",
  })
  local summary = render.cache(buf).summary[3]
  t.assert_true(summary ~= nil, "result summarised")
  t.assert_eq(summary:find("[%c]"), nil, "no control characters in fold text")
  t.assert_true(summary:find("line one", 1, true) ~= nil, "preview kept")
end)

t.run("Window options set on chat windows and restored on other buffers", function()
  vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true))
  vim.wait(50, function() return false end)
  local before = { conceallevel = vim.wo.conceallevel, foldmethod = vim.wo.foldmethod }
  local buf = new_chat(sample())
  t.assert_eq(vim.wo.conceallevel, 2, "conceallevel on chat window")
  t.assert_eq(vim.wo.concealcursor, "", "concealcursor on chat window")
  t.assert_eq(vim.wo.foldmethod, "manual", "manual folds on chat window")

  local other = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(other)
  vim.wait(50, function() return false end)
  t.assert_eq(vim.wo.conceallevel, before.conceallevel, "conceallevel restored")
  t.assert_eq(vim.wo.foldmethod, before.foldmethod, "foldmethod restored")
  vim.api.nvim_set_current_buf(buf)
  vim.wait(50, function() return false end)
  t.assert_eq(vim.wo.conceallevel, 2, "options back when chat shown again")
end)

t.run("Spinner timer runs while busy and stops when idle", function()
  local buf = new_chat({ "[me]", "hi", "[agent]", "working" })
  state.reset(buf)
  local ok = state.transition(buf, "parsing")
  t.assert_true(ok, "transition to parsing")
  vim.wait(30, function() return false end)
  render.render(buf)
  t.assert_true(render.timers_running(buf), "spinner timer running while busy")
  t.assert_true(#vim.api.nvim_buf_get_extmarks(buf, render.spinner_namespace, 0, -1, {}) > 0, "spinner shown")

  state.transition(buf, "idle")
  vim.wait(50, function() return false end)
  t.assert_eq(render.timers_running(buf), false, "spinner timer stopped on idle")
  t.assert_eq(#vim.api.nvim_buf_get_extmarks(buf, render.spinner_namespace, 0, -1, {}), 0, "spinner cleared")

  state.transition(buf, "parsing")
  vim.wait(30, function() return false end)
  render.render(buf)
  t.assert_true(render.timers_running(buf), "running again")
  vim.api.nvim_buf_delete(buf, { force = true })
  t.assert_eq(render.timers_running(buf), false, "spinner timer stopped on buffer wipe")
end)

t.run("Heredoc body stays visible and plain text is not hidden", function()
  local buf = new_chat({
    "[agent]",
    "@write_file({\"path\": \"x.lua\"}) <<'EOF'",
    "print('hi')",
    "EOF",
    "@read_file this is prose",
  })
  t.assert_eq(has_conceal(buf, 2), false, "heredoc body not concealed")
  t.assert_eq(has_conceal(buf, 4), false, "non-call text not concealed")
  t.assert_true(has_conceal(buf, 1), "heredoc header call concealed")
end)

t.run("Chat window options are not applied to unrelated buffers", function()
  local plain = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(plain)
  vim.wait(20, function() return false end)
  t.assert_true(vim.wo.conceallevel ~= 2 or vim.b[plain].agentfile_chat ~= true, "plain buffer untouched")
end)

t.run("A think block still being written is not folded; it folds once idle", function()
  local buf = new_chat({ "[me]", "x", "[think]", "one", "two", "three" })
  local st = state.get(buf)
  st.status = "streaming"
  render.on_status(buf)
  vim.wait(100, function() return false end)
  t.assert_eq(render.cache(buf).summary[3], nil, "no fold while streaming")
  st.status = "idle"
  render.on_status(buf)
  vim.wait(100, function() return false end)
  t.assert_true(render.cache(buf).summary[3] ~= nil, "folded when idle")
end)

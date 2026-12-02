-- lua/agentfile/render.lua
-- Display layer for chat buffers: extmark overlays, conceal, manual folds and
-- the busy spinner. Buffer text is never changed here, and nothing in this file
-- is read by parsing, sending, approval or any security check.
local parser = require("agentfile.parser")
local state = require("agentfile.state")

local M = {}

local uv = vim.uv or vim.loop
local ns = vim.api.nvim_create_namespace("agentfile_render")
local ns_spin = vim.api.nvim_create_namespace("agentfile_render_spinner")
local group = vim.api.nvim_create_augroup("AgentfileRender", { clear = true })

local DEBOUNCE_MS = 30
local SPIN_MS = 80
local FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local BUSY = { parsing = true, streaming = true, tools_running = true }
local BUSY_LABEL = { parsing = "thinking", streaming = "generating", tools_running = "running tool" }

local DOT = "●"
local CIRCLE = "○"
local FOLDED = "▸"
local OPEN = "▾"
local CHECK = "✓"
local CROSS = "✗"
local HINT = "Ask anything · @ file · ⏎ send · g? keys"
local HINT_SHORT = "Ask anything · g? keys"
local FOLDTEXT = "v:lua.require'agentfile.render'.foldtext()"
-- conceal_lines (0.11+) removes a whole line, screen rows included.
local CONCEAL_LINES = vim.fn.has("nvim-0.11") == 1

local WIN_KEYS = {
  "conceallevel", "concealcursor", "foldmethod", "foldenable", "foldtext", "foldlevel", "fillchars",
  "linebreak", "breakindent", "breakindentopt",
  "number", "relativenumber", "signcolumn", "list", "spell", "colorcolumn", "winhighlight",
}

local HIGHLIGHTS = {
  AgentfileDotUser = { link = "DiagnosticInfo" },
  AgentfileDotAgent = { link = "Keyword" },
  AgentfileDotMuted = { link = "Comment" },
  AgentfileDotPending = { link = "DiagnosticWarn" },
  AgentfileDotOk = { link = "DiagnosticOk" },
  AgentfileDotError = { link = "DiagnosticError" },
  AgentfileToolName = { link = "Function" },
  AgentfileMuted = { link = "Comment" },
  AgentfileUser = { link = "CursorLine" }, -- background of your messages
  AgentfileFold = { link = "Comment" },
  AgentfileLabel = { bold = true },
  AgentfileSpinner = { link = "DiagnosticInfo" },
}

-- Dot colour per block kind, and label text.
local KIND_DOT = {
  system = "AgentfileDotMuted",
  me = "AgentfileDotUser",
  think = "AgentfileDotMuted",
  agent = "AgentfileDotAgent",
  ask = "AgentfileDotPending",
  reset = "AgentfileDotMuted",
  error = "AgentfileDotError",
  done = "AgentfileDotOk",
  context = "AgentfileDotMuted",
}
local KIND_LABEL = {
  system = "System",
  me = "You",
  agent = "Agent",
  ask = "Ask",
  reset = "Reset",
  error = "Error",
  done = "Done",
  context = "Context",
}

-- Result status: the word shown after the tool name, and its dot colour.
local RESULT = {
  ok = { word = CHECK, hl = "AgentfileDotOk" },
  error = { word = CROSS, hl = "AgentfileDotError" },
  pending = { word = "pending", hl = "AgentfileDotPending" },
  rejected = { word = "rejected", hl = "AgentfileDotMuted" },
}
local FINISHED = { ok = true, error = true, rejected = true }

-- Per buffer: { cache, timer, spin, skip, attached }
local bufs = {}
-- Per window: { buf, key } for the folds currently created in that window.
local win_folds = {}
-- Per window: original window options, restored when it shows another buffer.
local saved_opts = {}

function M.define_highlights()
  for name, spec in pairs(HIGHLIGHTS) do
    spec.default = true
    pcall(vim.api.nvim_set_hl, 0, name, spec)
  end
end

M.define_highlights()

--- Strip control characters and turn newlines into a visible marker, so model
--- text can never break a virtual line or a fold text.
---@param s any
---@return string
local function clean(s)
  s = tostring(s or ""):gsub("\r\n?", "\n"):gsub("\n", " ⏎ ")
  return (s:gsub("\194[\128-\159]", ""):gsub("%c", " "))
end

--- Split text into display-width chunks, so long text is never cut off. The
--- first chunk may be narrower (it shares its row with a prefix).
---@param text string
---@param width number
---@param first_width? number
---@return string[]
local function wrap_text(text, width, first_width)
  local out = {}
  local cur, widths, cur_w = {}, {}, 0
  local limit = first_width or width
  -- Break after the last space of the row when there is one, so words stay
  -- whole; a word longer than a row is broken by character.
  local function flush(keep_from)
    local text_out = table.concat(cur, "", 1, keep_from or #cur)
    out[#out + 1] = text_out
    local rest, rest_w = {}, 0
    for k = (keep_from or #cur) + 1, #cur do
      rest[#rest + 1] = cur[k]
      rest_w = rest_w + widths[k]
    end
    cur, widths, cur_w = rest, {}, rest_w
    for k = 1, #rest do
      widths[k] = vim.fn.strdisplaywidth(rest[k])
    end
    limit = width
  end
  for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
    local w = vim.fn.strdisplaywidth(ch)
    if cur_w + w > limit and cur_w > 0 then
      local space = nil
      for k = #cur, 1, -1 do
        if cur[k] == " " then
          space = k
          break
        end
      end
      if space and space > 1 and space < #cur then
        flush(space)
      else
        flush(nil)
      end
    end
    cur[#cur + 1] = ch
    widths[#widths + 1] = w
    cur_w = cur_w + w
  end
  out[#out + 1] = table.concat(cur)
  return out
end

local function short(s, max)
  if vim.fn.strchars(s) <= max then
    return s
  end
  return vim.fn.strcharpart(s, 0, max - 1) .. "…"
end

--- Last non-blank line in (start, stop]; `start` when there is none.
local function last_content_line(lines, start, stop)
  for r = stop, start + 1, -1 do
    if lines[r] and lines[r]:find("%S") then
      return r
    end
  end
  return start
end

--- A call whose arguments did not decode must stay raw: showing only the name
--- would hide text that the parser would still read.
local function call_renderable(call)
  local raw = call.raw or ""
  if raw:find("(heredoc)", 1, true) then
    return true
  end
  local inner = raw:match("%((.*)%)$")
  if inner and inner:find("%S") and next(call.args or {}) == nil then
    return false
  end
  return true
end

--- The argument text shown after a tool name. run_command shows the whole
--- command (newlines as ⏎) plus cwd, env and stdin when present.
local function call_text(call)
  local args = call.args or {}
  if call.name == "run_command" then
    local heredoc = (call.raw or ""):find("(heredoc)", 1, true) ~= nil
    local parts = {}
    if heredoc then
      parts[1] = "(heredoc body below)"
    else
      parts[1] = clean(args.command == nil and "(no command)" or args.command)
    end
    local extra = {}
    if type(args.cwd) == "string" and args.cwd ~= "" then
      extra[#extra + 1] = "cwd: " .. clean(args.cwd)
    end
    if type(args.env) == "table" and next(args.env) ~= nil then
      local keys = {}
      for k in pairs(args.env) do
        keys[#keys + 1] = k
      end
      table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
      local env = {}
      for _, k in ipairs(keys) do
        env[#env + 1] = clean(k) .. "=" .. clean(args.env[k])
      end
      extra[#extra + 1] = "env: " .. table.concat(env, " ")
    end
    if args.stdin ~= nil and args.stdin ~= "" then
      extra[#extra + 1] = "stdin: " .. clean(args.stdin)
    end
    if #extra > 0 then
      parts[#parts + 1] = "(" .. table.concat(extra, "; ") .. ")"
    end
    return table.concat(parts, "  ")
  end

  local value = args.path or args.pattern or args.query or args.value or args.command
  if value == nil then
    return ""
  end
  return clean(value)
end

--- Width of the window showing the buffer (80 when none is shown).
---@param bufnr number
---@return number
local function text_width(bufnr)
  local win = vim.fn.bufwinid(bufnr)
  return win > 0 and vim.api.nvim_win_get_width(win) or 80
end

--- Build all decorations for the current buffer text. Parses once per call.
---@param bufnr number
---@return table # { tick, rows, folds, headers, summary, hidden, fold_key, active_row }
local function build(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local _, end_fm = parser.parse_frontmatter(lines)
  local blocks = parser.parse_blocks(lines, end_fm + 1)
  local tool_pairs = parser.pair_tools_and_results(blocks)

  local names, call_at = {}, {}
  for _, p in ipairs(tool_pairs) do
    names[p.id] = p.tool.name
    if p.line then
      call_at[p.line] = p
    end
  end

  local status = state.get(bufnr).status
  local width = text_width(bufnr)
  local wrap_width = math.max(20, width - 6)

  local cache = {
    tick = vim.api.nvim_buf_get_changedtick(bufnr),
    width = width,
    rows = {},
    folds = {},
    headers = {},
    summary = {},
    summary_chunks = {},
    hidden = {},
    fold_key = "",
    active_row = nil,
    -- Call rows hidden with conceal_lines: owner row -> visible anchor row.
    anchor_of = {},
    -- Anchor row -> { { owner = row, opts = extmark opts } } drawn below it.
    carry = {},
  }
  local rows = cache.rows

  -- `keep`: also drawn on the cursor row, which otherwise shows raw text.
  local function add(row, col, opts, keep)
    local list = rows[row]
    if not list then
      list = {}
      rows[row] = list
    end
    list[#list + 1] = { col = col, opts = opts, keep = keep }
  end

  local function line_count_text(n)
    return n == 1 and "1 line" or (n .. " lines")
  end

  --- Fold text of a block: highlighted chunks, and the same text plain.
  local function set_summary(row1, chunks)
    local plain = {}
    for i, c in ipairs(chunks) do plain[i] = c[1] end
    cache.summary_chunks[row1] = chunks
    cache.summary[row1] = table.concat(plain)
  end

  --- Text after a prefix, wrapped to the window width so that no segment is
  --- wider than a screen row. Returns the segments; the first one shares its
  --- row with the prefix, the rest are indented below.
  local function wrap_after(prefix, text, indent)
    local pw = 0
    for _, chunk in ipairs(prefix) do
      pw = pw + vim.fn.strdisplaywidth(chunk[1])
    end
    local iw = vim.fn.strdisplaywidth(indent)
    return wrap_text(text, math.max(10, wrap_width - iw), math.max(10, wrap_width - pw))
  end

  --- Inline text on `row` (prefix + first segment); the rest goes below.
  local function add_wrapped(row, prefix, text, hl, indent)
    local segs = wrap_after(prefix, text, indent)
    local first = vim.list_extend({}, prefix)
    first[#first + 1] = { segs[1], hl }
    local opts = { virt_text = first, virt_text_pos = "inline" }
    if #segs > 1 then
      local below = {}
      for i = 2, #segs do
        below[#below + 1] = { { indent .. segs[i], hl } }
      end
      opts.virt_lines = below
    end
    add(row, 0, opts)
  end

  --- Virtual lines for a call hidden with conceal_lines: the call text is
  --- drawn below its nearest visible row (conceal_lines hides virt_lines too).
  local function below_lines(prefix, text, indent)
    local segs = wrap_after(prefix, text, indent)
    local head = vim.list_extend({}, prefix)
    head[#head + 1] = { segs[1] }
    local out = { head }
    for k = 2, #segs do
      out[#out + 1] = { { indent .. segs[k] } }
    end
    return out
  end

  -- Call lines are placed after the blocks are read: whether a row can be
  -- hidden with conceal_lines depends on the rows above it.
  local pending_calls = {}
  local function add_call(row1, p)
    local line = lines[row1] or ""
    local heredoc = (p.tool.raw or ""):find("(heredoc)", 1, true) ~= nil
    local col_end = #line
    if not heredoc then
      col_end = #(line:match("^%s*")) + #p.tool.raw
    end
    local result_status = p.result and RESULT[p.result.status]
    local dot_hl = result_status and result_status.hl or "AgentfileDotPending"
    local prefix = { { "  " }, { DOT .. " ", dot_hl }, { p.tool.name, "AgentfileToolName" } }
    local arg = call_text(p.tool)
    pending_calls[#pending_calls + 1] = {
      row = row1 - 1,
      line = line,
      full = col_end == #line,
      col_end = col_end,
      prefix = prefix,
      text = arg ~= "" and ("  " .. arg) or "",
    }
  end

  local last_user = nil
  -- Rows hidden with conceal_lines (0.11+): they take no screen row at all.
  local hidden_rows = {}
  for _, b in ipairs(blocks) do
    local hrow = b.start_line - 1
    local hline = lines[b.start_line] or ""
    local kind = b.kind
    local body_from = b.start_line + 1
    local body_to = b.end_line

    -- Result fences are hidden: concealed, so the rows stay but show no text.
    -- The closing fence is the first line equal to the opening one, as in the
    -- parser; trailing blank lines are absorbed into end_line, so it is not used.
    local function hide_fence(r1)
      local fline = lines[r1] or ""
      cache.hidden[r1] = true
      if CONCEAL_LINES then
        hidden_rows[r1 - 1] = true
        add(r1 - 1, 0, { end_row = r1 - 1, end_col = #fline, conceal_lines = "" })
      else
        add(r1 - 1, 0, { end_row = r1 - 1, end_col = #fline, conceal = "" })
      end
    end
    if kind == "result" and b.result_fence then
      hide_fence(b.start_line + 1)
      body_from = b.start_line + 2
      if b.result_closed then
        for r = b.start_line + 2, b.end_line do
          if lines[r] == b.result_fence then
            hide_fence(r)
            body_to = r - 1
            break
          end
        end
      end
    end

    -- Marker lines are replaced by the header overlay below.
    add(hrow, 0, { end_row = hrow, end_col = #hline, conceal = "" })

    local head, text
    if kind == "result" then
      local name = names[b.id] or "result"
      local rs_status = RESULT[b.status] or { hl = "AgentfileDotMuted" }
      local finished = FINISHED[b.status] == true
      local fold_end = finished and last_content_line(lines, b.start_line, b.end_line) or b.start_line
      local foldable = fold_end > b.start_line
      head = {}
      if foldable then
        head[#head + 1] = { OPEN .. " ", "AgentfileMuted" }
      end
      head[#head + 1] = { DOT .. " ", rs_status.hl }
      head[#head + 1] = { name, "AgentfileToolName" }
      if rs_status.word then
        head[#head + 1] = { " " .. rs_status.word, rs_status.hl }
      end
      add(hrow, 0, { virt_text = head, virt_text_pos = "inline" })

      if foldable then
        local count, preview = 0, ""
        for r = b.start_line + 1, fold_end do
          if not cache.hidden[r] then
            count = count + 1
          end
        end
        for r = body_from, body_to do
          if preview == "" and not cache.hidden[r] and (lines[r] or ""):find("%S") then
            preview = short(clean(lines[r]):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""), 60)
          end
        end
        local chunks = {
          { FOLDED .. " ", "AgentfileFold" },
          { DOT .. " ", rs_status.hl },
          { name, "AgentfileToolName" },
        }
        if rs_status.word then
          chunks[#chunks + 1] = { " " .. rs_status.word, rs_status.hl }
        end
        local tail = " · " .. line_count_text(count)
        if preview ~= "" then
          tail = tail .. ' · "' .. preview .. '"'
        end
        chunks[#chunks + 1] = { tail, "AgentfileFold" }
        set_summary(b.start_line, chunks)
        cache.folds[#cache.folds + 1] = { start = b.start_line, stop = fold_end }
        cache.headers[b.start_line] = true
      end
    elseif kind == "think" then
      local fold_end = last_content_line(lines, b.start_line, b.end_line)
      -- The block still being written stays open: folding it mid-stream would
      -- hide its text and leave the newest line bare below the fold.
      local live = BUSY[status] and b == blocks[#blocks]
      local foldable = fold_end > b.start_line and not live
      head = {}
      if foldable then
        head[#head + 1] = { OPEN .. " ", "AgentfileMuted" }
      end
      head[#head + 1] = { CIRCLE .. " ", KIND_DOT.think }
      head[#head + 1] = { "Thinking", "AgentfileMuted" }
      add(hrow, 0, { virt_text = head, virt_text_pos = "inline" })

      if foldable then
        local count = 0
        for r = b.start_line + 1, fold_end do
          if not cache.hidden[r] then
            count = count + 1
          end
        end
        set_summary(b.start_line, {
          { FOLDED .. " " .. CIRCLE .. " Thinking · " .. line_count_text(count), "AgentfileFold" },
        })
        cache.folds[#cache.folds + 1] = { start = b.start_line, stop = fold_end }
        cache.headers[b.start_line] = true
      end
    else
      head = { { DOT .. " ", KIND_DOT[kind] or "AgentfileDotMuted" }, { KIND_LABEL[kind] or kind, "AgentfileLabel" } }
      text = kind == "ask" and clean(b.ask_text or "") or ""
      if text ~= "" then
        add_wrapped(hrow, head, "  " .. text, nil)
      else
        add(hrow, 0, { virt_text = head, virt_text_pos = "inline" })
      end
    end

    -- Body: indent every non-empty line; tool calls get their own overlay.
    for r = body_from, body_to do
      if not cache.hidden[r] and (lines[r] or ""):find("%S") then
        if kind == "think" then
          add(r - 1, 0, { end_row = r - 1, end_col = #lines[r], hl_group = "AgentfileMuted" })
        end
        local p = call_at[r]
        if p and call_renderable(p.tool) then
          add_call(r, p)
        else
          add(r - 1, 0, { virt_text = { { "  " } }, virt_text_pos = "inline" })
        end
      end
    end

    if kind == "me" then
      last_user = b
      for r = b.start_line, last_content_line(lines, b.start_line, b.end_line) do
        add(r - 1, 0, { line_hl_group = "AgentfileUser" }, true)
      end
    end
  end

  -- Tool calls. A call is hidden with conceal_lines (0.11+) when a visible row
  -- above it can carry its text. Otherwise its raw text is concealed (the first
  -- segment stays on the row); on 0.10 a call wider than the window stays raw,
  -- because concealed text still takes screen rows and would leave blank rows.
  for _, pc in ipairs(pending_calls) do
    local anchor = nil
    if CONCEAL_LINES and pc.full then
      local a = pc.row - 1
      while a >= 0 and hidden_rows[a] do
        a = a - 1
      end
      if a >= 0 then
        anchor = a
      end
    end
    if anchor then
      hidden_rows[pc.row] = true
      add(pc.row, 0, { end_row = pc.row, end_col = #pc.line, conceal_lines = "" })
      cache.anchor_of[pc.row] = anchor
      cache.carry[anchor] = cache.carry[anchor] or {}
      table.insert(cache.carry[anchor], {
        owner = pc.row,
        opts = { virt_lines = below_lines(pc.prefix, pc.text, "    ") },
      })
    elseif not (pc.full and not CONCEAL_LINES and vim.fn.strdisplaywidth(pc.line) > width) then
      add(pc.row, 0, { end_row = pc.row, end_col = pc.col_end, conceal = "" })
      add_wrapped(pc.row, pc.prefix, pc.text, nil, "    ")
    end
  end

  -- An empty prompt says what can be done there.
  local tail_block = blocks[#blocks]
  if tail_block and tail_block.kind == "me" and not BUSY[status] and status ~= "awaiting_approval"
    and last_content_line(lines, tail_block.start_line, tail_block.end_line) == tail_block.start_line
    and lines[tail_block.start_line + 1] then
    add(tail_block.start_line, 0, {
      virt_text = { { "  " .. (width < 46 and HINT_SHORT or HINT), "AgentfileMuted" } },
      virt_text_pos = "overlay",
    }, true)
  end

  -- Context meter: the latest [me] line carries a "(context ...)" suffix. The
  -- winbar already shows it, so it is drawn only without our winbar.
  if last_user and not require("agentfile.ui").has_winbar(bufnr) then
    local line = lines[last_user.start_line] or ""
    local inner = line:match("%(context%s+([^%)]*)%)%s*$") or line:match("%[context%s+([^%]]*)%]%s*$")
    if inner then
      add(last_user.start_line - 1, 0, {
        virt_text = { { "context " .. clean(inner), "AgentfileMuted" } },
        virt_text_pos = "right_align",
      })
    end
  end

  local last = blocks[#blocks]
  if last and BUSY[status] then
    cache.active_row = last.start_line - 1
  end

  local keys = {}
  for i, f in ipairs(cache.folds) do
    keys[i] = f.start .. "-" .. f.stop
  end
  cache.fold_key = table.concat(keys, ",")
  return cache
end

local function set_mark(bufnr, row, m)
  pcall(vim.api.nvim_buf_set_extmark, bufnr, ns, row, m.col, m.opts)
end

--- Marks of one row. The cursor row shows no overlay; text carried below it
--- from a hidden call row is kept, except for the cursor's own call row.
local function apply_row(bufnr, cache, row, skip)
  for _, m in ipairs(cache.rows[row] or {}) do
    if row ~= skip or m.keep then
      set_mark(bufnr, row, m)
    end
  end
  for _, c in ipairs(cache.carry[row] or {}) do
    if c.owner ~= skip then
      pcall(vim.api.nvim_buf_set_extmark, bufnr, ns, row, 0, c.opts)
    end
  end
end

local function apply_all(bufnr, cache, skip)
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  local rows = {}
  for row in pairs(cache.rows) do
    rows[row] = true
  end
  for row in pairs(cache.carry) do
    rows[row] = true
  end
  for row in pairs(rows) do
    apply_row(bufnr, cache, row, skip)
  end
end

local function apply_rows(bufnr, cache, rowset, skip)
  local set = {}
  for row in pairs(rowset) do
    set[row] = true
    if cache.anchor_of[row] then
      set[cache.anchor_of[row]] = true
    end
  end
  for row in pairs(set) do
    vim.api.nvim_buf_clear_namespace(bufnr, ns, row, row + 1)
    apply_row(bufnr, cache, row, skip)
  end
end

local function cursor_row(bufnr)
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(win) ~= bufnr then
    return nil
  end
  return vim.api.nvim_win_get_cursor(win)[1] - 1
end

local function stop_spinner(bufnr, st)
  if st.spin then
    if st.spin.timer then
      pcall(function()
        st.spin.timer:stop()
        st.spin.timer:close()
      end)
    end
    st.spin = nil
  end
  pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns_spin, 0, -1)
end

local function put_spinner(bufnr, st)
  local cache = st.cache
  if not st.spin or not cache or not cache.active_row then
    return
  end
  local frame = FRAMES[st.spin.frame] or FRAMES[1]
  local label = BUSY_LABEL[state.get(bufnr).status] or "working"
  local started = state.get(bufnr).turn_started_at
  if started then
    label = string.format("%s %ds", label, math.max(0, math.floor((uv.now() - started) / 1000)))
  end
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, bufnr, ns_spin, cache.active_row, 0, {
    id = st.spin.id,
    virt_text = { { frame .. " " .. label, "AgentfileSpinner" } },
    virt_text_pos = "right_align",
  })
  if ok then
    st.spin.id = id
  end
end

local function tick_spinner(bufnr)
  local st = bufs[bufnr]
  if not st or not st.spin then
    return
  end
  if not BUSY[state.get(bufnr).status] then
    stop_spinner(bufnr, st)
    return
  end
  st.spin.frame = st.spin.frame % #FRAMES + 1
  put_spinner(bufnr, st)
  pcall(vim.cmd, "redraw")
end

--- Start the spinner while busy, stop it otherwise. Idempotent.
---@param bufnr number
function M.ensure_spinner(bufnr)
  local st = bufs[bufnr]
  if not st then
    return
  end
  local wanted = BUSY[state.get(bufnr).status] == true
  if wanted and not st.spin then
    local timer = uv.new_timer()
    st.spin = { timer = timer, frame = 0 }
    timer:start(0, SPIN_MS, vim.schedule_wrap(function() tick_spinner(bufnr) end))
    put_spinner(bufnr, st)
  elseif not wanted and st.spin then
    stop_spinner(bufnr, st)
  end
end

local function schedule(bufnr)
  local st = bufs[bufnr]
  if not st then
    return
  end
  if not st.timer then
    st.timer = uv.new_timer()
  end
  -- Throttle, not debounce: steady streaming must not postpone drawing.
  if st.timer:is_active() then
    return
  end
  st.timer:start(DEBOUNCE_MS, 0, vim.schedule_wrap(function() M.render(bufnr) end))
end

--- Recreate the manual folds of one window when the fold layout changed. Folds
--- the user opened stay open. Closed folds are never reopened by us.
local function sync_folds(win, bufnr, cache)
  local ws = win_folds[win]
  if ws and ws.buf == bufnr and ws.key == cache.fold_key then
    return
  end
  local keep_open = ws ~= nil and ws.buf == bufnr
  vim.api.nvim_win_call(win, function()
    local open = {}
    if keep_open then
      for _, f in ipairs(cache.folds) do
        if vim.fn.foldlevel(f.start) > 0 and vim.fn.foldclosed(f.start) == -1 then
          open[f.start] = true
        end
      end
    end
    pcall(vim.cmd, "silent! normal! zE")
    for _, f in ipairs(cache.folds) do
      pcall(vim.cmd, f.start .. "," .. f.stop .. "fold")
      if open[f.start] then
        pcall(vim.cmd, f.start .. "foldopen")
      end
    end
  end)
  win_folds[win] = { buf = bufnr, key = cache.fold_key }
end

--- Full refresh of decorations and folds. Parses only when the text changed.
---@param bufnr number
function M.render(bufnr)
  local st = bufs[bufnr]
  if not st or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if not st.cache or st.cache.tick ~= vim.api.nvim_buf_get_changedtick(bufnr)
    or st.cache.width ~= text_width(bufnr) then
    st.cache = build(bufnr)
  end
  st.skip = cursor_row(bufnr)
  apply_all(bufnr, st.cache, st.skip)
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    sync_folds(win, bufnr, st.cache)
  end
  put_spinner(bufnr, st)
  M.ensure_spinner(bufnr)
end

local function on_cursor(bufnr)
  local st = bufs[bufnr]
  if not st then
    return
  end
  local row = cursor_row(bufnr)
  if row == st.skip then
    return
  end
  local old = st.skip
  st.skip = row
  if st.cache and st.cache.tick == vim.api.nvim_buf_get_changedtick(bufnr) then
    local rowset = {}
    if old then rowset[old] = true end
    if row then rowset[row] = true end
    apply_rows(bufnr, st.cache, rowset, row)
  else
    schedule(bufnr)
  end
end

local function on_text(bufnr)
  local st = bufs[bufnr]
  if not st then
    return
  end
  -- The line being edited shows raw text at once; the rest waits for the debounce.
  local row = cursor_row(bufnr)
  if row then
    pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns, row, row + 1)
  end
  st.skip = row
  schedule(bufnr)
end

--- Fold text for a folded block. Evaluated by Vim on redraw.
---@return string|table
function M.foldtext()
  local ok, text = pcall(function()
    local buf = vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win())
    local st = bufs[buf]
    local row = vim.v.foldstart
    local chunks = st and st.cache and st.cache.summary_chunks[row]
    if not chunks then
      return FOLDED .. " …"
    end
    if st.spin and st.cache.active_row == row - 1 then
      chunks = vim.list_extend({}, chunks)
      chunks[#chunks + 1] = { "  " .. (FRAMES[st.spin.frame] or FRAMES[1]), "AgentfileSpinner" }
    end
    return chunks
  end)
  return ok and text or ""
end

--- Toggle the fold of the block whose header is on the cursor line. Returns
--- false when the cursor is not on a foldable header.
---@param bufnr? number
---@return boolean
function M.toggle_fold(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local st = bufs[bufnr]
  if not st or not st.cache then
    return false
  end
  local row1 = vim.api.nvim_win_get_cursor(0)[1]
  if not st.cache.headers[row1] or vim.fn.foldlevel(row1) == 0 then
    return false
  end
  vim.cmd("normal! za")
  return true
end

--- fillchars with its fold and eob entries replaced by a space; the rest is kept.
---@param value string
---@return string
local function fold_fillchars(value)
  local out = {}
  for item in (value or ""):gmatch("[^,]+") do
    if not item:match("^fold:") and not item:match("^eob:") then out[#out + 1] = item end
  end
  vim.list_extend(out, { "fold: ", "eob: " })
  return table.concat(out, ",")
end

--- Windows showing a chat buffer get the chat options; others get theirs back.
function M.sync_windows()
  local alive = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    alive[win] = true
    local buf = vim.api.nvim_win_get_buf(win)
    local chat = vim.b[buf].agentfile_chat == true
    if chat then
      if not saved_opts[win] then
        local orig = {}
        -- A split of a chat window inherits the chat options; take the real
        -- originals from the window it was split from.
        local inherited = nil
        if vim.wo[win].foldtext == FOLDTEXT then
          _, inherited = next(saved_opts)
        end
        for _, k in ipairs(WIN_KEYS) do
          if inherited then
            orig[k] = inherited[k]
          else
            orig[k] = vim.wo[win][k]
          end
        end
        saved_opts[win] = orig
        vim.wo[win].conceallevel = 2
        vim.wo[win].concealcursor = ""
        vim.wo[win].foldmethod = "manual"
        vim.wo[win].foldenable = true
        vim.wo[win].foldlevel = 0
        vim.wo[win].foldtext = FOLDTEXT
        -- Wrap at word boundaries; continuation rows line up with the 2-column body indent.
        vim.wo[win].linebreak = true
        vim.wo[win].breakindent = true
        vim.wo[win].breakindentopt = "shift:2"
        -- Closed folds are padded with the fold fill character; use a space.
        vim.wo[win].fillchars = fold_fillchars(orig.fillchars)
        -- A chat is prose: no line numbers, signs, spell marks or whitespace marks.
        vim.wo[win].number = false
        vim.wo[win].relativenumber = false
        vim.wo[win].signcolumn = "no"
        vim.wo[win].list = false
        vim.wo[win].spell = false
        vim.wo[win].colorcolumn = ""
        vim.wo[win].winhighlight = (orig.winhighlight ~= "" and orig.winhighlight .. "," or "")
          .. "Folded:AgentfileFold"
        pcall(function() require("agentfile.ui").apply_winbar(win) end)
      end
      local ws = win_folds[win]
      if bufs[buf] and (not ws or ws.buf ~= buf) then
        schedule(buf)
      end
    elseif saved_opts[win] then
      local orig = saved_opts[win]
      saved_opts[win] = nil
      win_folds[win] = nil
      pcall(vim.api.nvim_win_call, win, function() vim.cmd("silent! normal! zE") end)
      for _, k in ipairs(WIN_KEYS) do
        pcall(function() vim.wo[win][k] = orig[k] end)
      end
    end
  end
  for win in pairs(saved_opts) do
    if not alive[win] then
      saved_opts[win] = nil
    end
  end
  for win in pairs(win_folds) do
    if not alive[win] then
      win_folds[win] = nil
    end
  end
end

--- Mark a buffer as a chat and start decorating it. Safe to call repeatedly.
---@param bufnr number
function M.attach(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.b[bufnr].agentfile_chat = true
  if not bufs[bufnr] then
    bufs[bufnr] = {}
    vim.api.nvim_buf_attach(bufnr, false, {
      on_lines = function(_, buf)
        if bufs[buf] then
          schedule(buf)
        end
      end,
      on_detach = function(_, buf)
        M.detach(buf)
      end,
    })
  end

  vim.api.nvim_clear_autocmds({ group = group, buffer = bufnr })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    buffer = bufnr,
    callback = function() on_cursor(bufnr) end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    buffer = bufnr,
    callback = function() on_text(bufnr) end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = bufnr,
    once = true,
    callback = function() M.detach(bufnr) end,
  })
  vim.keymap.set("n", "<Tab>", function()
    if not M.toggle_fold(bufnr) then
      vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "n", false)
    end
  end, { buffer = bufnr, silent = true, noremap = true, desc = "Toggle Agentfile block fold" })

  M.sync_windows()
  M.render(bufnr)
end

--- Stop every timer for a buffer and forget its decorations.
---@param bufnr number
function M.detach(bufnr)
  local st = bufs[bufnr]
  bufs[bufnr] = nil
  if st then
    if st.timer then
      pcall(function()
        st.timer:stop()
        st.timer:close()
      end)
      st.timer = nil
    end
    stop_spinner(bufnr, st)
  end
  pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns, 0, -1)
  vim.schedule(M.sync_windows)
end

--- Called when the buffer state changes (busy or idle). Only schedules work.
---@param bufnr number
function M.on_status(bufnr)
  vim.schedule(function()
    local st = bufs[bufnr]
    if st then
      -- The active block depends on the status, so decorations are rebuilt.
      st.cache = nil
      M.render(bufnr)
    end
  end)
end

--- True while any render timer of the buffer is running (for tests).
---@param bufnr number
---@return boolean
function M.timers_running(bufnr)
  local st = bufs[bufnr]
  if not st then
    return false
  end
  return (st.timer ~= nil and st.timer:is_active()) or (st.spin ~= nil and st.spin.timer:is_active())
end

--- Current decoration data for a buffer (for tests and debugging).
---@param bufnr number
---@return table|nil
function M.cache(bufnr)
  local st = bufs[bufnr]
  return st and st.cache or nil
end

M.namespace = ns
M.spinner_namespace = ns_spin

vim.api.nvim_create_autocmd({ "BufWinEnter", "BufWinLeave", "WinEnter", "WinClosed" }, {
  group = group,
  callback = function() vim.schedule(M.sync_windows) end,
})
vim.api.nvim_create_autocmd("WinResized", {
  group = group,
  callback = function()
    vim.schedule(function()
      for buf in pairs(bufs) do
        schedule(buf)
      end
    end)
  end,
})

return M

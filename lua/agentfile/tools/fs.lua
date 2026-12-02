-- lua/agentfile/tools/fs.lua
local truncate = require("agentfile.tools.truncate")
local buffers = require("agentfile.buffers")
local confine = require("agentfile.tools.confine")

local M = {}

--- Loaded, modifiable file buffer for a path, when there is one. Buffers
--- with a buftype (help, quickfix, ...) are virtual and never intercept.
---@param path string|any
---@return number|nil
local function buffer_for(path)
  local buf = buffers.find(path)
  if buf and vim.bo[buf].buftype == "" and vim.bo[buf].modifiable then return buf end
  return nil
end

--- File content, preferring the loaded buffer so the model sees unsaved
--- changes. Returns nil and the error text when nothing can be read.
---@param path string
---@return string|nil content, string|nil err
local function read_content(path)
  local buf = buffer_for(path)
  if buf then
    local content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    if content ~= "" and vim.bo[buf].endofline then
      content = content .. "\n"
    end
    return content
  end
  local file, err = io.open(path, "r")
  if not file then return nil, tostring(err) end
  local content = file:read("*all") or ""
  file:close()
  return content
end

M.read_content = read_content
M.buffer_for = buffer_for

--- Split content the way a buffer stores it: no trailing empty line for a
--- final newline, empty content is an empty list.
---@param content string
---@return string[]
local function content_lines(content)
  local lines = content == "" and {} or vim.split(content, "\n", { plain = true })
  if lines[#lines] == "" and content:sub(-1) == "\n" then
    table.remove(lines)
  end
  return lines
end

--- Write content, preferring the loaded buffer so open editors stay in sync
--- and a later user :w cannot shadow the model's write. Returns nil when no
--- buffer handled it (caller falls back to disk), otherwise the save result.
---@param path string
---@param content string
---@return boolean|nil
local function write_content(path, content)
  local buf = buffer_for(path)
  if not buf then return nil end
  local lines = content_lines(content)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if content ~= "" then
    vim.bo[buf].endofline = (content:sub(-1) == "\n")
  end
  -- A chat buffer's :w would otherwise trigger a send mid-tool.
  local state = require("agentfile.state").get(buf)
  local was_suppressed = state.suppress_save_hook
  state.suppress_save_hook = true
  local ok = pcall(vim.api.nvim_buf_call, buf, function() vim.cmd("silent write") end)
  state.suppress_save_hook = was_suppressed
  return ok
end

--- First line of `content` that holds the start of the target's first
--- non-blank line. Helps a small model that mistyped the target.
---@param content string
---@param target string
---@return number|nil line_number, string|nil line
local function closest_line(content, target)
  local first = target:match("[^\n]*%S[^\n]*")
  if not first then return nil end
  first = vim.trim(first)
  local probe = first:sub(1, math.min(#first, 20))
  local n = 0
  for line in (content .. "\n"):gmatch("(.-)\n") do
    n = n + 1
    if line:find(probe, 1, true) then return n, line end
  end
  return nil
end

function M.read_file(args, cb, context)
  local path = args.path
  if not path or path == "" then
    return cb(false, "Error: 'path' argument is required for read_file")
  end
  if context and context.confine then
    local why = confine.refuse_path(path, context.confine)
    if why then return cb(false, "Error: " .. why) end
  end

  local uv = vim.uv or vim.loop
  if context and context.chat_path and context.chat_path ~= "" then
    local function canonical(value)
      return uv.fs_realpath(value) or vim.fn.fnamemodify(value, ":p")
    end
    if canonical(path) == canonical(context.chat_path) then
      return cb(false, "The active chat transcript is already in your conversation context. Do not read it again. "
        .. "Continue with README, module/build files and project source files instead.")
    end
  end
  local stat = uv.fs_stat(path)
  if stat and stat.type == "directory" then
    return cb(false, "Error: " .. path .. " is a directory, not a file. Use @search("
      .. vim.json.encode({ path = path }) .. ") to list its files.")
  end

  local content, err = read_content(path)
  if content == nil then
    return cb(false, "Error: could not open file " .. path .. " (working directory: "
      .. vim.fn.getcwd() .. "): " .. tostring(err))
  end

  local all_lines = content_lines(content)
  local start_l = tonumber(args.start_line) or 1
  local end_l = tonumber(args.end_line) or math.huge
  if start_l < 1 then start_l = 1 end
  if end_l < start_l then end_l = start_l end

  local total_lines = #all_lines
  local lines = {}
  for i = start_l, math.min(end_l, total_lines) do
    table.insert(lines, all_lines[i])
  end

  local budget = truncate.budget(context and context.config)

  if total_lines < start_l then
    return cb(true, string.format(
      "start_line %d is beyond the end of %s (%d lines). Read from line 1 or use @search to find the right lines.",
      start_l, path, total_lines
    ))
  end

  local content = table.concat(lines, "\n")
  local notes = {}
  local shown_to = math.min(total_lines, end_l)
  if shown_to < total_lines then
    notes[#notes + 1] = string.format("Showing lines %d-%d of %d.", start_l, shown_to, total_lines)
  end
  if #content > budget then
    notes[#notes + 1] = "The file is longer than the context budget; read a smaller start_line/end_line range."
  end

  content = truncate.text(content, {
    max_chars = budget,
    hint = table.concat(notes, " "),
  })

  if #notes > 0 and #content <= budget then
    content = content .. "\n\n[" .. table.concat(notes, " ") .. "]"
  end

  cb(true, content)
end

function M.write_file(args, cb, context)
  local path = args.path
  local content = args.content
  if not path or path == "" then
    return cb(false, "Error: 'path' argument is required for write_file")
  end
  if type(content) ~= "string" then
    return cb(false, "Error: 'content' is required for write_file (use \"\" to empty the file on purpose)")
  end

  local via_buffer = write_content(path, content)
  if via_buffer == nil then
    pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ":p:h"), "p")
    local file = io.open(path, "w")
    if not file then
      return cb(false, "Error: could not write to file " .. path)
    end
    file:write(content)
    file:close()
  elseif via_buffer == false then
    return cb(false, "Error: could not save " .. path .. " through its open buffer")
  end

  cb(true, "Successfully wrote " .. tostring(#content) .. " bytes to " .. path)
end

--- The file text an edit_file call would produce.
---@return string|nil old, string|nil new_or_err
local function plan_edit(args)
  local path = args.path
  local target = args.target
  local replacement = args.replacement
  if type(path) ~= "string" or type(target) ~= "string" or type(replacement) ~= "string" then
    return nil, "Error: 'path', 'target', and 'replacement' are required for edit_file"
  end
  if target == "" then
    return nil, "Error: 'target' must not be empty"
  end

  local content, err = read_content(path)
  if content == nil then
    return nil, "Error: could not open file " .. path .. ": " .. tostring(err)
  end

  if not content:find(target, 1, true) then
    local msg = "Error: target string not found in " .. path
      .. ". Read the file first and copy the exact text, including whitespace."
    local n, line = closest_line(content, target)
    if n then
      msg = msg .. string.format(" Closest line %d: %s", n, line:sub(1, 120))
    end
    return nil, msg
  end

  -- Count occurrences so an ambiguous target cannot silently edit the wrong place.
  local count = 0
  local pos = 1
  while true do
    local s = content:find(target, pos, true)
    if not s then break end
    count = count + 1
    pos = s + #target
  end

  local new_content
  if args.replace_all == true then
    if count == 0 then
      return nil, "Error: target string not found in " .. path
    end
    local pattern = target:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
    new_content = content:gsub(pattern, function() return replacement end)
  elseif count > 1 then
    local occurrence = tonumber(args.occurrence)
    if not occurrence then
      return nil, string.format(
        "Error: target appears %d times in %s. Include more surrounding context to make it unique, "
          .. "pass \"occurrence\": <1..%d>, or use write_file.",
        count, path, count
      )
    end
    if occurrence < 1 or occurrence > count or occurrence ~= math.floor(occurrence) then
      return nil, string.format("Error: occurrence must be an integer between 1 and %d", count)
    end
    local s, e
    local seen = 0
    local p = 1
    while true do
      s, e = content:find(target, p, true)
      if not s then break end
      seen = seen + 1
      if seen == occurrence then break end
      p = e + 1
    end
    new_content = content:sub(1, s - 1) .. replacement .. content:sub(e + 1)
  else
    local s, e = content:find(target, 1, true)
    new_content = content:sub(1, s - 1) .. replacement .. content:sub(e + 1)
  end

  return content, new_content
end

--- Old and new text of a write_file/edit_file call, for the approval diff.
---@return string|nil old, string|nil new
function M.preview(name, args)
  if type(args) ~= "table" or type(args.path) ~= "string" then return nil end
  if name == "edit_file" then
    local old, new = plan_edit(args)
    return old, new
  elseif name == "write_file" and type(args.content) == "string" then
    return read_content(args.path) or "", args.content
  end
end

function M.edit_file(args, cb, context)
  local path = args.path
  local content, new_content = plan_edit(args)
  if content == nil then return cb(false, new_content) end

  local via_buffer = write_content(path, new_content)
  if via_buffer == nil then
    local out_file = io.open(path, "w")
    if not out_file then
      return cb(false, "Error: could not write to file " .. path)
    end
    out_file:write(new_content)
    out_file:close()
  elseif via_buffer == false then
    return cb(false, "Error: could not save " .. path .. " through its open buffer")
  end

  cb(true, "Successfully edited " .. path)
end

return M
